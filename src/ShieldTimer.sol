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
    uint256 public constant WITHDRAWER_TOPIC = uint256(keccak256("WithdrawerSet(address)"));
    uint64 public constant CHECK_GAS = 4_000_000;
    uint256 public constant POKE_GAS = 400_000;
    uint256 public constant LAST_BILL = 0.1 ether;
    uint256 public constant RETURN_GAS = 400_000;
    uint256 private constant SUB_GAS = 100_000;
    /// @dev Gas kept for the caller to finish after each bounded external step.
    uint256 private constant FINISH_GAS = 30_000;
    /// @dev Cron ticks a retired timer may spend retrying a refused or underfunded return home.
    uint8 public constant MAX_RETRIES = 12;

    uint8 private constant STOPPED_SUB = 1;
    uint8 private constant ACTIVATED_SUB = 2;
    uint8 private constant RETIRED_SUB = 4;
    uint8 private constant CRON_SUB = 8;
    uint8 private constant WITHDRAWER_SUB = 16;
    uint8 private constant LIFECYCLE_SUBS = STOPPED_SUB | ACTIVATED_SUB | RETIRED_SUB | WITHDRAWER_SUB;

    uint256 public immutable originChainId;
    address public immutable hub;
    uint256 public immutable regFee;
    uint256 public immutable minStart;
    IReactiveBridge public immutable bridge;

    address public vault;
    address public borrower;
    address public withdrawer;
    uint8 public state;
    uint256 public feePaidAmount;
    uint8 public subscriptions;
    uint64 public lastCheck;
    uint256 public lastBaseBlock;
    uint256 public lastBaseLogIndex;
    uint256 public lastWithdrawerBlock;
    uint256 public lastWithdrawerLogIndex;
    uint256 public sent;
    bool private returningFunds;
    uint8 public retries;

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

    function feePaid() public view returns (bool) {
        return feePaidAmount >= regFee;
    }

    function initialize(
        address vault_,
        address borrower_,
        uint8 state_,
        address withdrawer_,
        uint256 baseBlock,
        uint256 baseLogIndex
    ) external {
        if (msg.sender != hub) revert NotHub();
        if (vault != address(0)) revert AlreadyInitialized();
        vault = vault_;
        borrower = borrower_;
        withdrawer = withdrawer_;
        lastBaseBlock = baseBlock;
        lastBaseLogIndex = baseLogIndex;
        lastWithdrawerBlock = baseBlock;
        lastWithdrawerLogIndex = baseLogIndex;
        _setState(state_);
        if (state_ == 2) _retireStep(0);
        else _tryMaintain();
    }

    function reconcile(uint8 state_, address withdrawer_, uint256 baseBlock, uint256 baseLogIndex) external {
        if (msg.sender != hub) revert NotHub();
        _applyWithdrawer(withdrawer_, baseBlock, baseLogIndex);
        _applyState(state_, baseBlock, baseLogIndex);
        if (state == 2) _retireStep(0);
        else _tryMaintain();
    }

    function running() public view returns (bool) {
        return state == 1 && (subscriptions & CRON_SUB) != 0;
    }

    receive() external payable override(AbstractPayer, IPayer) {
        if (borrower == address(0) || returningFunds) return;
        if (gasleft() > POKE_GAS + 20_000) {
            try this.poke{gas: POKE_GAS}() {} catch {}
        }
    }

    /// @notice Settles debt, repairs subscriptions and sweeps retired timers.
    function poke() external {
        if (borrower == address(0) || returningFunds) return;
        if (state == 2) {
            _returnFunds(0);
            _cleanup(0);
        } else {
            _maintain();
        }
    }

    function returnFunds(uint256 keep) external {
        if (msg.sender != address(this)) revert NotSelf();
        _returnFunds(keep);
    }

    /// @notice Escape hatch for the borrower (or a Base-designated `withdrawer` EOA, e.g. for smart wallets):
    ///         once retired, takes the REACT here straight to `to` on Reactive under the same debt & regFee rule.
    function borrowerWithdraw(address payable to) external {
        if (
            borrower == address(0) || to == address(0)
                || (msg.sender != borrower && msg.sender != withdrawer)
        ) revert NotBorrower();
        if (state != 2) revert NotRetired();
        if (!_settleDebt()) revert NotRetired();
        uint256 available = _payFeeFrom(address(this).balance);
        if (available != 0) _pay(to, available);
        _cleanup(0);
        emit Returned(available);
    }

    function _canReturn(uint256 keep) internal view returns (bool) {
        if (state != 2 || returningFunds) return false;
        uint256 bal = address(this).balance;
        uint256 debt = _SERVICE_PROVIDER.debt(address(this));
        if (debt != 0) return bal >= debt;
        return bal > keep;
    }

    /// @dev Unified regFee waterfall across start, auto-return, poke and emergency withdraw:
    ///      settles system debt first, keeps `keep`, pays any unpaid portion of `regFee` from `available`,
    ///      and returns the remainder left for the borrower.
    function _payFeeFrom(uint256 available) internal returns (uint256) {
        uint256 due = regFee > feePaidAmount ? regFee - feePaidAmount : 0;
        if (due != 0 && available != 0) {
            uint256 feePay = available < due ? available : due;
            feePaidAmount += feePay;
            available -= feePay;
            _pay(payable(hub), feePay);
        }
        return available;
    }

    function _returnFunds(uint256 keep) internal {
        if (state != 2 || returningFunds) return;
        returningFunds = true;
        if (_settleDebt() && address(this).balance > keep) {
            uint256 available = _payFeeFrom(address(this).balance - keep);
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

    function _retireStep(uint256 keep) internal {
        // Send REACT home first (with its own gas) before unsubscribing, matching GuardTimer Codex r6.
        if (_canReturn(keep) && gasleft() > RETURN_GAS + FINISH_GAS) {
            try this.returnFunds{gas: RETURN_GAS}(keep) {} catch {}
        }
        _cleanup(keep);
    }

    function _cleanup(uint256 keep) internal {
        // While REACT above `keep` is still here, Cron keeps retrying the return (at most MAX_RETRIES ticks).
        _trySubscription(CRON_SUB, address(this).balance > keep && retries < MAX_RETRIES);
        _trySubscription(STOPPED_SUB, false);
        _trySubscription(ACTIVATED_SUB, false);
        // Keep Retired & WithdrawerSet subscribed while recoverable funds (> keep) remain here,
        // so late callbacks or Base-side withdrawer updates can still trigger/authorize recovery.
        if (address(this).balance <= keep) {
            _trySubscription(RETIRED_SUB, false);
            _trySubscription(WITHDRAWER_SUB, false);
        }
    }

    function maintain() external {
        if (msg.sender != address(this)) revert NotSelf();
        _maintain();
    }

    function _tryMaintain() internal {
        try this.maintain{gas: POKE_GAS}() {} catch {}
    }

    function _maintain() internal {
        if (state != 1) _trySubscription(CRON_SUB, false);
        if (state == 2) {
            _cleanup(0);
            return;
        }

        // Retired first: an exit must never be missed because the gas ran out on a later subscription.
        _trySubscription(RETIRED_SUB, true);
        _trySubscription(STOPPED_SUB, true);
        _trySubscription(ACTIVATED_SUB, true);
        _trySubscription(WITHDRAWER_SUB, true);
        if (!_settleDebt()) return;
        // The hub paid for this clone: it is repaid as soon as REACT is here, paused or not,
        // always leaving LAST_BILL so the bill for this reaction never puts the timer in debt.
        uint256 bal = address(this).balance;
        _payFeeFrom(bal > LAST_BILL ? bal - LAST_BILL : 0);
        if (state != 1 || running() || subscriptions != LIFECYCLE_SUBS || !feePaid()) return;
        if (address(this).balance < minStart) return;

        _trySubscription(CRON_SUB, true);
        if (running()) emit Started();
    }

    function _settleDebt() internal returns (bool) {
        uint256 debt = _SERVICE_PROVIDER.debt(address(this));
        if (debt == 0) return true;
        if (address(this).balance < debt) return false;
        _pay(payable(address(_SERVICE_PROVIDER)), debt);
        return _SERVICE_PROVIDER.debt(address(this)) == 0;
    }

    function _trySubscription(uint8 flag, bool add) internal {
        if (((subscriptions & flag) != 0) == add || gasleft() < SUB_GAS + FINISH_GAS) return;
        try this.setSubscription{gas: SUB_GAS}(flag, add) {} catch {}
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
        } else if (flag == WITHDRAWER_SUB) {
            topic = WITHDRAWER_TOPIC;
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
            if (log_.topic0 == WITHDRAWER_TOPIC) {
                _applyWithdrawer(address(uint160(log_.topic1)), log_.blockNumber, log_.logIndex);
                if (state == 2 && (_canReturn(LAST_BILL) || subscriptions != 0)) _retireStep(LAST_BILL);
                return;
            }
            uint8 nextState;
            if (log_.topic0 == ACTIVATED_TOPIC) nextState = 1;
            else if (log_.topic0 == RETIRED_TOPIC) nextState = 2;
            else if (log_.topic0 != STOPPED_TOPIC) return;

            bool changed = _applyState(nextState, log_.blockNumber, log_.logIndex);
            if (state == 2) {
                if (_canReturn(LAST_BILL) || subscriptions != 0) _retireStep(LAST_BILL);
            } else if (changed) {
                _tryMaintain();
            }
            return;
        }

        if (log_.chainId != block.chainid || log_.contractAddress != CRON || log_.topic0 != CRON_TOPIC) return;
        if (state == 2) {
            if (retries >= MAX_RETRIES) {
                // retries used up: only drop subscriptions, no more bridge attempts paid by Cron ticks
                _cleanup(LAST_BILL);
                return;
            }
            ++retries;
            if (_canReturn(LAST_BILL) || subscriptions != 0) _retireStep(LAST_BILL);
            return;
        }
        if (running()) {
            _tick();
        } else if ((subscriptions & CRON_SUB) != 0) {
            _tryMaintain();
        }
    }

    function _applyWithdrawer(address nextWithdrawer, uint256 baseBlock, uint256 baseLogIndex) internal {
        if (nextWithdrawer == address(0)) return;
        if (baseBlock > lastWithdrawerBlock || (baseBlock == lastWithdrawerBlock && baseLogIndex > lastWithdrawerLogIndex))
        {
            withdrawer = nextWithdrawer;
            lastWithdrawerBlock = baseBlock;
            lastWithdrawerLogIndex = baseLogIndex;
        }
    }

    function _applyState(uint8 nextState, uint256 baseBlock, uint256 baseLogIndex) internal returns (bool) {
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
