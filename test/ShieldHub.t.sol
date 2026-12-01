// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {ShieldHub} from "../src/ShieldHub.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";

/// Stands in for Reactive's system contract at 0x8888…: records subscriptions, callback requests and deposits.
contract MockSystemHub {
    uint256 public subs;
    uint256 public deposited;
    bool public refuseDeposits;
    ISystemContract.CallbackConfiguration_V_1_0[] internal reqs;

    function subscribe(uint256, address, uint256, uint256, uint256, uint256) external {
        subs++;
    }

    address public refuseFor;

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory cfg) external {
        require(cfg.recipient != refuseFor, "refused");
        reqs.push(cfg);
    }

    function setRefuseFor(address a) external {
        refuseFor = a;
    }

    function reqCount() external view returns (uint256) {
        return reqs.length;
    }

    function req(uint256 i) external view returns (ISystemContract.CallbackConfiguration_V_1_0 memory) {
        return reqs[i];
    }

    function depositTo(address) external payable {
        require(!refuseDeposits, "refused");
        deposited += msg.value;
    }

    function setRefuse(bool r) external {
        refuseDeposits = r;
    }

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    receive() external payable {}
}

contract ShieldHubTest is Test {
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;
    address constant CRON = 0x0000000000000000000000000000000000fffFfF;
    uint256 constant BASE = 8453;
    uint256 constant TICK = 0xe20b31294d84c3661ddc8f423abb9c70310d0cf172aa2714ead78029b325e3f4; // Cron1000
    uint256 constant PER_CHECK = 0.5 ether; // REACT per check
    address factory = makeAddr("factory");
    ShieldHub hub;
    MockSystemHub sys;
    uint256 clock = 1795132800; // Fri 20 Nov 2026 00:00 UTC (a weekday hour)

    function setUp() public {
        vm.etch(SYSTEM, address(new MockSystemHub()).code);
        sys = MockSystemHub(payable(SYSTEM));
        hub = new ShieldHub{value: 10 ether}(BASE, factory, TICK, 15 minutes, 1 hours, PER_CHECK, 3, 10);
        vm.warp(clock);
    }

    function _skip(uint256 dt) internal {
        clock += dt;
        vm.warp(clock);
    }

    function _tick() internal {
        IReactive.LogRecord memory l;
        l.chainId = block.chainid;
        l.contractAddress = CRON;
        l.topic0 = TICK;
        vm.prank(SYSTEM);
        hub.react(l);
    }

    function _created(address user, address vault, uint256 react) internal {
        _factoryLog(hub.VAULT_CREATED(), uint160(user), uint160(vault), react);
    }

    function _funded(address vault, uint256 react) internal {
        _factoryLog(hub.CHECKS_FUNDED(), uint160(vault), uint160(makeAddr("payer")), react);
    }

    function _factoryLog(uint256 topic0, uint256 t1, uint256 t2, uint256 react) internal {
        IReactive.LogRecord memory l;
        l.chainId = BASE;
        l.contractAddress = factory;
        l.topic0 = topic0;
        l.topic1 = t1;
        l.topic2 = t2;
        l.data = abi.encode(react);
        vm.prank(SYSTEM);
        hub.react(l);
    }

    function test_subscribesToClockAndFactoryInConstructor() public view {
        assertEq(sys.subs(), 3);
        assertEq(hub.VAULT_CREATED(), uint256(keccak256("VaultCreated(address,address,uint256)")));
        assertEq(hub.CHECKS_FUNDED(), uint256(keccak256("ChecksFunded(address,address,uint256)")));
    }

    function test_registersOnlyFromItsFactoryOnBase() public {
        address v = makeAddr("v");
        // same event from another contract or another chain is ignored
        IReactive.LogRecord memory l;
        l.chainId = BASE;
        l.contractAddress = makeAddr("fake factory");
        l.topic0 = hub.VAULT_CREATED();
        l.topic2 = uint160(v);
        l.data = abi.encode(100 ether);
        vm.prank(SYSTEM);
        hub.react(l);
        l.chainId = 1;
        l.contractAddress = factory;
        vm.prank(SYSTEM);
        hub.react(l);
        assertEq(hub.vaultCount(), 0);
        _created(makeAddr("u"), v, 2 ether);
        assertEq(hub.vaultCount(), 1);
        assertEq(hub.checksLeft(v), 4);
        // a repeated event does not add the vault twice or reset its checks
        _created(makeAddr("u"), v, 100 ether);
        assertEq(hub.vaultCount(), 1);
        assertEq(hub.checksLeft(v), 4);
    }

    function test_paidChecksOnly_thenStops_thenFundedAgain() public {
        address v = makeAddr("v");
        _created(makeAddr("u"), v, 1 ether); // 2 checks
        _tick();
        _skip(1 hours);
        _tick();
        _skip(1 hours);
        _tick();
        assertEq(sys.reqCount(), 2, "only two paid checks");
        assertEq(hub.checksLeft(v), 0);
        _funded(v, 0.5 ether);
        _skip(1 hours);
        _tick();
        assertEq(sys.reqCount(), 3);
        assertEq(sys.req(2).recipient, v);
        assertEq(sys.req(2).payload, abi.encodeWithSignature("protectByReactive(address)", address(0)));
        assertEq(sys.req(2).chainId, BASE);
    }

    function test_vaultWithNoChecksCostsNothing() public {
        _created(makeAddr("u"), makeAddr("v"), 0.4 ether); // below one check
        _tick();
        assertEq(sys.reqCount(), 0);
    }

    function test_fundingUnknownVaultIgnored() public {
        address v = makeAddr("v");
        _funded(v, 10 ether);
        assertEq(hub.checksLeft(v), 0);
        assertEq(hub.vaultCount(), 0);
    }

    function test_pacePerVault_hourlyWeekdays_everyTickWeekend() public {
        address v = makeAddr("v");
        _created(makeAddr("u"), v, 50 ether);
        _tick();
        _skip(17 minutes);
        _tick();
        assertEq(sys.reqCount(), 1, "weekday: not within the hour");
        _skip(43 minutes);
        _tick();
        assertEq(sys.reqCount(), 2);
        clock = 1795262400; // Saturday 21 Nov 12:00 UTC
        vm.warp(clock);
        _tick();
        _skip(17 minutes);
        _tick();
        _skip(17 minutes);
        _tick();
        assertEq(sys.reqCount(), 5, "weekend: every Cron1000 tick");
    }

    function test_boundedPerTick_roundRobinReachesEveryone() public {
        address[] memory vs = new address[](7);
        for (uint256 i; i < 7; ++i) {
            vs[i] = address(uint160(0x1000 + i));
            _created(makeAddr("u"), vs[i], 50 ether);
        }
        clock = 1795262400; // Saturday: every tick is due
        vm.warp(clock);
        _tick();
        assertEq(sys.reqCount(), 3, "maxPerTick");
        _skip(17 minutes);
        _tick();
        _skip(17 minutes);
        _tick();
        assertEq(sys.reqCount(), 9);
        bool[] memory seen = new bool[](7);
        for (uint256 i; i < 9; ++i) {
            seen[uint160(sys.req(i).recipient) - 0x1000] = true;
        }
        for (uint256 i; i < 7; ++i) {
            assertTrue(seen[i], "every vault checked within three ticks");
        }
    }

    function test_unpaidVaultsDoNotBlockPaidOnes() public {
        // 20 empty vaults (spam) made before one paid vault: they are never queued, so it is checked on the first tick
        for (uint256 i; i < 20; ++i) {
            _created(makeAddr("spam"), address(uint160(0x2000 + i)), 0);
        }
        address v = makeAddr("v");
        _created(makeAddr("u"), v, 50 ether);
        clock = 1795262400;
        vm.warp(clock);
        _tick();
        assertEq(sys.reqCount(), 1);
        assertEq(sys.req(0).recipient, v);
    }

    function test_receiveAcceptsAndDeposits_evenWhenDepositFails() public {
        (bool ok,) = address(hub).call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(sys.deposited(), 1 ether);
        sys.setRefuse(true);
        uint256 before = address(hub).balance;
        (ok,) = address(hub).call{value: 2 ether}("");
        assertTrue(ok, "a gift is never refused");
        assertEq(address(hub).balance, before + 2 ether);
    }

    function test_paymentsAreSummed_notRoundedEach() public {
        address v = makeAddr("v");
        _created(makeAddr("u"), v, 0.3 ether); // 0.3 REACT: no check yet
        assertEq(hub.checksLeft(v), 0);
        assertEq(hub.queueLength(), 0);
        _funded(v, 0.3 ether); // 0.6 REACT in total: one check
        assertEq(hub.checksLeft(v), 1);
        assertEq(hub.queueLength(), 1);
        _tick();
        assertEq(sys.reqCount(), 1);
        _funded(v, 0.4 ether); // 1.0 REACT in total: two bought, one used
        assertEq(hub.checksLeft(v), 1);
    }

    function test_emptyVaultsNeverQueued_exhaustedLeaveAndReturnOnFunding() public {
        for (uint256 i; i < 50; ++i) {
            _created(makeAddr("spam"), address(uint160(0x3000 + i)), 0);
        }
        assertEq(hub.vaultCount(), 50);
        assertEq(hub.queueLength(), 0, "spam costs the hub nothing per tick");
        address v = makeAddr("v");
        _created(makeAddr("u"), v, 0.5 ether); // one check
        _tick();
        assertEq(sys.reqCount(), 1, "the paid vault is reached on the first tick");
        assertEq(hub.queueLength(), 0, "exhausted vault left the queue");
        _funded(v, 1 ether);
        assertEq(hub.queueLength(), 1, "funding puts it back");
        _skip(1 hours);
        _tick();
        assertEq(sys.reqCount(), 2);
    }

    function test_refusedRequestDoesNotStallOthersOrUseACheck() public {
        address a = address(0x4001);
        address b = address(0x4002);
        _created(makeAddr("u"), a, 5 ether);
        _created(makeAddr("u"), b, 5 ether);
        sys.setRefuse(false);
        sys.setRefuseFor(a);
        _tick();
        assertEq(sys.reqCount(), 1);
        assertEq(sys.req(0).recipient, b);
        assertEq(hub.checksLeft(a), 10, "no check used for a refused request");
        sys.setRefuseFor(address(0));
        _tick();
        assertEq(sys.reqCount(), 2);
        assertEq(sys.req(1).recipient, a, "retried on the next tick");
    }

    function test_onlyTheSystemCanReact() public {
        IReactive.LogRecord memory l;
        l.chainId = BASE;
        l.contractAddress = factory;
        l.topic0 = hub.VAULT_CREATED();
        l.topic2 = uint160(makeAddr("v"));
        l.data = abi.encode(50 ether);
        vm.expectRevert();
        hub.react(l);
    }

    function test_badConfigRejected() public {
        vm.expectRevert(ShieldHub.BadConfig.selector);
        new ShieldHub(BASE, address(0), TICK, 15 minutes, 1 hours, PER_CHECK, 3, 10);
        vm.expectRevert(ShieldHub.BadConfig.selector);
        new ShieldHub(BASE, factory, TICK, 15 minutes, 1 hours, PER_CHECK, 11, 10);
    }
}
