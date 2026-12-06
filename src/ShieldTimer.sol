// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {IPayer} from "@reactive/src/interfaces/IPayer.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";

interface IReactiveBridge {
    function bridge(uint256 uniqueish, address recipient) external payable;
}

contract ShieldTimer is AbstractReactive {
    address public constant CRON = 0x0000000000000000000000000000000000fffFfF;
    uint256 public constant CRON_TOPIC = 0xe20b31294d84c3661ddc8f423abb9c70310d0cf172aa2714ead78029b325e3f4;
    uint256 public constant STOPPED_TOPIC = uint256(keccak256("Stopped()"));
    uint256 public constant ACTIVATED_TOPIC =
        uint256(keccak256("Activated((uint64,uint64,uint32,uint16,uint128,uint128),uint256)"));
    uint256 public constant RETIRED_TOPIC = uint256(keccak256("Retired()"));
    uint64 public constant CHECK_GAS = 4_000_000;
    uint256 public constant POKE_GAS = 400_000;
    uint256 public constant LAST_BILL = 0.1 ether;
    uint256 private constant RETURN_GAS = 200_000;

    uint8 private constant STOPPED_SUB = 1;
    uint8 private constant ACTIVATED_SUB = 2;
    uint8 private constant RETIRED_SUB = 4;
    uint8 private constant CRON_SUB = 8;
    uint8 private constant LIFECYCLE_SUBS = STOPPED_SUB | ACTIVATED_SUB | RETIRED_SUB;

    uint256 public immutable originChainId;
    address public immutable hub;
    uint256 public immutable regFee;
    uint256 public immutable minStart;
    IReactiveBridge public immutable bridge;

    address public vault;
    address public borrower;
    uint8 public state;
    bool public feePaid;
    uint8 public subscriptions;
    uint64 public lastCheck;
    uint256 public lastBaseBlock;
    uint256 public lastBaseLogIndex;
    uint256 public sent;
    bool private returningFunds;

    event Started();
    event CheckRequested(uint64 time);
    event Retired();
    event Returned(uint256 amount);

    error NotHub();
    error NotSelf();
    error NotBorrower();
    error NotRetired();
    error AlreadyInitialized();

    constructor(uint256 originChainId_, uint256 regFee_, uint256 minStart_, IReactiveBridge bridge_) {
        originChainId = originChainId_;
        hub = msg.sender;
        regFee = regFee_;
        minStart = minStart_;
        bridge = bridge_;
        // Lock the implementation.
        vault = address(this);
        state = 2;
    }

    function initialize(address vault_, address borrower_, uint8 state_, uint256 baseBlock, uint256 baseLogIndex)
        external
    {
        if (msg.sender != hub) revert NotHub();
        if (vault != address(0)) revert AlreadyInitialized();
        vault = vault_;
        borrower = borrower_;
        lastBaseBlock = baseBlock;
        lastBaseLogIndex = baseLogIndex;
        _setState(state_);
        _tryMaintainAndReturn(0);
    }

    function reconcile(uint8 state_, uint256 baseBlock, uint256 baseLogIndex) external {
        if (msg.sender != hub) revert NotHub();
        _apply(state_, baseBlock, baseLogIndex);
        _tryMaintainAndReturn(0);
    }

    function running() public view returns (bool) {
        return state == 1 && (subscriptions & CRON_SUB) != 0;
    }

    receive() external payable override(AbstractPayer, IPayer) {
        if (borrower == address(0) || returningFunds) return;
        uint256 gasNeeded = POKE_GAS + 20_000;
        if (state == 2) gasNeeded += RETURN_GAS;
        if (gasleft() > gasNeeded) _tryMaintainAndReturn(0);
    }

    /// @notice Settles debt, repairs subscriptions and sweeps retired timers.
    function poke() external {
        if (borrower == address(0) || returningFunds) return;
        _maintain();
        _returnFunds(0);
    }

    function returnFunds(uint256 keep) external {
        if (msg.sender != address(this)) revert NotSelf();
        _returnFunds(keep);
    }

    /// @notice Escape hatch for the borrower (the same address on Reactive): once the vault retired, takes the
    ///         REACT here straight to `to` on Reactive, after this timer's debt. Works even if an unsubscribe keeps
    ///         failing or the bridge refuses (paused, below its minimum), so the REACT never waits on either.
    function borrowerWithdraw(address payable to) external {
        if (msg.sender != borrower || borrower == address(0)) revert NotBorrower();
        if (state != 2) revert NotRetired();
        if (!_settleDebt()) revert NotRetired();
        if (!feePaid && address(this).balance >= regFee) {
            feePaid = true;
            if (regFee != 0) _pay(payable(hub), regFee);
        }
        uint256 amount = address(this).balance;
        if (amount != 0) _pay(to, amount);
        emit Returned(amount);
    }

    function _returnFunds(uint256 keep) internal {
        if (state != 2 || subscriptions != 0 || returningFunds) return;
        returningFunds = true;
        if (_settleDebt() && address(this).balance > keep) {
            uint256 available = address(this).balance - keep;
            // the hub paid for this clone: it gets its fee back before anything goes home (once, if there is enough)
            if (!feePaid) {
                if (available < regFee) {
                    returningFunds = false;
                    return;
                }
                feePaid = true;
                if (regFee != 0) {
                    _pay(payable(hub), regFee);
                    available -= regFee;
                }
            }
            if (available != 0) {
                uint256 sequence = sent + 1;
                try bridge.bridge{value: available}(
                    uint256(keccak256(abi.encode(address(this), sequence))), borrower
                ) {
                    sent = sequence;
                    emit Returned(available);
                } catch {}
            }
        }
        returningFunds = false;
    }

    function maintain() external {
        if (msg.sender != address(this)) revert NotSelf();
        _maintain();
    }

    function _tryMaintain() internal {
        try this.maintain{gas: POKE_GAS}() {} catch {}
    }

    function _tryMaintainAndReturn(uint256 keep) internal {
        _tryMaintain();
        if (state == 2 && subscriptions == 0) {
            try this.returnFunds{gas: RETURN_GAS}(keep) {} catch {}
        }
    }

    function _maintain() internal {
        if (state != 1) _trySubscription(CRON_SUB, false);
        if (state == 2) {
            _trySubscription(STOPPED_SUB, false);
            _trySubscription(ACTIVATED_SUB, false);
            _trySubscription(RETIRED_SUB, false);
            return;
        }

        _trySubscription(STOPPED_SUB, true);
        _trySubscription(ACTIVATED_SUB, true);
        _trySubscription(RETIRED_SUB, true);
        if (!_settleDebt() || state != 1 || running() || subscriptions != LIFECYCLE_SUBS) return;

        uint256 fee = feePaid ? 0 : regFee;
        uint256 balance = address(this).balance;
        if (balance < fee || balance - fee < minStart) return;

        if (fee != 0) _pay(payable(hub), fee);
        feePaid = true;
        _setSubscription(CRON_SUB, true);
        emit Started();
    }

    function _settleDebt() internal returns (bool) {
        uint256 debt = _SERVICE_PROVIDER.debt(address(this));
        if (debt == 0) return true;
        if (address(this).balance < debt) return false;
        _pay(payable(address(_SERVICE_PROVIDER)), debt);
        return _SERVICE_PROVIDER.debt(address(this)) == 0;
    }

    function _trySubscription(uint8 flag, bool add) internal {
        if (((subscriptions & flag) != 0) == add) return;
        try this.setSubscription{gas: 75_000}(flag, add) {} catch {}
    }

    function setSubscription(uint8 flag, bool add) external {
        if (msg.sender != address(this)) revert NotSelf();
        _setSubscription(flag, add);
    }

    function _setSubscription(uint8 flag, bool add) internal {
        uint256 chainId = originChainId;
        address emitter = vault;
        uint256 topic = STOPPED_TOPIC;
        if (flag == CRON_SUB) {
            chainId = block.chainid;
            emitter = CRON;
            topic = CRON_TOPIC;
        } else if (flag == ACTIVATED_SUB) {
            topic = ACTIVATED_TOPIC;
        } else if (flag == RETIRED_SUB) {
            topic = RETIRED_TOPIC;
        }

        if (add) {
            SYSTEM.subscribe(chainId, emitter, topic, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            subscriptions |= flag;
        } else {
            SYSTEM.unsubscribe(chainId, emitter, topic, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            subscriptions &= ~flag;
        }
    }

    function react(LogRecord calldata log_) external onlySystem {
        if (borrower == address(0)) return;
        if (log_.chainId == originChainId && log_.contractAddress == vault) {
            uint8 nextState;
            if (log_.topic0 == ACTIVATED_TOPIC) nextState = 1;
            else if (log_.topic0 == RETIRED_TOPIC) nextState = 2;
            else if (log_.topic0 != STOPPED_TOPIC) return;

            if (
                _apply(nextState, log_.blockNumber, log_.logIndex)
                    || (state == 2 && (subscriptions != 0 || address(this).balance > LAST_BILL))
            ) {
                // Leave LAST_BILL for the system's charge for this reaction; bridge the rest home.
                _tryMaintainAndReturn(LAST_BILL);
            }
            return;
        }

        if (log_.chainId != block.chainid || log_.contractAddress != CRON || log_.topic0 != CRON_TOPIC) return;
        if (running()) {
            _tick();
        } else if ((subscriptions & CRON_SUB) != 0) {
            _tryMaintainAndReturn(LAST_BILL);
        }
    }

    function _apply(uint8 nextState, uint256 baseBlock, uint256 baseLogIndex) internal returns (bool) {
        if (state == 2) return false;
        bool newer = baseBlock > lastBaseBlock || (baseBlock == lastBaseBlock && baseLogIndex > lastBaseLogIndex);
        // A later Stopped can follow Retired on Base. Retirement still wins.
        if (!newer && nextState != 2) return false;
        if (newer) {
            lastBaseBlock = baseBlock;
            lastBaseLogIndex = baseLogIndex;
        }
        _setState(nextState);
        return true;
    }

    function _setState(uint8 nextState) internal {
        state = nextState;
        if (nextState == 2) emit Retired();
    }

    function _tick() internal {
        uint64 now_ = uint64(block.timestamp);
        uint64 previous = lastCheck;
        uint256 interval = inWeekendWindow(now_) || inWeekendWindow(previous) ? 10 minutes : 1 hours;
        if (previous != 0 && uint256(now_) < uint256(previous) + interval) return;

        try SYSTEM.requestCallbackV_1_0{gas: POKE_GAS}(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: originChainId,
                recipient: vault,
                gasLimit: CHECK_GAS,
                payload: abi.encodeWithSignature("protectByReactive(address)", address(0))
            })
        ) {
            lastCheck = now_;
            emit CheckRequested(now_);
        } catch {}
    }

    function inWeekendWindow(uint256 ts) public pure returns (bool) {
        uint256 day = (ts / 1 days + 4) % 7;
        uint256 sec = ts % 1 days;
        if (day == 6 || day == 0) return true;
        if (day == 5) return sec >= 20 hours;
        if (day == 1) return sec < 1 hours + 30 minutes;
        return false;
    }
}
