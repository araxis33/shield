// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {ShieldVault} from "../src/ShieldVault.sol";

interface IERC20Bal {
    function balanceOf(address) external view returns (uint256);
}

interface IOracleW {
    function getReservePrice(uint256 reserveId) external view returns (uint256);
}

/// The way out, on the vault that is live on Base (a fork; nothing is sent to the network): the borrower takes
/// part or all of the reserve back, switches the automaton off, and after that a price crash moves nothing,
/// neither through `protect()` nor through the Reactive callback. A control test first shows the same crash
/// does make the live vault repay while it is on.
/// Runs on the latest block as a live check; `LIVE_BLOCK=<n>` pins a block for a repeatable run.
contract LiveExitTest is Test {
    ShieldVault constant VAULT = ShieldVault(payable(0xEa7f8AA81DE0E6eB798467Fd6136C192080308F5));
    uint256 constant NVDA_RESERVE = 5;

    address user;
    address usdc;
    address stranger = makeAddr("stranger");

    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC", string("https://base-rpc.publicnode.com"));
        uint256 b = vm.envOr("LIVE_BLOCK", uint256(0));
        if (b == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, b);
        user = VAULT.USER();
        usdc = address(VAULT.USDC());
    }

    /// NVDAc on Aave's oracle at half its price. Checks that the vault is healthy before and that the mock
    /// really reaches `stress()`: Aave-only HF goes down and the status flips to "repay".
    function _crash() internal {
        ShieldVault.Stress memory s0 = VAULT.stress();
        assertEq(uint8(s0.status), uint8(ShieldVault.Status.Healthy), "healthy before the crash");
        address oracle = address(VAULT.ORACLE());
        uint256 p = IOracleW(oracle).getReservePrice(NVDA_RESERVE);
        vm.mockCall(oracle, abi.encodeCall(IOracleW.getReservePrice, (NVDA_RESERVE)), abi.encode(p / 2));
        ShieldVault.Stress memory s1 = VAULT.stress();
        assertLt(s1.aaveOnlyHF, s0.aaveOnlyHF, "the crash reaches the stress reading");
        assertEq(uint8(s1.status), uint8(ShieldVault.Status.Repaid), "the crash calls for a repay");
    }

    function _debt() internal view returns (uint256) {
        return VAULT.stress().debt;
    }

    function _callback() internal {
        address provider = address(VAULT._SERVICE_PROVIDER());
        address sender = VAULT._CALLBACK_SENDER(); // read before the prank: a prank is spent on the next call
        vm.prank(provider);
        VAULT.protectByReactive(sender);
    }

    function test_live_control_onAndCrashed_repays() public {
        assertTrue(VAULT.active(), "live vault is on");
        _crash();
        uint256 d0 = _debt();
        uint256 r0 = VAULT.reserve();
        uint256 spent = VAULT.protect();
        assertGt(spent, 0, "repaid");
        assertEq(VAULT.reserve(), r0 - spent, "from the reserve");
        assertLt(_debt(), d0, "debt went down");
    }

    function test_live_strangerCannotTakeOrStop() public {
        vm.startPrank(stranger);
        vm.expectRevert(ShieldVault.NotUser.selector);
        VAULT.withdraw(1);
        vm.expectRevert(ShieldVault.NotUser.selector);
        VAULT.stop();
        vm.expectRevert(ShieldVault.NotUser.selector);
        VAULT.stopAndWithdraw();
        vm.stopPrank();
        assertTrue(VAULT.active());
    }

    function test_live_withdrawPart_andNeverMoreThanTheReserve() public {
        uint256 r0 = VAULT.reserve();
        uint256 u0 = IERC20Bal(usdc).balanceOf(user);
        vm.prank(user);
        VAULT.withdraw(1e6);
        assertEq(VAULT.reserve(), r0 - 1e6, "reserve down by 1 USDC");
        assertEq(IERC20Bal(usdc).balanceOf(user), u0 + 1e6, "1 USDC back in the wallet");

        uint256 r1 = VAULT.reserve();
        vm.prank(user);
        vm.expectRevert(ShieldVault.Insufficient.selector);
        VAULT.withdraw(r1 + 1);
    }

    function test_live_stop_thenACrashMovesNothing() public {
        uint256 d0 = _debt();
        uint256 r0 = VAULT.reserve();
        uint256 v0 = IERC20Bal(usdc).balanceOf(address(VAULT));
        vm.prank(user);
        VAULT.stop();
        assertFalse(VAULT.active(), "off");
        _crash();

        vm.expectRevert(abi.encodeWithSelector(ShieldVault.NotProtected.selector, ShieldVault.Status.Inactive));
        VAULT.protect();
        vm.expectEmit(address(VAULT));
        emit ShieldVault.Skipped(ShieldVault.Status.Inactive);
        _callback();

        assertEq(VAULT.reserve(), r0, "reserve untouched");
        assertEq(IERC20Bal(usdc).balanceOf(address(VAULT)), v0, "vault balance untouched");
        assertEq(_debt(), d0, "debt untouched");
    }

    function test_live_stopAndWithdraw_everythingBack() public {
        uint256 r0 = VAULT.reserve();
        uint256 u0 = IERC20Bal(usdc).balanceOf(user);
        assertGt(r0, 0, "there is a reserve to take");
        vm.prank(user);
        VAULT.stopAndWithdraw();
        assertFalse(VAULT.active(), "off");
        assertEq(VAULT.reserve(), 0, "reserve empty");
        assertEq(IERC20Bal(usdc).balanceOf(user), u0 + r0, "the whole reserve back in the wallet");
        assertEq(IERC20Bal(usdc).balanceOf(address(VAULT)), 0, "nothing left in the vault");

        uint256 d0 = _debt();
        uint256 u1 = IERC20Bal(usdc).balanceOf(user);
        _crash();
        vm.expectRevert(abi.encodeWithSelector(ShieldVault.NotProtected.selector, ShieldVault.Status.Inactive));
        VAULT.protect();
        vm.expectEmit(address(VAULT));
        emit ShieldVault.Skipped(ShieldVault.Status.Inactive);
        _callback();
        assertEq(_debt(), d0, "debt untouched");
        assertEq(IERC20Bal(usdc).balanceOf(user), u1, "wallet untouched");
        assertEq(IERC20Bal(usdc).balanceOf(address(VAULT)), 0, "vault still empty");
    }
}
