// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {ShieldTimer, IReactiveBridge} from "../src/ShieldTimer.sol";
import {ShieldTimerHub} from "../src/ShieldTimerHub.sol";
import {ShieldVault} from "../src/ShieldVault.sol";

contract MockShieldTimerSystem {
    mapping(address subscriber => mapping(uint256 topic => bool)) public subscribed;
    mapping(address payer => uint256) public debt;
    bool public refuseUnsubscribe;
    uint256 public burnGas;
    ISystemContract.CallbackConfiguration_V_1_0[] private requests;
    address public requester;

    function subscribe(uint256, address, uint256 topic, uint256, uint256, uint256) external {
        require(!subscribed[msg.sender][topic]);
        _burn(burnGas);
        subscribed[msg.sender][topic] = true;
    }

    function unsubscribe(uint256, address, uint256 topic, uint256, uint256, uint256) external {
        require(!refuseUnsubscribe && subscribed[msg.sender][topic]);
        _burn(burnGas);
        subscribed[msg.sender][topic] = false;
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory cfg) external {
        requester = msg.sender;
        requests.push(cfg);
    }

    function requestCount() external view returns (uint256) {
        return requests.length;
    }

    function request(uint256 index) external view returns (ISystemContract.CallbackConfiguration_V_1_0 memory) {
        return requests[index];
    }

    function setDebt(address payer, uint256 amount) external {
        debt[payer] = amount;
    }

    function setRefuseUnsubscribe(bool refuse) external {
        refuseUnsubscribe = refuse;
    }

    function setBurnGas(uint256 gas_) external {
        burnGas = gas_;
    }

    function _burn(uint256 amount) private view {
        uint256 start = gasleft();
        while (start - gasleft() < amount) {}
    }

    receive() external payable {
        debt[msg.sender] -= msg.value;
    }
}

contract MockShieldTimerBridge is IReactiveBridge {
    address public recipient;
    uint256 public total;
    uint256 public calls;
    uint256 public lastId;
    bool public refuse;
    uint256 public burnGas;

    function setRefuse(bool refuse_) external {
        refuse = refuse_;
    }

    function setBurnGas(uint256 gas_) external {
        burnGas = gas_;
    }

    function bridge(uint256 uniqueish, address recipient_) external payable {
        require(!refuse);
        uint256 start = gasleft();
        while (start - gasleft() < burnGas) {}
        recipient = recipient_;
        total += msg.value;
        ++calls;
        lastId = uniqueish;
    }
}

contract ShieldTimerTest is Test {
    address private constant SYSTEM = 0x8888888888888888888888888888888888888888;
    address private constant CRON = 0x0000000000000000000000000000000000fffFfF;
    uint256 private constant BASE = 8453;
    uint256 private constant CRON_TOPIC = 0xe20b31294d84c3661ddc8f423abb9c70310d0cf172aa2714ead78029b325e3f4;
    uint256 private constant FEE = 0.25 ether;
    uint256 private constant MIN_START = 2 ether;
    uint256 private constant FRIDAY = 1795132800;
    uint256 private constant MONDAY_OPEN = FRIDAY + 3 days + 90 minutes;

    address private factory = makeAddr("factory");
    address private vault = makeAddr("vault");
    address private borrower = makeAddr("borrower");
    MockShieldTimerSystem private system;
    MockShieldTimerBridge private bridge;
    ShieldTimerHub private hub;

    function setUp() public {
        vm.chainId(1597);
        vm.warp(FRIDAY);
        vm.etch(SYSTEM, address(new MockShieldTimerSystem()).code);
        system = MockShieldTimerSystem(payable(SYSTEM));
        bridge = new MockShieldTimerBridge();
        hub = new ShieldTimerHub{value: 10 ether}(BASE, factory, FEE, MIN_START, bridge);
    }

    function test_hubDeploysCloneAtPredictedAddress() public {
        bytes memory initCode = abi.encodePacked(
            hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", hub.implementation(), hex"5af43d82803e903d91602b57fd5bf3"
        );
        bytes32 salt = bytes32(uint256(uint160(vault)));
        address predicted = address(
            uint160(uint256(keccak256(abi.encodePacked(hex"ff", address(hub), salt, keccak256(initCode)))))
        );
        assertEq(hub.timerAddress(vault), predicted);
        assertEq(hub.TIMER_CODEHASH(), keccak256(initCode));

        ShieldTimer timer = _create(0, 0);
        assertEq(address(timer), predicted);
        assertEq(address(timer).code.length, 45);
        assertEq(timer.vault(), vault);
        assertEq(timer.borrower(), borrower);
        assertTrue(system.subscribed(address(hub), hub.VAULT_CREATED()));
        assertTrue(system.subscribed(predicted, timer.STOPPED_TOPIC()));
        assertTrue(system.subscribed(predicted, timer.ACTIVATED_TOPIC()));
        assertTrue(system.subscribed(predicted, timer.RETIRED_TOPIC()));
        assertTrue(system.subscribed(predicted, timer.WITHDRAWER_TOPIC()));
        assertFalse(system.subscribed(predicted, CRON_TOPIC));
        assertEq(timer.withdrawer(), borrower);
        assertEq(timer.RETURN_GAS(), 400_000);
        assertEq(bytes32(timer.STOPPED_TOPIC()), ShieldVault.Stopped.selector);
        assertEq(bytes32(timer.ACTIVATED_TOPIC()), ShieldVault.Activated.selector);
        assertEq(bytes32(timer.RETIRED_TOPIC()), ShieldVault.Retired.selector);
        assertEq(bytes32(timer.WITHDRAWER_TOPIC()), ShieldVault.WithdrawerSet.selector);
        assertEq(timer.CRON_TOPIC(), CRON_TOPIC);
    }

    function test_mismatchRefusedForNewAndExistingTimer() public {
        address wrong = makeAddr("wrong");
        _snapshot(1, 10, 3, wrong);
        assertEq(hub.timerCount(), 0);
        assertEq(hub.timerAddress(vault).code.length, 0);

        ShieldTimer timer = _create(0, MIN_START + FEE);
        _snapshot(1, 11, 0, wrong);
        assertEq(hub.timerCount(), 1);
        assertFalse(timer.running());
    }

    function test_startsOnlyWhenFundedAndRepaysRegistrationOnce() public {
        uint256 hubBalance = address(hub).balance;
        ShieldTimer timer = _create(1, MIN_START + FEE - 1);
        // the hub is repaid as soon as REACT is here; the start waits for MIN_START after the fee
        assertFalse(timer.running());
        assertTrue(timer.feePaid());
        assertEq(address(hub).balance, hubBalance + FEE);
        assertEq(address(timer).balance, MIN_START - 1);
        _tick(timer);
        assertEq(system.requestCount(), 0);

        vm.deal(address(timer), MIN_START);
        vm.prank(makeAddr("anyone"));
        timer.poke();
        assertTrue(timer.running());
        assertTrue(timer.feePaid());
        assertEq(address(timer).balance, MIN_START);
        assertEq(address(hub).balance, hubBalance + FEE);

        _lifecycle(timer, timer.STOPPED_TOPIC(), 11, 0);
        _lifecycle(timer, timer.ACTIVATED_TOPIC(), 11, 1);
        assertTrue(timer.running());
        assertEq(address(hub).balance, hubBalance + FEE);
    }

    function test_weekdayWeekendAndFirstAfterWindow() public {
        ShieldTimer timer = _create(1, MIN_START + FEE);
        _tick(timer);
        assertEq(system.requestCount(), 1);

        vm.warp(FRIDAY + 1 hours - 1);
        _tick(timer);
        assertEq(system.requestCount(), 1);
        vm.warp(FRIDAY + 1 hours);
        _tick(timer);
        assertEq(system.requestCount(), 2);

        uint256 fridayLast = FRIDAY + 19 hours + 45 minutes;
        vm.warp(fridayLast);
        _tick(timer);
        assertEq(system.requestCount(), 3);
        vm.warp(FRIDAY + 20 hours - 1);
        _tick(timer);
        assertEq(system.requestCount(), 3);
        vm.warp(FRIDAY + 20 hours);
        _tick(timer);
        assertEq(system.requestCount(), 4);

        vm.warp(FRIDAY + 20 hours + 10 minutes - 1);
        _tick(timer);
        assertEq(system.requestCount(), 4);
        vm.warp(FRIDAY + 20 hours + 10 minutes);
        _tick(timer);
        assertEq(system.requestCount(), 5);
        vm.warp(FRIDAY + 20 hours + 23 minutes);
        _tick(timer);
        assertEq(system.requestCount(), 6);

        vm.warp(MONDAY_OPEN - 5 minutes);
        _tick(timer);
        assertEq(system.requestCount(), 7);
        vm.warp(MONDAY_OPEN + 5 minutes - 1);
        _tick(timer);
        assertEq(system.requestCount(), 7);
        vm.warp(MONDAY_OPEN + 5 minutes);
        _tick(timer);
        assertEq(system.requestCount(), 8);
        vm.warp(MONDAY_OPEN + 20 minutes);
        _tick(timer);
        assertEq(system.requestCount(), 8);
        vm.warp(MONDAY_OPEN + 65 minutes);
        _tick(timer);
        assertEq(system.requestCount(), 9);

        ISystemContract.CallbackConfiguration_V_1_0 memory cfg = system.request(8);
        assertEq(system.requester(), address(timer));
        assertEq(cfg.chainId, BASE);
        assertEq(cfg.recipient, vault);
        assertEq(cfg.gasLimit, 4_000_000);
        assertEq(cfg.payload, abi.encodeCall(ShieldVault.protectByReactive, (address(0))));
    }

    function test_refusedCallbackDoesNotAdvanceClock() public {
        ShieldTimer timer = _create(1, MIN_START + FEE);
        vm.mockCallRevert(
            SYSTEM, abi.encodeWithSelector(ISystemContract.requestCallbackV_1_0.selector), bytes("refused")
        );
        _tick(timer);
        assertEq(timer.lastCheck(), 0);
        assertEq(system.requestCount(), 0);

        vm.clearMockedCalls();
        _tick(timer);
        assertEq(timer.lastCheck(), FRIDAY);
        assertEq(system.requestCount(), 1);
    }

    function test_stoppedPausesAndActivatedResumesWhenFunded() public {
        ShieldTimer timer = _create(1, MIN_START + FEE);
        _tick(timer);
        _lifecycle(timer, timer.STOPPED_TOPIC(), 11, 0);

        assertFalse(timer.running());
        assertFalse(system.subscribed(address(timer), CRON_TOPIC));
        assertTrue(system.subscribed(address(timer), timer.STOPPED_TOPIC()));
        assertTrue(system.subscribed(address(timer), timer.ACTIVATED_TOPIC()));
        assertTrue(system.subscribed(address(timer), timer.RETIRED_TOPIC()));
        assertTrue(system.subscribed(address(timer), timer.WITHDRAWER_TOPIC()));
        assertEq(address(timer).balance, MIN_START);

        vm.warp(FRIDAY + 1 hours);
        _tick(timer);
        assertEq(system.requestCount(), 1);

        vm.deal(address(timer), MIN_START - 1);
        _lifecycle(timer, timer.ACTIVATED_TOPIC(), 11, 1);
        assertFalse(timer.running());
        vm.deal(address(timer), MIN_START);
        timer.poke();
        assertTrue(timer.running());
        _tick(timer);
        assertEq(system.requestCount(), 2);
        assertEq(bridge.calls(), 0);
    }

    function test_retiredIsTerminalAndPokePaysDebtAndBridgesHome() public {
        ShieldTimer timer = _create(1, MIN_START + FEE);
        uint256 keep = timer.LAST_BILL();
        _lifecycle(timer, timer.STOPPED_TOPIC(), 11, 0);
        _lifecycle(timer, timer.RETIRED_TOPIC(), 11, 1);
        assertEq(timer.state(), 2);
        assertEq(timer.subscriptions(), 0);
        assertFalse(timer.running());
        assertEq(bridge.calls(), 1);
        assertEq(bridge.recipient(), borrower);
        assertEq(bridge.total(), MIN_START - keep);
        assertEq(address(timer).balance, keep);
        uint256 firstId = bridge.lastId();

        _lifecycle(timer, timer.ACTIVATED_TOPIC(), 12, 0);
        _tick(timer);
        assertEq(timer.state(), 2);
        assertEq(system.requestCount(), 0);
        assertEq(bridge.calls(), 1);

        // reconcile (or poke) sweeps the LAST_BILL left on the timer
        _snapshot(1, 13, 0, address(timer));
        assertEq(bridge.calls(), 2);
        assertEq(bridge.total(), MIN_START);
        assertEq(address(timer).balance, 0);
        uint256 secondId = bridge.lastId();
        assertNotEq(secondId, firstId);

        // REACT that lands without running receive (e.g. a bridge mint): debt first, refused bridge keeps it
        vm.deal(address(timer), 2 ether);
        system.setDebt(address(timer), 0.5 ether);
        bridge.setRefuse(true);
        vm.prank(makeAddr("keeper"));
        timer.poke();
        assertEq(system.debt(address(timer)), 0);
        assertEq(address(timer).balance, 1.5 ether);
        assertEq(bridge.calls(), 2);

        bridge.setRefuse(false);
        timer.poke();
        assertEq(bridge.calls(), 3);
        assertEq(bridge.total(), 3.5 ether);
        assertEq(address(timer).balance, 0);
        assertNotEq(bridge.lastId(), secondId);

        // a late delivery with enough gas goes straight home
        (bool ok,) = address(timer).call{value: 0.5 ether}("");
        assertTrue(ok);
        assertEq(bridge.calls(), 4);
        assertEq(bridge.total(), 4 ether);
        assertEq(address(timer).balance, 0);
    }

    function test_borrowerWithdrawsOnReactiveWhenUnsubscribeAndBridgeFail() public {
        uint256 hubBalance = address(hub).balance;
        ShieldTimer timer = _create(1, MIN_START + FEE);
        address payable to = payable(makeAddr("borrower on reactive"));
        vm.prank(borrower);
        vm.expectRevert(ShieldTimer.NotRetired.selector);
        timer.borrowerWithdraw(to);

        system.setRefuseUnsubscribe(true);
        bridge.setRefuse(true);
        _lifecycle(timer, timer.RETIRED_TOPIC(), 11, 0);
        assertEq(timer.state(), 2);
        assertEq(address(timer).balance, MIN_START);

        vm.prank(makeAddr("stranger"));
        vm.expectRevert(ShieldTimer.NotBorrower.selector);
        timer.borrowerWithdraw(to);

        vm.prank(borrower);
        vm.expectRevert(ShieldTimer.NotBorrower.selector);
        timer.borrowerWithdraw(payable(address(0)));

        system.setRefuseUnsubscribe(false);
        vm.prank(borrower);
        timer.borrowerWithdraw(to);
        assertEq(to.balance, MIN_START);
        assertEq(address(timer).balance, 0);
        assertEq(address(hub).balance, hubBalance + FEE);
        assertEq(timer.subscriptions(), 0);
    }

    function test_returnBeforeUnsubscribe_andNoDuplicateBridgeOnRepeatedRetired() public {
        ShieldTimer timer = _create(1, MIN_START + FEE);
        uint256 keep = timer.LAST_BILL();
        system.setRefuseUnsubscribe(true);
        uint256 g0 = gasleft();
        _lifecycle(timer, timer.RETIRED_TOPIC(), 11, 0);
        uint256 retireGas = g0 - gasleft();
        assertLt(retireGas, 900_000, "reaction gas under Reactive ceiling");
        assertEq(timer.state(), 2);
        assertFalse(timer.running());
        // Returned home immediately even though unsubscribe failed!
        assertEq(bridge.calls(), 1);
        assertEq(bridge.total(), MIN_START - keep);
        assertEq(address(timer).balance, keep);
        assertEq(timer.subscriptions(), 31);

        // Repeated Retired / Cron tick while balance <= LAST_BILL cleans up subscriptions WITHOUT calling bridge again
        system.setRefuseUnsubscribe(false);
        _lifecycle(timer, timer.RETIRED_TOPIC(), 11, 1);
        assertEq(timer.subscriptions(), 0);
        assertEq(bridge.calls(), 1);

        timer.poke();
        assertEq(bridge.calls(), 2);
        assertEq(bridge.total(), MIN_START);
        assertEq(address(timer).balance, 0);
    }

    function test_failedBridgeRetriesOnRepeatedRetiredAndKeepsRecoverySubsUntilEmpty() public {
        ShieldTimer timer = _create(1, MIN_START + FEE);
        uint256 keep = timer.LAST_BILL();
        bridge.setRefuse(true);
        _lifecycle(timer, timer.RETIRED_TOPIC(), 11, 0);
        assertEq(bridge.calls(), 0);
        assertEq(address(timer).balance, MIN_START);
        // Stopped/Activated are dropped; Cron (bounded retries), Retired & WithdrawerSet stay until funds leave
        assertTrue(system.subscribed(address(timer), CRON_TOPIC));
        assertFalse(system.subscribed(address(timer), timer.STOPPED_TOPIC()));
        assertFalse(system.subscribed(address(timer), timer.ACTIVATED_TOPIC()));
        assertTrue(system.subscribed(address(timer), timer.RETIRED_TOPIC()));
        assertTrue(system.subscribed(address(timer), timer.WITHDRAWER_TOPIC()));

        bridge.setRefuse(false);
        // Repeated Retired() from late protectByReactive completes the return and drops recovery subs
        _lifecycle(timer, timer.RETIRED_TOPIC(), 12, 0);
        assertEq(bridge.calls(), 1);
        assertEq(bridge.total(), MIN_START - keep);
        assertEq(address(timer).balance, keep);
        assertEq(timer.subscriptions(), 0);
    }

    function test_debtDuringRetirementAndLateInitializationCompleteExit() public {
        // Case A: timer in debt when Retired arrives
        ShieldTimer timer = _create(1, MIN_START + FEE);
        system.setDebt(address(timer), MIN_START + 0.5 ether);
        _lifecycle(timer, timer.RETIRED_TOPIC(), 11, 0);
        assertEq(timer.state(), 2);
        assertEq(bridge.calls(), 0);
        assertTrue(system.subscribed(address(timer), timer.RETIRED_TOPIC()));

        // Top-up arrives later -> settles debt and sends excess home
        vm.deal(address(this), 2 ether);
        (bool ok,) = address(timer).call{value: 2 ether}("");
        assertTrue(ok);
        assertEq(system.debt(address(timer)), 0);
        assertEq(bridge.calls(), 1);
        assertEq(bridge.total(), 1.5 ether);
        assertEq(address(timer).balance, 0);
        assertEq(timer.subscriptions(), 0);

        // Case B: late initialize with state == 2 when bridge refuses initially, then poke recovers
        address vault2 = makeAddr("vault2");
        address predicted2 = hub.timerAddress(vault2);
        vm.deal(predicted2, 1 ether);
        bridge.setRefuse(true);
        uint256 g0 = gasleft();
        _snapshotFor(vault2, borrower, 2, 10, 3, predicted2);
        assertLt(g0 - gasleft(), 900_000, "hub late deploy under Reactive ceiling");
        ShieldTimer t2 = ShieldTimer(payable(predicted2));
        assertEq(t2.state(), 2);
        assertEq(bridge.calls(), 1);
        assertEq(address(t2).balance, 1 ether - FEE);

        bridge.setRefuse(false);
        t2.poke();
        assertEq(bridge.calls(), 2);
        assertEq(bridge.total(), 1.5 ether + (1 ether - FEE));
        assertEq(address(t2).balance, 0);
    }

    function test_lateRegistrationForRetiredVaultDefersSweep() public {
        uint256 g0 = gasleft();
        ShieldTimer timer = _create(2, MIN_START);
        assertLt(g0 - gasleft(), 900_000, "hub react under Reactive ceiling");
        assertEq(timer.state(), 2);
        assertEq(timer.subscriptions(), 0);
        // the hub's fee comes back first, the rest goes home in the same registration
        assertTrue(timer.feePaid());
        assertEq(bridge.calls(), 1);
        assertEq(bridge.recipient(), borrower);
        assertEq(bridge.total(), MIN_START - FEE);
        assertEq(address(timer).balance, 0);

        timer.poke();
        assertEq(bridge.calls(), 1);
    }

    function test_outOfOrderAndDuplicateLifecycleLogsAndSnapshotsAreIgnored() public {
        ShieldTimer timer = _create(1, MIN_START + FEE);
        _lifecycle(timer, timer.STOPPED_TOPIC(), 11, 4);
        _lifecycle(timer, timer.ACTIVATED_TOPIC(), 11, 3);
        _snapshot(1, 10, 99, address(timer));
        assertFalse(timer.running());
        assertEq(timer.lastBaseBlock(), 11);
        assertEq(timer.lastBaseLogIndex(), 4);

        _lifecycle(timer, timer.ACTIVATED_TOPIC(), 11, 5);
        _lifecycle(timer, timer.STOPPED_TOPIC(), 11, 4);
        _lifecycle(timer, timer.ACTIVATED_TOPIC(), 11, 5);
        assertTrue(timer.running());
        assertEq(timer.lastBaseLogIndex(), 5);

        _snapshot(0, 12, 0, address(timer));
        _lifecycle(timer, timer.ACTIVATED_TOPIC(), 11, 6);
        assertFalse(timer.running());
        _snapshot(1, 13, 0, address(timer));
        assertTrue(timer.running());
        assertEq(hub.timerCount(), 1);
    }

    function test_delayedRetirementStillWinsAfterLaterStop() public {
        ShieldTimer timer = _create(1, MIN_START + FEE);
        uint256 keep = timer.LAST_BILL();
        _lifecycle(timer, timer.STOPPED_TOPIC(), 12, 0);
        _lifecycle(timer, timer.RETIRED_TOPIC(), 11, 2);
        assertEq(timer.state(), 2);
        assertEq(timer.lastBaseBlock(), 12);
        assertEq(timer.subscriptions(), 0);
        assertEq(bridge.calls(), 1);
        assertEq(bridge.total(), MIN_START - keep);
        assertEq(address(timer).balance, keep);
    }

    function test_unifiedRegFeeAcrossAutoPokeAndBorrowerWithdraw() public {
        uint256 hubBalance = address(hub).balance;
        // 1) Auto-return with 1.5 ether > regFee + LAST_BILL
        ShieldTimer timer = _create(1, 1.5 ether);
        uint256 keep = timer.LAST_BILL();
        assertFalse(timer.running());
        assertTrue(timer.feePaid()); // repaid on arrival, before any start or exit

        _lifecycle(timer, timer.RETIRED_TOPIC(), 11, 0);
        assertTrue(timer.feePaid());
        assertEq(timer.feePaidAmount(), FEE);
        assertEq(address(hub).balance, hubBalance + FEE);
        assertEq(bridge.calls(), 1);
        assertEq(bridge.total(), 1.5 ether - keep - FEE);
        assertEq(address(timer).balance, keep);

        timer.poke();
        assertEq(bridge.calls(), 2);
        assertEq(bridge.total(), 1.5 ether - FEE);
        assertEq(address(timer).balance, 0);

        // 2) Small balance (0.3 ether): on arrival the fee is paid from what is above LAST_BILL (0.2),
        //    the rest of it (0.05) and the 0.05 left over go out on poke
        address v2 = makeAddr("v2");
        ShieldTimer t2 = _createFor(v2, borrower, 1, 0.3 ether);
        assertEq(t2.feePaidAmount(), 0.2 ether);
        assertEq(address(t2).balance, keep);
        _lifecycleOn(t2, v2, t2.RETIRED_TOPIC(), 11, 0);
        assertEq(address(hub).balance, hubBalance + FEE + 0.2 ether);
        assertEq(bridge.calls(), 2);
        assertEq(address(t2).balance, keep);

        t2.poke();
        assertEq(t2.feePaidAmount(), FEE);
        assertTrue(t2.feePaid());
        assertEq(address(hub).balance, hubBalance + 2 * FEE);
        assertEq(bridge.calls(), 3);
        assertEq(bridge.total(), (1.5 ether - FEE) + (0.3 ether - FEE));
        assertEq(address(t2).balance, 0);

        // 3) borrowerWithdraw pays regFee under the exact same waterfall even on tiny balance (0.18 < 0.25)
        address v3 = makeAddr("v3");
        ShieldTimer t3 = _createFor(v3, borrower, 1, 0.18 ether);
        assertEq(t3.feePaidAmount(), 0.08 ether); // partial fee above LAST_BILL, same waterfall
        bridge.setRefuse(true);
        _lifecycleOn(t3, v3, t3.RETIRED_TOPIC(), 11, 0);
        address payable to = payable(makeAddr("to3"));
        vm.prank(borrower);
        t3.borrowerWithdraw(to);
        assertEq(t3.feePaidAmount(), 0.18 ether);
        assertEq(address(hub).balance, hubBalance + 2 * FEE + 0.18 ether);
        assertEq(to.balance, 0);
        assertEq(address(t3).balance, 0);
    }

    function test_smartWalletWithdrawerViaEventAndAnnounce_ignoresStaleAndRevoked() public {
        address smartWallet = makeAddr("smartWallet");
        address delegate1 = makeAddr("delegate1");
        address delegate2 = makeAddr("delegate2");

        ShieldTimer timer = _createFor(vault, smartWallet, 1, MIN_START + FEE);
        bridge.setRefuse(true);
        _lifecycleOn(timer, vault, timer.RETIRED_TOPIC(), 11, 0);
        assertTrue(system.subscribed(address(timer), timer.WITHDRAWER_TOPIC()));

        // Smart wallet delegates on Base after retirement while bridge fails (works without Base->Reactive bridge)
        _withdrawerLog(timer, vault, delegate1, 12, 0);
        assertEq(timer.withdrawer(), delegate1);

        // Stale WithdrawerSet ignored
        _withdrawerLog(timer, vault, makeAddr("stale"), 11, 5);
        assertEq(timer.withdrawer(), delegate1);

        // Rotate delegate via reconcile (announce) and revoke delegate1
        _snapshotFor(vault, smartWallet, 2, 13, 0, address(timer), delegate2);
        assertEq(timer.withdrawer(), delegate2);

        address payable out = payable(makeAddr("reactiveEOA"));
        vm.prank(delegate1);
        vm.expectRevert(ShieldTimer.NotBorrower.selector);
        timer.borrowerWithdraw(out);

        vm.prank(delegate2);
        timer.borrowerWithdraw(out);
        assertEq(out.balance, MIN_START);
        assertEq(address(timer).balance, 0);
        assertEq(timer.subscriptions(), 0);
    }

    function test_pausedVaultRepaysHubWhenReactArrives() public {
        uint256 hubBalance = address(hub).balance;
        ShieldTimer timer = _create(0, 0);
        assertEq(address(hub).balance, hubBalance);
        assertFalse(timer.feePaid());

        (bool ok,) = address(timer).call{value: 5 ether}("");
        assertTrue(ok);
        assertEq(timer.state(), 0);
        assertFalse(timer.running());
        assertTrue(timer.feePaid());
        assertEq(address(hub).balance, hubBalance + FEE);
        assertEq(address(timer).balance, 5 ether - FEE);

        // more REACT later never charges the fee twice
        (ok,) = address(timer).call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(address(hub).balance, hubBalance + FEE);
    }

    function test_cronRetriesRefusedReturnThenStopsAfterMaxRetries() public {
        ShieldTimer timer = _create(1, MIN_START + FEE);
        uint256 keep = timer.LAST_BILL();
        bridge.setRefuse(true);
        _lifecycle(timer, timer.RETIRED_TOPIC(), 11, 0);
        assertEq(bridge.calls(), 0);
        assertTrue(system.subscribed(address(timer), CRON_TOPIC));

        _tick(timer);
        assertEq(timer.retries(), 1);
        assertEq(bridge.calls(), 0);

        // the bridge works again: the next Cron tick takes the REACT home and drops every subscription
        bridge.setRefuse(false);
        _tick(timer);
        assertEq(bridge.calls(), 1);
        assertEq(bridge.total(), MIN_START - keep);
        assertEq(timer.subscriptions(), 0);

        // bounded: a bridge that never recovers stops costing Cron ticks after MAX_RETRIES
        address v2 = makeAddr("v2");
        ShieldTimer t2 = _createFor(v2, borrower, 1, MIN_START + FEE);
        bridge.setRefuse(true);
        _lifecycleOn(t2, v2, t2.RETIRED_TOPIC(), 11, 0);
        for (uint256 i; i < t2.MAX_RETRIES(); ++i) {
            _tick(t2);
        }
        assertEq(t2.retries(), t2.MAX_RETRIES());
        assertFalse(system.subscribed(address(t2), CRON_TOPIC));
        assertTrue(system.subscribed(address(t2), t2.RETIRED_TOPIC()));
        assertTrue(system.subscribed(address(t2), t2.WITHDRAWER_TOPIC()));
        // manual recovery still works
        bridge.setRefuse(false);
        t2.poke();
        assertEq(address(t2).balance, 0);
        assertEq(t2.subscriptions(), 0);
    }

    function test_exhaustedRetriesNeverCallBridgeEvenIfUnsubscribeFails() public {
        ShieldTimer timer = _create(1, MIN_START + FEE);
        bridge.setRefuse(true);
        _lifecycle(timer, timer.RETIRED_TOPIC(), 11, 0);
        system.setRefuseUnsubscribe(true);
        for (uint256 i; i < timer.MAX_RETRIES(); ++i) {
            _tick(timer);
        }
        bridge.setRefuse(false);
        // cron could not be dropped, yet further ticks no longer try the bridge
        _tick(timer);
        _tick(timer);
        assertEq(bridge.calls(), 0);
        assertTrue(system.subscribed(address(timer), CRON_TOPIC));
        // once unsubscribe works again the next tick drops Cron; manual poke still takes the REACT home
        system.setRefuseUnsubscribe(false);
        _tick(timer);
        assertFalse(system.subscribed(address(timer), CRON_TOPIC));
        assertEq(bridge.calls(), 0);
        timer.poke();
        assertEq(bridge.calls(), 1);
        assertEq(address(timer).balance, 0);
    }

    function test_activationNeverSpendsTheReactionBillOnTheFee() public {
        // exactly the fee is here: it must not all go to the hub, LAST_BILL stays for the reaction's bill
        ShieldTimer timer = _create(0, FEE);
        assertEq(address(timer).balance, timer.LAST_BILL());
        assertEq(timer.feePaidAmount(), FEE - timer.LAST_BILL());
        _lifecycle(timer, timer.ACTIVATED_TOPIC(), 11, 0);
        assertEq(address(timer).balance, timer.LAST_BILL());
        // Retired is subscribed first, so an exit is still seen
        assertTrue(system.subscribed(address(timer), timer.RETIRED_TOPIC()));
    }

    function test_refusedCronSubscriptionKeepsEarlierSteps() public {
        uint256 hubBalance = address(hub).balance;
        ShieldTimer timer = _create(0, MIN_START + FEE);
        assertEq(address(hub).balance, hubBalance + FEE);
        // make only the Cron subscribe fail: lifecycle subs exist, the next subscribe (Cron) is refused
        vm.mockCallRevert(SYSTEM, abi.encodeWithSelector(MockShieldTimerSystem.subscribe.selector, block.chainid), "");
        _lifecycle(timer, timer.ACTIVATED_TOPIC(), 11, 0);
        assertFalse(timer.running());
        assertEq(timer.subscriptions(), 23); // Stopped | Activated | Retired | Withdrawer, no Cron
        assertEq(address(hub).balance, hubBalance + FEE);
        vm.clearMockedCalls();
        timer.poke();
        assertTrue(timer.running());
    }

    function test_worstCaseGasFitsReactiveCapAndResumes() public {
        // every subscribe/unsubscribe and the bridge use nearly their whole gas allowance (100k / 400k)
        system.setBurnGas(40000);
        bridge.setBurnGas(200_000);

        // start: four lifecycle subscriptions fill the maintain budget, Cron is added by the next poke
        address predicted = hub.timerAddress(vault);
        vm.deal(predicted, MIN_START + FEE);
        IReactive.LogRecord memory created;
        created.chainId = BASE;
        created.contractAddress = factory;
        created.topic0 = hub.VAULT_CREATED();
        created.topic1 = uint160(borrower);
        created.topic2 = uint160(vault);
        created.topic3 = uint160(predicted);
        created.data = abi.encode(uint256(1), borrower);
        created.blockNumber = 10;
        created.logIndex = 3;
        vm.prank(SYSTEM);
        (bool ok,) = address(hub).call{gas: 900_000}(abi.encodeCall(hub.react, (created)));
        assertTrue(ok, "deploy reaction fits 900k");
        ShieldTimer timer = ShieldTimer(payable(predicted));
        assertEq(timer.vault(), vault);
        for (uint256 i; i < 3 && !timer.running(); ++i) {
            timer.poke{gas: 900_000}();
        }
        assertTrue(timer.running());

        // exit: the return goes first, cleanup takes what fits, the rest is finished later
        IReactive.LogRecord memory retired;
        retired.chainId = BASE;
        retired.contractAddress = vault;
        retired.topic0 = timer.RETIRED_TOPIC();
        retired.blockNumber = 11;
        vm.prank(SYSTEM);
        (ok,) = address(timer).call{gas: 900_000}(abi.encodeCall(timer.react, (retired)));
        assertTrue(ok, "retire reaction fits 900k");
        assertEq(timer.state(), 2);
        assertEq(bridge.calls(), 1);
        assertEq(address(timer).balance, timer.LAST_BILL());

        // LAST_BILL stays for the system's charge of that reaction; a poke sweeps it and any unfinished cleanup
        for (uint256 i; i < 3 && (timer.subscriptions() != 0 || address(timer).balance != 0); ++i) {
            timer.poke{gas: 900_000}();
        }
        assertEq(timer.subscriptions(), 0);
        assertEq(address(timer).balance, 0);
    }

    function _create(uint8 state, uint256 funding) private returns (ShieldTimer timer) {
        return _createFor(vault, borrower, state, funding);
    }

    function _createFor(address v, address b, uint8 state, uint256 funding) private returns (ShieldTimer timer) {
        address predicted = hub.timerAddress(v);
        vm.deal(predicted, funding);
        _snapshotFor(v, b, state, 10, 3, predicted);
        timer = ShieldTimer(payable(hub.timerOf(v)));
    }

    function _snapshot(uint8 state, uint256 baseBlock, uint256 logIndex, address expected) private {
        _snapshotFor(vault, borrower, state, baseBlock, logIndex, expected);
    }

    function _snapshotFor(
        address v,
        address b,
        uint8 state,
        uint256 baseBlock,
        uint256 logIndex,
        address expected
    ) private {
        _snapshotFor(v, b, state, baseBlock, logIndex, expected, b);
    }

    function _snapshotFor(
        address v,
        address b,
        uint8 state,
        uint256 baseBlock,
        uint256 logIndex,
        address expected,
        address withdrawer_
    ) private {
        IReactive.LogRecord memory log_;
        log_.chainId = BASE;
        log_.contractAddress = factory;
        log_.topic0 = hub.VAULT_CREATED();
        log_.topic1 = uint160(b);
        log_.topic2 = uint160(v);
        log_.topic3 = uint160(expected);
        log_.data = abi.encode(state, withdrawer_);
        log_.blockNumber = baseBlock;
        log_.logIndex = logIndex;
        vm.prank(SYSTEM);
        hub.react(log_);
    }

    function _lifecycle(ShieldTimer timer, uint256 topic, uint256 baseBlock, uint256 logIndex) private {
        _lifecycleOn(timer, vault, topic, baseBlock, logIndex);
    }

    function _lifecycleOn(ShieldTimer timer, address v, uint256 topic, uint256 baseBlock, uint256 logIndex) private {
        IReactive.LogRecord memory log_;
        log_.chainId = BASE;
        log_.contractAddress = v;
        log_.topic0 = topic;
        log_.blockNumber = baseBlock;
        log_.logIndex = logIndex;
        vm.prank(SYSTEM);
        timer.react(log_);
    }

    function _withdrawerLog(ShieldTimer timer, address v, address w, uint256 baseBlock, uint256 logIndex) private {
        IReactive.LogRecord memory log_;
        log_.chainId = BASE;
        log_.contractAddress = v;
        log_.topic0 = timer.WITHDRAWER_TOPIC();
        log_.topic1 = uint160(w);
        log_.blockNumber = baseBlock;
        log_.logIndex = logIndex;
        vm.prank(SYSTEM);
        timer.react(log_);
    }

    function _tick(ShieldTimer timer) private {
        IReactive.LogRecord memory log_;
        log_.chainId = block.chainid;
        log_.contractAddress = CRON;
        log_.topic0 = CRON_TOPIC;
        vm.prank(SYSTEM);
        timer.react(log_);
    }
}
