// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {console2, Vm} from "forge-std/Test.sol";
import {ShieldVault} from "../src/ShieldVault.sol";
import {ShieldVaultTest, ISpokeW} from "./ShieldVault.t.sol";

/// Worst case of one timer check for v2: a real weekend block (Sun 29 Nov 2026 22:00 UTC, feeds asleep for real,
/// no mocks), a real borrower with collateral in all 8 stocks, all 8 Aero pools read with their real 60-min history,
/// and a repay through Giver, inside the gas the Base callback proxy forwards from the hub's CHECK_GAS.
/// Every account the check touches is made cold before the measured call, as in a fresh Base transaction.
/// Run: FORK_BLOCK=63996122 BORROWER=0xc4caf38d2be0ac5ae5d1c256984461046a4d632e forge test --match-test test_weekend8 -vv
/// (only this test: the inherited ShieldVaultTest cases assume their own default block and borrower)
contract WeekendCheckGasTest is ShieldVaultTest {
    // ShieldHub.CHECK_GAS minus what the Base callback proxy keeps (_extraGas 80k + _maxChargeGas 50k, read 01.12)
    uint256 constant FORWARDED = 4_000_000 - 80_000 - 50_000;
    bytes32 constant PROTECTED = keccak256("Protected(address,uint256,uint256,uint256,bool)");

    function tick() internal returns (bool ok, uint256 gasUsed) {
        vm.prank(PROXY);
        uint256 g = gasleft();
        (ok,) = address(vault).call{gas: FORWARDED}(abi.encodeCall(ShieldVault.protectByReactive, (rvm)));
        gasUsed = g - gasleft();
    }

    /// Runs one tick to learn which accounts it touches, rolls the state back, and cools them all.
    function coolEverythingTheTickTouches() internal {
        uint256 snap = vm.snapshotState();
        vm.startStateDiffRecording();
        tick();
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.revertToState(snap);
        for (uint256 i; i < acc.length; ++i) {
            vm.cool(acc[i].account);
            vm.cool(acc[i].accessor);
        }
    }

    function test_weekend8PoolsRepayUnderCheckGas() public {
        vm.clearMockedCalls(); // the real feed: asleep since Friday
        assertEq(vault.marketState(), 1, "real weekend block: market closed");

        uint256 held;
        for (uint256 r; r < SPOKE.getReserveCount(); ++r) {
            if (r == USDC_RESERVE) continue;
            (bool c,) = SPOKE.getUserReserveStatus(r, user);
            if (c && SPOKE.getUserSuppliedAssets(r, user) != 0) ++held;
        }
        assertEq(held, 8, "borrower holds all 8 stocks");

        uint256 usdcPrice = oracle.getReservePrice(USDC_RESERVE);
        for (uint256 i; i < pools.length; ++i) {
            uint256 pPool = vault.poolPriceUSD(pools[i], usdcPrice); // reverts if a pool is thin or has no history
            console2.log("reserve / pool price / aave price (x1e8)", reserves[i], pPool, oracle.getReservePrice(reserves[i]));
        }

        vm.prank(user);
        ISpokeW(address(SPOKE)).setUserPositionManager(address(GIVER), true);
        deal(address(USDC), user, USDC.balanceOf(user) + 2e6);
        vm.startPrank(user);
        USDC.approve(address(vault), 2e6);
        vault.deposit(2e6);
        vm.stopPrank();

        // 1. healthy weekend tick: all 8 pools read, nothing to do
        vm.prank(user);
        vault.activate(ShieldVault.Rule(1.0001e18, 1.0002e18, 15 minutes, 0, 1.5e6, 1.5e6), 2e6);
        coolEverythingTheTickTouches();
        (bool okH, uint256 gH) = tick();
        assertTrue(okH);
        console2.log("gas weekend tick healthy, 8 pools, cold", gH);

        // 2. the same weekend tick when the rule calls for a repay
        ShieldVault.Stress memory s = vault.stress();
        vm.prank(user);
        vault.activate(
            ShieldVault.Rule(uint64(s.stressHF + 0.01e18), uint64(s.stressHF + 0.2e18), 15 minutes, 0, 1.5e6, 1.5e6), 2e6
        );
        uint256 d0 = debt(); // read before cooling, so the measured tick starts cold
        coolEverythingTheTickTouches();
        vm.recordLogs();
        (bool ok, uint256 gR) = tick();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        console2.log("gas weekend tick with repay, 8 pools, cold", gR);
        console2.log("gas forwarded to the vault", FORWARDED);
        assertTrue(ok, "callback must not revert");
        assertEq(d0 - debt(), 1.5e6, "one capped repay inside the forwarded gas");

        uint256 hfAfter;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == PROTECTED) (,, hfAfter,) = abi.decode(logs[i].data, (uint256, uint256, uint256, bool));
        }
        console2.log("HF after the repay, read in the same tick (x1e4)", hfAfter / 1e14);
        assertGt(hfAfter, 0, "HF after the repay was read");
    }
}
