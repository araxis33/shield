// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test, Vm, stdStorage, StdStorage} from "forge-std/Test.sol";
import {ShieldFactory} from "../src/ShieldFactory.sol";
import {ShieldTimerHub} from "../src/ShieldTimerHub.sol";
import {IReactiveBridge} from "../src/ShieldTimer.sol";
import {ShieldVault, IReactBridge, ISpoke, IGiver, IERC20, ISugarHelper, ICLFactory} from "../src/ShieldVault.sol";

interface IProxyReserves {
    function reserves(address) external view returns (uint256);
}

interface ISpokeManager {
    function setUserPositionManager(address positionManager, bool approve) external;
}

contract FactoryForkSystem {
    function subscribe(uint256, address, uint256, uint256, uint256, uint256) external {}
}

/// The live Base create flow with its Aave spoke, KyberSwap route, Reactive bridge and callback proxy.
/// Run with SWAP_DATA and MIN_REACT set for the route to AT (see script/kyber.mjs).
contract FactoryForkTest is Test {
    using stdStorage for StdStorage;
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
    address constant AT = 0x5000000000000000000000000000000000000f01;
    address constant BORROWER = 0x2ab08a231389fD6c1cb368769aE5Ba3f999209e4;
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;

    bytes32 constant VAULT_CREATED = keccak256("VaultCreated(address,address,address,uint8,address)");
    bytes32 constant CHECKS_FUNDED = keccak256("ChecksFunded(address,address,uint256)");
    bytes32 constant INITIAL_MESSAGE = keccak256("InitialMessage(uint256,uint256,uint256,address,address)");

    ShieldTimerHub hub;
    ShieldFactory f;
    bytes swapData;
    uint256 minReact;

    function setUp() public {
        vm.createSelectFork(vm.envOr("BASE_RPC", string("https://mainnet.base.org")));
        swapData = vm.envBytes("SWAP_DATA");
        minReact = vm.envUint("MIN_REACT");

        // The hub's constructor only needs the system subscription call to compute the real clone hash.
        vm.etch(SYSTEM, address(new FactoryForkSystem()).code);
        hub = new ShieldTimerHub(8453, AT, 0.1 ether, 2 ether, IReactiveBridge(makeAddr("reactive bridge")));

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
            hub: address(hub),
            timerCodeHash: hub.timerCodeHash(),
            feedReserve: NVDA_RESERVE,
            minPoolLiquidity: 1e12,
            react: IERC20(REACT),
            bridge: IReactBridge(BRIDGE),
            router: ROUTER,
            minCheckReserve: 0.0005 ether,
            minReact: 5 ether
        });
        deployCodeTo("ShieldFactory.sol:ShieldFactory", abi.encode(c, ids, pools), AT);
        // a contract deployed on Base starts at nonce 1 (EIP-161); deployCodeTo leaves 0
        vm.setNonce(AT, 1);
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
        address predicted = f.nextVault();
        ethBefore = BORROWER.balance;
        vm.startPrank(BORROWER);
        ISpokeManager(SPOKE).setUserPositionManager(GIVER, true);
        IERC20(USDC).approve(AT, 2e6);
        address created = f.create{value: 0.0007 ether}(
            _rule(), 2e6, 2e6, 0.0005 ether, 0.0001 ether, swapData, minReact
        );
        vm.stopPrank();
        assertEq(created, predicted, "factory CREATE prediction");
        v = ShieldVault(payable(created));
    }

    function _assertCreateLogs(Vm.Log[] memory logs, address vault, address timer)
        internal
        returns (uint256 bridged)
    {
        bool sawCreated;
        bool sawBridge;
        bool sawFunded;
        uint256 reported;
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory entry = logs[i];
            if (entry.topics.length == 0) continue;

            bytes32 topic = entry.topics[0];
            if (entry.emitter == AT && topic == VAULT_CREATED) {
                assertFalse(sawCreated);
                assertEq(entry.topics.length, 4);
                assertEq(entry.topics[1], bytes32(uint256(uint160(BORROWER))));
                assertEq(entry.topics[2], bytes32(uint256(uint160(vault))));
                assertEq(entry.topics[3], bytes32(uint256(uint160(timer))));
                (uint8 state, address w) = abi.decode(entry.data, (uint8, address));
                assertEq(state, 1, "vault starts active");
                assertEq(w, BORROWER, "default withdrawer is borrower");
                sawCreated = true;
            } else if (entry.emitter == BRIDGE && topic == INITIAL_MESSAGE) {
                assertFalse(sawBridge);
                assertEq(entry.topics.length, 4);
                (address sender, address recipient) = abi.decode(entry.data, (address, address));
                assertEq(sender, vault, "bridge sender is the borrower's vault");
                assertEq(recipient, timer, "bridge recipient is the personal timer");
                bridged = uint256(entry.topics[3]);
                sawBridge = true;
            } else if (entry.emitter == AT && topic == CHECKS_FUNDED) {
                assertFalse(sawFunded);
                assertEq(entry.topics.length, 3);
                assertEq(entry.topics[1], bytes32(uint256(uint160(vault))));
                assertEq(entry.topics[2], bytes32(uint256(uint160(BORROWER))));
                reported = abi.decode(entry.data, (uint256));
                sawFunded = true;
            }
        }
        assertTrue(sawCreated, "missing VaultCreated");
        assertTrue(sawBridge, "missing bridge submission in create");
        assertTrue(sawFunded, "missing ChecksFunded");
        assertGt(bridged, 0);
        assertGe(bridged, minReact);
        assertEq(reported, bridged, "factory and bridge amounts agree");
    }

    function test_strangerCreatesProtectedVaultInOneCall() public {
        vm.recordLogs();
        (ShieldVault v, uint256 ethBefore) = _create();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        address timer = hub.timerAddress(address(v));
        assertEq(f.timerAddress(address(v)), timer);
        assertEq(f.vaultOf(BORROWER), address(v));
        assertTrue(f.isVault(address(v)));
        assertEq(v.USER(), BORROWER);
        assertEq(v._CALLBACK_SENDER(), timer);
        assertEq(v.reserve(), 2e6);
        assertEq(IERC20(USDC).balanceOf(address(v)), 2e6);
        assertTrue(v.active());
        assertEq(v.budget(), 2e6);
        assertEq(address(v).balance, 0.0005 ether, "check reserve stays on the vault");

        uint256 bridged = _assertCreateLogs(logs, address(v), timer);
        emit log_named_decimal_uint("REACT bridged to timer", bridged, 18);
        assertEq(f.MIN_REACT(), 5 ether);
        assertGe(bridged, f.MIN_REACT());
        assertEq(IERC20(REACT).balanceOf(AT), 0);
        assertEq(IERC20(REACT).balanceOf(address(v)), 0);
        assertEq(IERC20(REACT).allowance(AT, BRIDGE), 0);
        assertEq(IERC20(REACT).allowance(address(v), BRIDGE), 0);
        assertEq(AT.balance, 0, "factory ETH balance");
        uint256 spent = ethBefore - BORROWER.balance;
        emit log_named_decimal_uint("ETH spent (reserve + swap + bridge fee)", spent, 18);
        assertLt(spent, 0.0007 ether, "unused bridge fee came back");
    }

    function test_oneVaultPerUser() public {
        _create();
        vm.prank(BORROWER);
        vm.expectRevert(ShieldFactory.HasVault.selector);
        f.create{value: 0.0006 ether}(_rule(), 0, 0, 0.0005 ether, 0.0001 ether, "", 0);
    }

    function test_tooLittleCheckReserveRejected() public {
        vm.prank(BORROWER);
        vm.expectRevert(ShieldFactory.TooLittleEth.selector);
        f.create{value: 0.0005 ether}(_rule(), 0, 0, 0.0004 ether, 0.0001 ether, "", 0);
    }

    function test_borrowerTakesCheckReserveBack_debtFirst_strangerCannot() public {
        (ShieldVault v,) = _create();
        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        v.withdrawReserve(1, payable(makeAddr("stranger")));

        uint256 before = BORROWER.balance;
        vm.prank(BORROWER);
        v.withdrawReserve(0.0002 ether, payable(BORROWER));
        assertEq(BORROWER.balance - before, 0.0002 ether);
        assertEq(address(v).balance, 0.0003 ether);

        // the proxy is owed for a check: settled first, the borrower gets only what is free
        vm.mockCall(PROXY, abi.encodeWithSignature("debt(address)", address(v)), abi.encode(0.0001 ether));
        before = BORROWER.balance;
        uint256 proxyBefore = PROXY.balance;
        vm.prank(BORROWER);
        v.withdrawReserve(type(uint256).max, payable(BORROWER));
        assertEq(PROXY.balance - proxyBefore, 0.0001 ether, "debt paid to the proxy");
        assertEq(BORROWER.balance - before, 0.0002 ether);
        assertEq(address(v).balance, 0);
    }

    function test_exitReturnsUSDCEvenWhenDebtExceedsEthReserve() public {
        (ShieldVault v,) = _create();
        vm.mockCall(PROXY, abi.encodeWithSignature("debt(address)", address(v)), abi.encode(1 ether));
        uint256 usdcBefore = IERC20(USDC).balanceOf(BORROWER);
        vm.prank(BORROWER);
        v.stopAndWithdraw();
        assertEq(IERC20(USDC).balanceOf(BORROWER), usdcBefore + 2e6);
        assertEq(address(v).balance, 0, "ETH went to the proxy against the debt");
        assertTrue(v.retired());
    }

    function test_exitUSDCSurvivesWalletThatRefusesEth_thenReserveToOtherAddress() public {
        (ShieldVault v,) = _create();
        vm.etch(BORROWER, hex"60006000fd"); // a wallet whose receive reverts
        uint256 usdcBefore = IERC20(USDC).balanceOf(BORROWER);
        vm.prank(BORROWER);
        v.stopAndWithdraw();
        assertEq(IERC20(USDC).balanceOf(BORROWER), usdcBefore + 2e6);
        assertEq(address(v).balance, 0.0005 ether);
        address payable other = payable(makeAddr("borrower's other wallet"));
        vm.prank(BORROWER);
        v.withdrawReserve(type(uint256).max, other);
        assertEq(other.balance, 0.0005 ether);
    }

    function test_vaultWorksOnLiveData_manualAndOwnTimerViaProxy() public {
        (ShieldVault v,) = _create();
        address anyone = makeAddr("anyone");
        address timer = hub.timerAddress(address(v));
        vm.prank(anyone);
        try v.protect() {} catch (bytes memory err) {
            assertEq(bytes4(err), ShieldVault.NotProtected.selector);
        }

        vm.prank(anyone);
        vm.expectRevert();
        v.protectByReactive(timer);

        vm.prank(PROXY);
        vm.expectRevert();
        v.protectByReactive(address(hub));

        vm.prank(PROXY);
        v.protectByReactive(timer);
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
        assertEq(address(v).balance, 0.0015 ether);
        vm.expectRevert(ShieldFactory.NotVault.selector);
        f.fundChecks{value: 0.0002 ether}(makeAddr("unknown vault"), 0.0001 ether, swapData, minReact);
    }

    function test_stopAndWithdrawRetiresAndRejectsActivationAndFunding() public {
        (ShieldVault v,) = _create();
        uint256 usdcBefore = IERC20(USDC).balanceOf(BORROWER);
        uint256 ethBack = BORROWER.balance;
        vm.recordLogs();
        vm.prank(BORROWER);
        v.stopAndWithdraw();
        assertEq(BORROWER.balance - ethBack, 0.0005 ether, "check reserve ETH comes back on exit");
        assertEq(address(v).balance, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bool sawStopped;
        bool sawRetired;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(v) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == keccak256("Stopped()")) {
                assertFalse(sawStopped);
                assertFalse(sawRetired);
                sawStopped = true;
            } else if (logs[i].topics[0] == keccak256("Retired()")) {
                assertTrue(sawStopped, "Stopped precedes Retired");
                assertFalse(sawRetired);
                sawRetired = true;
            }
        }
        assertTrue(sawRetired, "missing Retired");
        assertTrue(v.retired());
        assertFalse(v.active());
        assertEq(v.reserve(), 0);
        assertEq(IERC20(USDC).balanceOf(BORROWER), usdcBefore + 2e6);

        vm.prank(BORROWER);
        vm.expectRevert(ShieldVault.IsRetired.selector);
        v.activate(_rule(), 2e6);

        address payer = makeAddr("third-party payer");
        vm.deal(payer, 1 ether);
        vm.prank(payer);
        vm.expectRevert(ShieldFactory.IsRetired.selector);
        f.fundChecks{value: 0.0002 ether}(address(v), 0.0001 ether, swapData, minReact);
    }

    function test_refundsOnlyTheCallersSurplus_notETHAlreadyThere() public {
        vm.deal(AT, 0.01 ether);
        (, uint256 ethBefore) = _create();
        assertEq(AT.balance, 0.01 ether, "factory retains its starting ETH");
        assertLt(ethBefore - BORROWER.balance, 0.0007 ether);
        assertGt(ethBefore - BORROWER.balance, 0.0006 ether - 1, "caller paid reserve and swap");
    }

    function test_badSwapRejectedWholeCreateReverts() public {
        address predicted = f.nextVault();
        vm.startPrank(BORROWER);
        ISpokeManager(SPOKE).setUserPositionManager(GIVER, true);
        IERC20(USDC).approve(AT, 2e6);
        vm.expectPartialRevert(ShieldFactory.TooLittleReact.selector);
        f.create{value: 0.0007 ether}(
            _rule(), 2e6, 2e6, 0.0005 ether, 0.0001 ether, swapData, type(uint256).max
        );
        vm.stopPrank();
        assertEq(f.vaultOf(BORROWER), address(0));
        assertEq(IERC20(USDC).balanceOf(BORROWER), 5e6);
        assertEq(f.nextVault(), predicted);
        assertEq(predicted.code.length, 0);
    }

    function test_activeCreateWithoutReactRejected() public {
        vm.prank(BORROWER);
        vm.expectRevert(ShieldFactory.TooLittleEth.selector);
        f.create{value: 0.0005 ether}(_rule(), 2e6, 0, 0.0005 ether, 0, "", 0);

        // Inactive (paused) create without REACT must also revert so the Reactive hub cannot be drained
        ShieldVault.Rule memory paused;
        vm.prank(BORROWER);
        vm.expectRevert(ShieldFactory.TooLittleEth.selector);
        f.create{value: 0.0005 ether}(paused, 0, 0, 0.0005 ether, 0, "", 0);
    }

    function test_minReactEnforcedInCreateAndFundChecks() public {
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
            hub: address(hub),
            timerCodeHash: hub.timerCodeHash(),
            feedReserve: NVDA_RESERVE,
            minPoolLiquidity: 1e12,
            react: IERC20(REACT),
            bridge: IReactBridge(BRIDGE),
            router: ROUTER,
            minCheckReserve: 0.0005 ether,
            minReact: 1_000_000 ether
        });
        address strictAddr = address(0x5000000000000000000000000000000000000f02);
        deployCodeTo("ShieldFactory.sol:ShieldFactory", abi.encode(c, ids, pools), strictAddr);
        vm.setNonce(strictAddr, 1);
        ShieldFactory strict = ShieldFactory(payable(strictAddr));

        vm.prank(BORROWER);
        vm.expectPartialRevert(ShieldFactory.TooLittleReact.selector);
        strict.create{value: 0.0007 ether}(_rule(), 2e6, 0, 0.0005 ether, 0.0001 ether, swapData, 0);

        ShieldVault.Rule memory paused;
        vm.prank(BORROWER);
        vm.expectPartialRevert(ShieldFactory.TooLittleReact.selector);
        strict.create{value: 0.0007 ether}(paused, 0, 0, 0.0005 ether, 0.0001 ether, swapData, 0);

        (ShieldVault v,) = _create();
        stdstore.target(address(strict)).sig(strict.isVault.selector).with_key(address(v)).checked_write(true);
        vm.expectPartialRevert(ShieldFactory.TooLittleReact.selector);
        strict.fundChecks{value: 0.0002 ether}(address(v), 0.0001 ether, swapData, 0);
    }

    function test_fundChecksBridgesFromVaultAndTakeReactRecoversRejectedDelivery() public {
        (ShieldVault v,) = _create();
        address timer = hub.timerAddress(address(v));
        address payer = makeAddr("helper");
        vm.deal(payer, 1 ether);
        uint256 payerBefore = payer.balance;

        vm.recordLogs();
        vm.prank(payer);
        f.fundChecks{value: 0.0003 ether}(address(v), 0.0001 ether, swapData, minReact);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bool sawBridge;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == BRIDGE && logs[i].topics.length > 0 && logs[i].topics[0] == INITIAL_MESSAGE) {
                (address sender, address recipient) = abi.decode(logs[i].data, (address, address));
                assertEq(sender, address(v), "fundChecks bridge sender is the vault");
                assertEq(recipient, timer);
                sawBridge = true;
            }
        }
        assertTrue(sawBridge);
        assertEq(address(v).balance, 0.0005 ether, "vault ETH reserve unchanged by fundChecks");
        assertLt(payerBefore - payer.balance, 0.0003 ether, "unused bridge fee refunded to payer");
        assertEq(IERC20(REACT).balanceOf(AT), 0);
        assertEq(IERC20(REACT).balanceOf(address(v)), 0);

        // Simulate DeliveryRejection returning REACT to the vault
        deal(REACT, address(v), 3 ether);
        vm.prank(BORROWER);
        v.stopAndWithdraw();
        uint256 borrowerReactBefore = IERC20(REACT).balanceOf(BORROWER);
        vm.prank(BORROWER);
        uint256 recovered = v.takeReact();
        assertEq(recovered, 3 ether);
        assertEq(IERC20(REACT).balanceOf(BORROWER) - borrowerReactBefore, 3 ether);
        assertEq(IERC20(REACT).balanceOf(address(v)), 0);
    }

    function test_announcePaysHubAndSyncsWithdrawerAfterRetirement() public {
        uint256 nowTs = vm.getBlockTimestamp();
        vm.warp(nowTs - f.ANNOUNCE_GAP());
        (ShieldVault v,) = _create();
        address timer = hub.timerAddress(address(v));
        address delegate = makeAddr("smartWalletDelegate");

        vm.prank(BORROWER);
        v.stopAndWithdraw();
        vm.prank(BORROWER);
        v.setWithdrawer(delegate);

        // Too soon before ANNOUNCE_GAP
        vm.prank(BORROWER);
        vm.expectRevert(ShieldFactory.TooSoon.selector);
        f.announce{value: 0.0002 ether}(address(v), 0.0001 ether, swapData, minReact);

        vm.warp(nowTs);

        // Free announce rejected
        vm.prank(BORROWER);
        vm.expectRevert(ShieldFactory.TooLittleEth.selector);
        f.announce{value: 0.0001 ether}(address(v), 0, "", 0);

        uint256 borrowerBefore = BORROWER.balance;
        vm.recordLogs();
        vm.prank(BORROWER);
        f.announce{value: 0.0003 ether}(address(v), 0.0001 ether, swapData, minReact);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bool sawCreated;
        bool sawBridge;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == AT && logs[i].topics.length > 0 && logs[i].topics[0] == VAULT_CREATED) {
                (uint8 state, address w) = abi.decode(logs[i].data, (uint8, address));
                assertEq(state, 2);
                assertEq(w, delegate);
                assertEq(address(uint160(uint256(logs[i].topics[3]))), timer);
                sawCreated = true;
            } else if (logs[i].emitter == BRIDGE && logs[i].topics.length > 0 && logs[i].topics[0] == INITIAL_MESSAGE) {
                (address sender, address recipient) = abi.decode(logs[i].data, (address, address));
                assertEq(sender, address(v));
                assertEq(recipient, address(hub));
                assertGe(uint256(logs[i].topics[3]), f.MIN_REACT());
                sawBridge = true;
            }
        }
        assertTrue(sawCreated);
        assertTrue(sawBridge);
        assertLt(borrowerBefore - BORROWER.balance, 0.0003 ether);
        assertEq(IERC20(REACT).balanceOf(AT), 0);
        assertEq(IERC20(REACT).balanceOf(address(v)), 0);
    }
}
