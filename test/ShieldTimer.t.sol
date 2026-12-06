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
    ISystemContract.CallbackConfiguration_V_1_0[] private requests;
    address public requester;

    function subscribe(uint256, address, uint256 topic, uint256, uint256, uint256) external {
        require(!subscribed[msg.sender][topic]);
        subscribed[msg.sender][topic] = true;
    }

    function unsubscribe(uint256, address, uint256 topic, uint256, uint256, uint256) external {
        require(!refuseUnsubscribe && subscribed[msg.sender][topic]);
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

    function setRefuse(bool refuse_) external {
        refuse = refuse_;
    }

    function bridge(uint256 uniqueish, address recipient_) external payable {
        require(!refuse);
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
        assertFalse(system.subscribed(predicted, CRON_TOPIC));
        assertEq(bytes32(timer.STOPPED_TOPIC()), ShieldVault.Stopped.selector);
        assertEq(bytes32(timer.ACTIVATED_TOPIC()), ShieldVault.Activated.selector);
        assertEq(bytes32(timer.RETIRED_TOPIC()), ShieldVault.Retired.selector);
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
        assertFalse(timer.running());
        assertFalse(timer.feePaid());
        _tick(timer);
        assertEq(system.requestCount(), 0);
        assertEq(address(hub).balance, hubBalance);

        vm.deal(address(timer), MIN_START + FEE);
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
        timer.borrowerWithdraw(to);
        assertEq(to.balance, MIN_START);
        assertEq(address(timer).balance, 0);
    }

    function test_deferredSweepWaitsForSubscriptionCleanup() public {
        ShieldTimer timer = _create(1, MIN_START + FEE);
        uint256 keep = timer.LAST_BILL();
        system.setRefuseUnsubscribe(true);
        _lifecycle(timer, timer.RETIRED_TOPIC(), 11, 0);
        assertEq(timer.state(), 2);
        assertFalse(timer.running());
        assertEq(timer.subscriptions(), 15);
        timer.poke();
        assertEq(bridge.calls(), 0);

        system.setRefuseUnsubscribe(false);
        _tick(timer);
        assertEq(timer.subscriptions(), 0);
        assertEq(bridge.calls(), 1);
        assertEq(bridge.total(), MIN_START - keep);
        assertEq(address(timer).balance, keep);

        timer.poke();
        assertEq(bridge.calls(), 2);
        assertEq(bridge.total(), MIN_START);
        assertEq(address(timer).balance, 0);
    }

    function test_lateRegistrationForRetiredVaultDefersSweep() public {
        ShieldTimer timer = _create(2, MIN_START);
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

    function test_retiredBeforeStartPaysRegFeeAndBridgesRestKeepingLastBill() public {
        uint256 hubBalance = address(hub).balance;
        ShieldTimer timer = _create(1, 1.5 ether);
        uint256 keep = timer.LAST_BILL();
        assertFalse(timer.running());
        assertFalse(timer.feePaid());

        _lifecycle(timer, timer.RETIRED_TOPIC(), 11, 0);
        assertTrue(timer.feePaid());
        assertEq(address(hub).balance, hubBalance + FEE);
        assertEq(bridge.calls(), 1);
        assertEq(bridge.total(), 1.5 ether - keep - FEE);
        assertEq(address(timer).balance, keep);

        timer.poke();
        assertEq(bridge.calls(), 2);
        assertEq(bridge.total(), 1.5 ether - FEE);
        assertEq(address(timer).balance, 0);
    }

    function test_retiredBeforeStartWithTinyBalanceWaitsForPoke() public {
        uint256 hubBalance = address(hub).balance;
        ShieldTimer timer = _create(1, 0.3 ether);
        _lifecycle(timer, timer.RETIRED_TOPIC(), 11, 0);
        assertFalse(timer.feePaid());
        assertEq(address(hub).balance, hubBalance);
        assertEq(bridge.calls(), 0);
        assertEq(address(timer).balance, 0.3 ether);

        timer.poke();
        assertTrue(timer.feePaid());
        assertEq(address(hub).balance, hubBalance + FEE);
        assertEq(bridge.calls(), 1);
        assertEq(bridge.total(), 0.3 ether - FEE);
        assertEq(address(timer).balance, 0);
    }

    function _create(uint8 state, uint256 funding) private returns (ShieldTimer timer) {
        address predicted = hub.timerAddress(vault);
        vm.deal(predicted, funding);
        _snapshot(state, 10, 3, predicted);
        timer = ShieldTimer(payable(hub.timerOf(vault)));
    }

    function _snapshot(uint8 state, uint256 baseBlock, uint256 logIndex, address expected) private {
        IReactive.LogRecord memory log_;
        log_.chainId = BASE;
        log_.contractAddress = factory;
        log_.topic0 = hub.VAULT_CREATED();
        log_.topic1 = uint160(borrower);
        log_.topic2 = uint160(vault);
        log_.topic3 = uint160(expected);
        log_.data = abi.encode(state);
        log_.blockNumber = baseBlock;
        log_.logIndex = logIndex;
        vm.prank(SYSTEM);
        hub.react(log_);
    }

    function _lifecycle(ShieldTimer timer, uint256 topic, uint256 baseBlock, uint256 logIndex) private {
        IReactive.LogRecord memory log_;
        log_.chainId = BASE;
        log_.contractAddress = vault;
        log_.topic0 = topic;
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
