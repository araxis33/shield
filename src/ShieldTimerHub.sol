// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {IPayer} from "@reactive/src/interfaces/IPayer.sol";
import {ShieldTimer, IReactiveBridge} from "./ShieldTimer.sol";

contract ShieldTimerHub is AbstractReactive {
    uint256 public constant VAULT_CREATED = uint256(keccak256("VaultCreated(address,address,address,uint8,address)"));

    uint256 public immutable originChainId;
    address public immutable factory;
    address public immutable implementation;
    bytes32 public immutable TIMER_CODEHASH;

    mapping(address vault => address timer) public timerOf;
    uint256 public timerCount;

    event TimerDeployed(address indexed vault, address indexed timer, address indexed borrower);
    event TimerMismatch(address indexed vault, address expected, address predicted);

    error BadConfig();

    constructor(uint256 originChainId_, address factory_, uint256 regFee_, uint256 minStart_, IReactiveBridge bridge_)
        payable
    {
        if (originChainId_ == 0 || factory_ == address(0) || address(bridge_) == address(0)) revert BadConfig();
        originChainId = originChainId_;
        factory = factory_;
        address impl = address(new ShieldTimer(originChainId_, regFee_, minStart_, bridge_));
        implementation = impl;
        TIMER_CODEHASH = keccak256(_cloneCode(impl));
        SYSTEM.subscribe(originChainId_, factory_, VAULT_CREATED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    receive() external payable override(AbstractPayer, IPayer) {
        if (gasleft() > 60_000) {
            try this.coverDebt{gas: 50_000}() {} catch {}
        }
    }

    function coverDebt() external {
        uint256 debt = _SERVICE_PROVIDER.debt(address(this));
        if (debt != 0 && address(this).balance >= debt) _pay(payable(address(_SERVICE_PROVIDER)), debt);
    }

    function timerCodeHash() external view returns (bytes32) {
        return TIMER_CODEHASH;
    }

    function timerAddress(address vault) public view returns (address) {
        bytes32 salt = bytes32(uint256(uint160(vault)));
        return address(uint160(uint256(keccak256(abi.encodePacked(hex"ff", address(this), salt, TIMER_CODEHASH)))));
    }

    function react(LogRecord calldata log_) external onlySystem {
        if (
            log_.chainId != originChainId || log_.contractAddress != factory || log_.topic0 != VAULT_CREATED
                || log_.data.length != 64
        ) return;

        (uint256 state, address withdrawer) = abi.decode(log_.data, (uint256, address));
        address borrower = address(uint160(log_.topic1));
        address vault = address(uint160(log_.topic2));
        address expected = address(uint160(log_.topic3));
        if (state > 2 || borrower == address(0) || vault == address(0) || withdrawer == address(0)) return;

        address predicted = timerAddress(vault);
        if (predicted != expected) {
            emit TimerMismatch(vault, expected, predicted);
            return;
        }

        address timer = timerOf[vault];
        if (timer != address(0)) {
            try ShieldTimer(payable(timer)).reconcile(uint8(state), withdrawer, log_.blockNumber, log_.logIndex) {}
                catch {}
            return;
        }

        bytes32 salt = bytes32(uint256(uint160(vault)));
        bytes memory code = _cloneCode(implementation);
        assembly ("memory-safe") {
            timer := create2(0, add(code, 0x20), mload(code), salt)
        }
        if (timer == address(0)) return;

        timerOf[vault] = timer;
        ++timerCount;
        ShieldTimer(payable(timer)).initialize(vault, borrower, uint8(state), withdrawer, log_.blockNumber, log_.logIndex);
        emit TimerDeployed(vault, timer, borrower);
    }

    function _cloneCode(address impl) private pure returns (bytes memory) {
        return abi.encodePacked(
            hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", impl, hex"5af43d82803e903d91602b57fd5bf3"
        );
    }
}
