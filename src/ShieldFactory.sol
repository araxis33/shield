// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {ShieldVault, IReactBridge, ISpoke, IGiver, IERC20, ISugarHelper, ICLFactory} from "./ShieldVault.sol";

contract ShieldFactory {
    ISpoke public immutable SPOKE;
    IGiver public immutable GIVER;
    IERC20 public immutable USDC;
    ISugarHelper public immutable SUGAR;
    ICLFactory public immutable CL_FACTORY;
    address public immutable CALLBACK_PROXY;
    address public immutable HUB;
    bytes32 public immutable TIMER_CODEHASH;
    uint256 public immutable FEED_RESERVE;
    uint128 public immutable MIN_POOL_LIQUIDITY;
    IERC20 public immutable REACT;
    IReactBridge public immutable BRIDGE;
    address public immutable ROUTER;
    uint256 public immutable MIN_CHECK_RESERVE;
    uint256 public immutable MIN_REACT;
    uint256 public constant ANNOUNCE_GAP = 1 hours;

    uint256[] internal reserveIds;
    address[] internal pools;

    mapping(address user => address vault) public vaultOf;
    mapping(address vault => bool) public isVault;
    mapping(address vault => uint256 time) public announcedAt;
    uint256 private vaultNonce = 1;
    uint256 private locked = 1;

    event VaultCreated(address indexed user, address indexed vault, address indexed timer, uint8 state, address withdrawer);
    event ChecksFunded(address indexed vault, address indexed payer, uint256 reactBridged);

    error HasVault();
    error NotVault();
    error NotBorrower();
    error IsRetired();
    error TooSoon();
    error Reentrancy();
    error TooLittleEth();
    error SwapFailed();
    error TooLittleReact(uint256 got);
    error TransferFailed();
    error BadConfig();

    modifier nonReentrant() {
        if (locked != 1) revert Reentrancy();
        locked = 2;
        _;
        locked = 1;
    }

    modifier refundsSurplus() {
        uint256 held = address(this).balance - msg.value;
        _;
        _refundFrom(held);
    }

    function _refundFrom(uint256 held) private {
        uint256 left = address(this).balance - held;
        if (left != 0) {
            (bool ok,) = payable(msg.sender).call{value: left}("");
            if (!ok) revert TransferFailed();
        }
    }

    struct Config {
        ISpoke spoke;
        IGiver giver;
        IERC20 usdc;
        ISugarHelper sugar;
        ICLFactory clFactory;
        address callbackProxy;
        address hub;
        bytes32 timerCodeHash;
        uint256 feedReserve;
        uint128 minPoolLiquidity;
        IERC20 react;
        IReactBridge bridge;
        address router;
        uint256 minCheckReserve;
        uint256 minReact;
    }

    constructor(Config memory c, uint256[] memory reserveIds_, address[] memory pools_) {
        if (
            reserveIds_.length != pools_.length || c.hub == address(0) || c.timerCodeHash == bytes32(0)
                || c.router == address(0) || address(c.react) == address(0) || address(c.bridge) == address(0)
                || address(c.react) == address(c.usdc) || c.minReact == 0
        ) revert BadConfig();
        SPOKE = c.spoke;
        GIVER = c.giver;
        USDC = c.usdc;
        SUGAR = c.sugar;
        CL_FACTORY = c.clFactory;
        CALLBACK_PROXY = c.callbackProxy;
        HUB = c.hub;
        TIMER_CODEHASH = c.timerCodeHash;
        FEED_RESERVE = c.feedReserve;
        MIN_POOL_LIQUIDITY = c.minPoolLiquidity;
        REACT = c.react;
        BRIDGE = c.bridge;
        ROUTER = c.router;
        MIN_CHECK_RESERVE = c.minCheckReserve;
        MIN_REACT = c.minReact;
        reserveIds = reserveIds_;
        pools = pools_;
    }

    function markets() external view returns (uint256[] memory, address[] memory) {
        return (reserveIds, pools);
    }

    function timerAddress(address vault) public view returns (address) {
        bytes32 salt = bytes32(uint256(uint160(vault)));
        return address(uint160(uint256(keccak256(abi.encodePacked(hex"ff", HUB, salt, TIMER_CODEHASH)))));
    }

    /// @notice Predicts the factory's next CREATE, shared across callers.
    function nextVault() public view returns (address) {
        uint256 nonce = vaultNonce;
        if (nonce <= 0x7f) {
            return address(uint160(uint256(keccak256(abi.encodePacked(hex"d694", address(this), uint8(nonce))))));
        }

        uint256 length = 1;
        for (uint256 remaining = nonce >> 8; remaining != 0; remaining >>= 8) {
            ++length;
        }
        bytes memory encoded = new bytes(length);
        for (uint256 i = length; i != 0; nonce >>= 8) {
            encoded[--i] = bytes1(uint8(nonce));
        }
        bytes32 hash = keccak256(
            abi.encodePacked(uint8(0xd6 + length), hex"94", address(this), uint8(0x80 + length), encoded)
        );
        return address(uint160(uint256(hash)));
    }

    /// @notice Creates the borrower's vault and funds its personal timer.
    function create(
        ShieldVault.Rule calldata rule,
        uint256 budget,
        uint256 deposit,
        uint256 checkEth,
        uint256 swapEth,
        bytes calldata swapData,
        uint256 minReact
    ) external payable nonReentrant refundsSurplus returns (address vault) {
        address current = vaultOf[msg.sender];
        if (current != address(0) && !ShieldVault(payable(current)).retired()) revert HasVault();
        if (checkEth < MIN_CHECK_RESERVE || swapEth == 0 || msg.value < checkEth + swapEth) revert TooLittleEth();

        vault = _createVault(checkEth);
        uint256 credited;
        if (deposit != 0) {
            uint256 before = USDC.balanceOf(vault);
            if (!USDC.transferFrom(msg.sender, vault, deposit)) revert TransferFailed();
            credited = USDC.balanceOf(vault) - before;
        }

        ShieldVault position = ShieldVault(payable(vault));
        position.initByFactory(rule, budget, credited);
        address timer = timerAddress(vault);
        emit VaultCreated(msg.sender, vault, timer, _state(position), msg.sender);
        uint256 bridged = _buyAndBridge(vault, false, swapEth, msg.value - checkEth - swapEth, swapData, minReact);
        emit ChecksFunded(vault, msg.sender, bridged);
    }

    function _createVault(uint256 checkEth) internal returns (address vault) {
        address predicted = nextVault();
        // Vault deployment is this factory's only CREATE.
        ++vaultNonce;
        vault = address(
            new ShieldVault{value: checkEth}(
                SPOKE,
                GIVER,
                USDC,
                SUGAR,
                CL_FACTORY,
                CALLBACK_PROXY,
                timerAddress(predicted),
                msg.sender,
                FEED_RESERVE,
                MIN_POOL_LIQUIDITY,
                reserveIds,
                pools
            )
        );
        assert(vault == predicted);
        vaultOf[msg.sender] = vault;
        isVault[vault] = true;
        announcedAt[vault] = block.timestamp;
    }

    /// @notice Anyone may fund a paused or active vault's timer.
    function fundChecks(address vault, uint256 swapEth, bytes calldata swapData, uint256 minReact)
        external
        payable
        nonReentrant
        refundsSurplus
    {
        if (_vault(vault).retired()) revert IsRetired();
        uint256 bridged = _buyAndBridge(vault, false, swapEth, msg.value - swapEth, swapData, minReact);
        emit ChecksFunded(vault, msg.sender, bridged);
    }

    /// @notice Re-emits VaultCreated for `vault` and funds the hub's reaction via `swapEth` -> REACT -> `HUB`.
    function announce(address vault, uint256 swapEth, bytes calldata swapData, uint256 minReact)
        external
        payable
        nonReentrant
        refundsSurplus
    {
        ShieldVault position = _vault(vault);
        if (msg.sender != position.USER()) revert NotBorrower();
        if (block.timestamp < announcedAt[vault] + ANNOUNCE_GAP) revert TooSoon();
        announcedAt[vault] = block.timestamp;
        _buyAndBridge(vault, true, swapEth, msg.value - swapEth, swapData, minReact);
        emit VaultCreated(msg.sender, vault, timerAddress(vault), _state(position), position.withdrawer());
    }

    function _vault(address v) private view returns (ShieldVault) {
        if (!isVault[v]) revert NotVault();
        return ShieldVault(payable(v));
    }

    function _state(ShieldVault vault) private view returns (uint8) {
        if (vault.retired()) return 2;
        return vault.active() ? 1 : 0;
    }

    function _buyAndBridge(
        address vault,
        bool toHub,
        uint256 swapEth,
        uint256 feeEth,
        bytes calldata swapData,
        uint256 minReact
    ) internal returns (uint256 got) {
        if (swapEth == 0 || msg.value < swapEth) revert TooLittleEth();
        uint256 before = REACT.balanceOf(address(this));
        (bool ok,) = ROUTER.call{value: swapEth}(swapData);
        if (!ok) revert SwapFailed();
        got = REACT.balanceOf(address(this)) - before;
        if (got < MIN_REACT || got < minReact) revert TooLittleReact(got);
        if (!REACT.transfer(vault, got)) revert TransferFailed();
        ShieldVault v = ShieldVault(payable(vault));
        if (toHub) v.sendToHub{value: feeEth}(got);
        else v.sendToClock{value: feeEth}(got);
    }

    receive() external payable {}
}
