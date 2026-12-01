// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test, Vm} from "forge-std/Test.sol";
import {ShieldFactory, IReactBridge} from "../src/ShieldFactory.sol";
import {ShieldVault, ISpoke, IGiver, IERC20, ISugarHelper, ICLFactory} from "../src/ShieldVault.sol";

interface IProxyReserves {
    function reserves(address) external view returns (uint256);
}

interface ISpokeManager {
    function setUserPositionManager(address positionManager, bool approve) external;
}

/// A stranger's whole create flow on a Base mainnet fork: live Aave Equities Hub, live KyberSwap route
/// (calldata built by the page's API call for this factory), live Reactive bridge and callback proxy.
/// Run: SWAP_DATA=<hex> MIN_REACT=<wei> forge test --match-contract FactoryForkTest (see script/kyber.mjs)
contract FactoryForkTest is Test {
    address constant SPOKE = 0x17905Db0e4A3514467539956c084180616AE7B8D;
    address constant GIVER = 0x9E81c2fDE4E34CAB3AB1667ca3c932dBAED95F08;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant SUGAR = 0x0AD09A66af0154a84e86F761313d02d0abB6edd5;
    address constant CL_FACTORY = 0x9CB220581b91b0C83223012FE69688b92aD07a76;
    address constant PROXY = 0xCc780DdE33f56f55dE778D42c930959374a4a068;
    address constant REACT = 0xeDAcC73AE9f73235934f72a43388404E4a2C4A24;
    address constant BRIDGE = 0xe68eAD313A33A78E0B00e25aE22800D4455cd5C8;
    address constant ROUTER = 0x6131B5fae19EA4f9D964eAc0408E4408b66337b5;
    address constant NVDA_POOL = 0xF668e21993f0ACd7ab00BB1cFbAeD0df28A3C8EC;
    uint256 constant NVDA_RESERVE = 5;
    address constant AT = 0x5000000000000000000000000000000000000f01; // factory address the swap calldata was built for
    address constant BORROWER = 0x2ab08a231389fD6c1cb368769aE5Ba3f999209e4; // a real Equities Hub borrower

    address hub = makeAddr("hub");
    ShieldFactory f;
    bytes swapData;
    uint256 minReact;

    function setUp() public {
        vm.createSelectFork(vm.envOr("BASE_RPC", string("https://mainnet.base.org")));
        swapData = vm.envBytes("SWAP_DATA");
        minReact = vm.envUint("MIN_REACT");
        uint256[] memory ids = new uint256[](1);
        address[] memory pools = new address[](1);
        ids[0] = NVDA_RESERVE;
        pools[0] = NVDA_POOL;
        ShieldFactory.Config memory c = ShieldFactory.Config({
            spoke: ISpoke(SPOKE),
            giver: IGiver(GIVER),
            usdc: IERC20(USDC),
            sugar: ISugarHelper(SUGAR),
            clFactory: ICLFactory(CL_FACTORY),
            callbackProxy: PROXY,
            hub: hub,
            feedReserve: NVDA_RESERVE,
            minPoolLiquidity: 1e12,
            react: IERC20(REACT),
            bridge: IReactBridge(BRIDGE),
            router: ROUTER,
            minCheckReserve: 0.0005 ether
        });
        deployCodeTo("ShieldFactory.sol:ShieldFactory", abi.encode(c, ids, pools), AT);
        f = ShieldFactory(payable(AT));
        deal(USDC, BORROWER, 5e6);
        vm.deal(BORROWER, 1 ether);
    }

    function _rule() internal pure returns (ShieldVault.Rule memory r) {
        r = ShieldVault.Rule({
            triggerHF: 1.3e18,
            targetHF: 1.8e18,
            cooldown: 15 minutes,
            haircutBps: 0,
            maxRepay: 2e6,
            maxAeroRepay: 0
        });
    }

    function _create() internal returns (ShieldVault v, uint256 ethBefore) {
        ethBefore = BORROWER.balance;
        vm.startPrank(BORROWER);
        ISpokeManager(SPOKE).setUserPositionManager(GIVER, true);
        IERC20(USDC).approve(AT, 2e6);
        address a = f.create{value: 0.0005 ether + 0.0001 ether + 0.0001 ether}(
            _rule(), 2e6, 2e6, 0.0005 ether, 0.0001 ether, swapData, minReact
        );
        vm.stopPrank();
        v = ShieldVault(payable(a));
    }

    function test_strangerCreatesProtectedVaultInOneCall() public {
        vm.recordLogs();
        (ShieldVault v, uint256 ethBefore) = _create();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(f.vaultOf(BORROWER), address(v));
        assertTrue(f.isVault(address(v)));
        assertEq(v.USER(), BORROWER);
        assertEq(v._CALLBACK_SENDER(), hub, "vault takes callbacks only from the hub");
        assertEq(v.reserve(), 2e6);
        assertEq(IERC20(USDC).balanceOf(address(v)), 2e6);
        assertTrue(v.active());
        assertEq(v.budget(), 2e6);
        assertEq(IProxyReserves(PROXY).reserves(address(v)), 0.0005 ether, "callback reserve");

        // REACT went to the bridge for the hub; factory keeps nothing
        uint256 bridged;
        bool sawBridge;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == AT && logs[i].topics[0] == keccak256("VaultCreated(address,address,uint256,bool)")) {
                bool act;
                (bridged, act) = abi.decode(logs[i].data, (uint256, bool));
                assertTrue(act, "event says the vault is on");
                assertEq(address(uint160(uint256(logs[i].topics[1]))), BORROWER);
                assertEq(address(uint160(uint256(logs[i].topics[2]))), address(v));
            }
            if (logs[i].emitter == BRIDGE && logs[i].topics[0] == keccak256("InitialMessage(uint256,uint256,uint256,address,address)")) {
                (address sender, address recipient) = abi.decode(logs[i].data, (address, address));
                assertEq(sender, AT);
                assertEq(recipient, hub, "bridged to the hub");
                sawBridge = true;
            }
        }
        assertTrue(sawBridge);
        assertGe(bridged, minReact);
        emit log_named_decimal_uint("REACT bridged to hub", bridged, 18);
        assertEq(IERC20(REACT).balanceOf(AT), 0);
        assertEq(IERC20(REACT).allowance(AT, BRIDGE), 0);
        assertEq(AT.balance, 0, "no ETH left in the factory");
        uint256 spent = ethBefore - BORROWER.balance;
        emit log_named_decimal_uint("ETH spent (reserve + swap + bridge fee)", spent, 18);
        assertLt(spent, 0.0007 ether, "unused bridge fee came back");
    }

    function test_oneVaultPerUser() public {
        _create();
        vm.prank(BORROWER);
        vm.expectRevert(ShieldFactory.HasVault.selector);
        f.create{value: 0.0005 ether}(_rule(), 0, 0, 0.0005 ether, 0, "", 0);
    }

    function test_tooLittleCheckReserveRejected() public {
        vm.prank(BORROWER);
        vm.expectRevert(ShieldFactory.TooLittleEth.selector);
        f.create{value: 0.0004 ether}(_rule(), 0, 0, 0.0004 ether, 0, "", 0);
    }

    function test_vaultWorksOnLiveData_manualAndHubOnly() public {
        (ShieldVault v,) = _create();
        // anyone can run a check; on a healthy loan it says why it did nothing
        vm.prank(makeAddr("anyone"));
        try v.protect() {} catch (bytes memory err) {
            assertEq(bytes4(err), ShieldVault.NotProtected.selector);
        }
        // the timer path accepts only the hub as callback sender
        vm.prank(PROXY);
        vm.expectRevert();
        v.protectByReactive(makeAddr("other hub"));
        vm.prank(PROXY);
        v.protectByReactive(hub);
    }

    function test_initOnlyOnceOnlyFactory() public {
        (ShieldVault v,) = _create();
        vm.prank(AT);
        vm.expectRevert(ShieldVault.NotFactory.selector);
        v.initByFactory(_rule(), 0, 0);
        vm.prank(BORROWER);
        vm.expectRevert(ShieldVault.NotFactory.selector);
        v.initByFactory(_rule(), 0, 0);
    }

    function test_anyoneTopsUpChecks() public {
        (ShieldVault v,) = _create();
        vm.deal(address(7), 1 ether);
        vm.prank(address(7));
        v.topUpChecks{value: 0.001 ether}();
        assertEq(IProxyReserves(PROXY).reserves(address(v)), 0.0015 ether);
        vm.expectRevert(ShieldFactory.NotVault.selector);
        f.fundChecks{value: 0.0002 ether}(makeAddr("not a vault"), 0.0001 ether, swapData, minReact);
    }

    function test_refundsOnlyTheCallersSurplus_notETHAlreadyThere() public {
        vm.deal(AT, 0.01 ether); // someone's ETH sitting in the factory
        (, uint256 ethBefore) = _create();
        assertEq(AT.balance, 0.01 ether, "not swept by the next caller");
        assertLt(ethBefore - BORROWER.balance, 0.0007 ether);
        assertGt(ethBefore - BORROWER.balance, 0.0006 ether - 1, "caller paid reserve + swap at least");
    }

    function test_badSwapRejectedWholeCreateReverts() public {
        vm.startPrank(BORROWER);
        IERC20(USDC).approve(AT, 2e6);
        vm.expectRevert();
        f.create{value: 0.0007 ether}(_rule(), 2e6, 2e6, 0.0005 ether, 0.0001 ether, swapData, minReact * 2);
        vm.stopPrank();
        assertEq(f.vaultOf(BORROWER), address(0));
        assertEq(IERC20(USDC).balanceOf(BORROWER), 5e6);
    }
}
