// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {IPayer} from "@reactive/src/interfaces/IPayer.sol";

/// @dev Reactive system contract: credits a reactive contract's reserves (clears its debt first).
interface IReserveDeposit {
    function depositTo(address reactiveContract) external payable;
}

/// @title ShieldHub
/// @notice One shared clock on Reactive Network for every ShieldVault made by one ShieldFactory on Base.
///         It learns about vaults only from that factory's events, and checks a vault only while the vault
///         has paid checks left: every check is bought with REACT the borrower sent through the factory.
///         On a Cron tick it wakes due vaults (`protectByReactive`), at most MAX_PER_TICK per tick, round robin.
///
///         It has no owner: nobody, including its deployer, can stop it, change it or take its REACT.
///         Anyone can keep it alive by sending REACT (receive) or calling coverDebt().
contract ShieldHub is AbstractReactive {
    address public constant CRON = 0x0000000000000000000000000000000000fffFfF;
    /// @notice Gas for one check on Base: v1 measured 0.34M (nothing to do) to 0.49M (repay through Giver); 4x headroom.
    uint64 public constant CHECK_GAS = 4_000_000; // 8-stock weekend repay 1.73M measured 01.12, worst case (8 pool stipends) ~3.3M; proxy keeps 130k; billed on gas used
    /// @dev Factory: VaultCreated(user indexed, vault indexed, reactBridged, active)
    uint256 public constant VAULT_CREATED = uint256(keccak256("VaultCreated(address,address,uint256,bool)"));
    /// @dev keccak256("ChecksFunded(address,address,uint256)")
    uint256 public constant CHECKS_FUNDED = uint256(keccak256("ChecksFunded(address,address,uint256)"));
    /// @dev Vault: switched off / on by its borrower. Stopped vaults are not checked and keep their paid checks.
    uint256 public constant VAULT_STOPPED = uint256(keccak256("Stopped()"));
    uint256 public constant VAULT_ACTIVATED =
        uint256(keccak256("Activated((uint64,uint64,uint32,uint16,uint128,uint128),uint256)"));

    uint256 public immutable originChainId; // Base
    address public immutable factory; // ShieldFactory on Base
    uint256 public immutable cronTopic;
    uint32 public immutable weekendEvery; // seconds between checks of one vault, Fri 20:00 - Mon 01:30 UTC
    uint32 public immutable weekdayEvery; // seconds between checks of one vault otherwise
    uint256 public immutable reactPerCheck; // REACT (wei) bought one check
    uint256 public immutable maxPerTick; // callbacks per Cron tick (reactive tx gas cap 900k)
    uint256 public immutable scanPerTick; // vaults looked at per tick

    mapping(address vault => bool) public known;
    uint256 public vaultCount; // vaults the factory ever made
    mapping(address vault => uint256) public paid; // REACT (wei) bridged for this vault, all payments summed
    mapping(address vault => uint256) public used; // checks requested so far
    mapping(address vault => uint64) public lastCheckOf;
    address[] public queue; // only vaults with paid checks left
    mapping(address vault => uint256) internal slot; // index in queue + 1; 0 = not queued
    mapping(address vault => bool) public stopped;
    mapping(bytes32 logId => bool) internal seen; // factory payments are counted once even if a log is delivered twice
    uint256 public cursor;

    event VaultRegistered(address indexed vault, address indexed user, uint256 checks);
    event ChecksAdded(address indexed vault, uint256 checks);
    event CheckRequested(address indexed vault, uint64 time, uint256 checksLeft);

    error BadConfig();

    constructor(
        uint256 originChainId_,
        address factory_,
        uint256 cronTopic_,
        uint32 weekendEvery_,
        uint32 weekdayEvery_,
        uint256 reactPerCheck_,
        uint256 maxPerTick_,
        uint256 scanPerTick_
    ) payable {
        if (
            factory_ == address(0) || cronTopic_ == 0 || weekendEvery_ == 0 || weekdayEvery_ < weekendEvery_
                || reactPerCheck_ == 0 || maxPerTick_ == 0 || scanPerTick_ < maxPerTick_
        ) revert BadConfig();
        originChainId = originChainId_;
        factory = factory_;
        cronTopic = cronTopic_;
        weekendEvery = weekendEvery_;
        weekdayEvery = weekdayEvery_;
        reactPerCheck = reactPerCheck_;
        maxPerTick = maxPerTick_;
        scanPerTick = scanPerTick_;
        SYSTEM.subscribe(block.chainid, CRON, cronTopic_, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(originChainId_, factory_, VAULT_CREATED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(originChainId_, factory_, CHECKS_FUNDED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    /// @notice Accepts REACT from anyone (the bridge delivers here) and tries to settle debt with it.
    ///         Never reverts on that attempt, so a small gift is never refused.
    receive() external payable override(AbstractPayer, IPayer) {
        if (msg.value != 0) {
            try IReserveDeposit(address(SYSTEM)).depositTo{value: msg.value}(address(this)) {} catch {}
        }
    }

    /// @notice Anyone may settle this contract's debt from its own balance.
    function coverDebt() external {
        _coverDebt();
    }

    function checksLeft(address vault) public view returns (uint256) {
        uint256 bought = paid[vault] / reactPerCheck;
        uint256 u = used[vault];
        return bought > u ? bought - u : 0;
    }

    function queueLength() external view returns (uint256) {
        return queue.length;
    }

    function _credit(address vault, uint256 amount) internal {
        paid[vault] += amount;
        _enqueue(vault);
    }

    function _enqueue(address vault) internal {
        if (slot[vault] == 0 && !stopped[vault] && checksLeft(vault) != 0) {
            queue.push(vault);
            slot[vault] = queue.length;
        }
    }

    function _dequeue(uint256 i) internal {
        address v = queue[i];
        address last = queue[queue.length - 1];
        queue[i] = last;
        slot[last] = i + 1;
        queue.pop();
        slot[v] = 0;
    }

    /// @notice Same window as ShieldVault.inWeekendWindow.
    function inWeekendWindow(uint256 ts) public pure returns (bool) {
        uint256 day = (ts / 1 days + 4) % 7;
        uint256 sec = ts % 1 days;
        if (day == 6 || day == 0) return true;
        if (day == 5) return sec >= 20 hours;
        if (day == 1) return sec < 1 hours + 30 minutes;
        return false;
    }

    function react(LogRecord calldata log_) external onlySystem {
        if (log_.chainId == originChainId && log_.contractAddress == factory) {
            bytes32 id = keccak256(abi.encode(log_.txHash, log_.logIndex));
            if (seen[id]) return;
            seen[id] = true;
            if (log_.topic0 == VAULT_CREATED) {
                address vault = address(uint160(log_.topic2));
                if (vault == address(0) || known[vault]) return;
                (uint256 react_, bool active) = abi.decode(log_.data, (uint256, bool));
                known[vault] = true;
                ++vaultCount;
                stopped[vault] = !active;
                SYSTEM.subscribe(originChainId, vault, VAULT_STOPPED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
                SYSTEM.subscribe(originChainId, vault, VAULT_ACTIVATED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
                _credit(vault, react_);
                emit VaultRegistered(vault, address(uint160(log_.topic1)), checksLeft(vault));
            } else if (log_.topic0 == CHECKS_FUNDED) {
                address vault = address(uint160(log_.topic1));
                if (!known[vault]) return;
                _credit(vault, abi.decode(log_.data, (uint256)));
                emit ChecksAdded(vault, checksLeft(vault));
            }
            return;
        }
        if (log_.chainId == originChainId && known[log_.contractAddress]) {
            address vault = log_.contractAddress;
            if (log_.topic0 == VAULT_STOPPED) {
                stopped[vault] = true;
                uint256 s = slot[vault];
                if (s != 0) _dequeue(s - 1);
            } else if (log_.topic0 == VAULT_ACTIVATED) {
                stopped[vault] = false;
                _enqueue(vault);
            }
            return;
        }
        if (log_.chainId != block.chainid || log_.contractAddress != CRON || log_.topic0 != cronTopic) return;
        _tick(uint64(block.timestamp));
    }

    /// @dev Round robin over vaults with paid checks; at most scanPerTick looked at and maxPerTick woken.
    ///      A request the system refuses is skipped (no check used), so one vault cannot stall the rest.
    function _tick(uint64 now_) internal {
        uint256 n = queue.length;
        if (n == 0) return;
        uint256 limit = n < scanPerTick ? n : scanPerTick;
        uint256 i = cursor < n ? cursor : 0;
        uint256 sent;
        bool weekendNow = inWeekendWindow(now_);
        for (uint256 k; k < limit && sent < maxPerTick && n != 0; ++k) {
            if (i >= n) i = 0;
            address v = queue[i];
            uint64 last = lastCheckOf[v];
            // the weekend pace also covers the first weekday tick, so the Monday reopen is not left to an hourly wait
            uint32 every = weekendNow || inWeekendWindow(last) ? weekendEvery : weekdayEvery;
            if (now_ < last + every) {
                ++i;
                continue;
            }
            try SYSTEM.requestCallbackV_1_0(
                ISystemContract.CallbackConfiguration_V_1_0({
                    chainId: originChainId,
                    recipient: v,
                    gasLimit: CHECK_GAS,
                    payload: abi.encodeWithSignature("protectByReactive(address)", address(0))
                })
            ) {} catch {
                ++i;
                continue;
            }
            lastCheckOf[v] = now_;
            ++used[v];
            ++sent;
            uint256 left = checksLeft(v);
            emit CheckRequested(v, now_, left);
            if (left == 0) {
                _dequeue(i); // the last vault moved into slot i; look at it next
                --n;
            } else {
                ++i;
            }
        }
        cursor = i < n ? i : 0;
    }
}
