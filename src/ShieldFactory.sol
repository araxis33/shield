// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {ShieldVault, ISpoke, IGiver, IERC20, ISugarHelper, ICLFactory} from "./ShieldVault.sol";

/// @dev Reactive Bridge on Base (REACT ERC20 -> native REACT on Reactive Network).
interface IReactBridge {
    function bridge(uint256 uniqueish, address recipient, uint256 amount) external payable;
    function gas_fee() external view returns (uint256);
}

/// @title ShieldFactory
/// @notice Anyone with a USDC loan on the Aave Equities Hub makes their own ShieldVault here in one call:
///         the vault is created with the borrower's rule, the borrower's USDC reserve is moved in, ETH for the
///         timer's Base gas goes to the vault's callback reserve, and REACT that pays the vault's checks on the
///         shared ShieldHub is bought (KyberSwap) and bridged to the hub.
///
///         No owner, no admin, no fees. The factory holds nothing after a call returns.
contract ShieldFactory {
    ISpoke public immutable SPOKE;
    IGiver public immutable GIVER;
    IERC20 public immutable USDC;
    ISugarHelper public immutable SUGAR;
    ICLFactory public immutable CL_FACTORY;
    address public immutable CALLBACK_PROXY;
    address public immutable HUB; // ShieldHub on Reactive Network
    uint256 public immutable FEED_RESERVE;
    uint128 public immutable MIN_POOL_LIQUIDITY;
    IERC20 public immutable REACT; // REACT ERC20 on Base
    IReactBridge public immutable BRIDGE;
    address public immutable ROUTER; // KyberSwap router; the only address the factory ever calls with page data
    uint256 public immutable MIN_CHECK_RESERVE; // ETH a new vault must bring for its callback reserve

    uint256[] internal reserveIds;
    address[] internal pools;

    mapping(address user => address vault) public vaultOf;
    mapping(address vault => bool) public isVault;
    uint256 private nonce;
    uint256 private locked = 1;

    event VaultCreated(address indexed user, address indexed vault, uint256 reactBridged, bool active);
    event ChecksFunded(address indexed vault, address indexed payer, uint256 reactBridged);

    error HasVault();
    error NotVault();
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

    /// @dev ETH that was in the factory before this call (never the caller's); only the rest is refunded.
    uint256 private held;

    modifier refundsSurplus() {
        held = address(this).balance - msg.value;
        _;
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
        uint256 feedReserve;
        uint128 minPoolLiquidity;
        IERC20 react;
        IReactBridge bridge;
        address router;
        uint256 minCheckReserve;
    }

    constructor(Config memory c, uint256[] memory reserveIds_, address[] memory pools_) {
        if (reserveIds_.length != pools_.length || c.hub == address(0) || c.router == address(0)) revert BadConfig();
        SPOKE = c.spoke;
        GIVER = c.giver;
        USDC = c.usdc;
        SUGAR = c.sugar;
        CL_FACTORY = c.clFactory;
        CALLBACK_PROXY = c.callbackProxy;
        HUB = c.hub;
        FEED_RESERVE = c.feedReserve;
        MIN_POOL_LIQUIDITY = c.minPoolLiquidity;
        REACT = c.react;
        BRIDGE = c.bridge;
        ROUTER = c.router;
        MIN_CHECK_RESERVE = c.minCheckReserve;
        reserveIds = reserveIds_;
        pools = pools_;
    }

    function markets() external view returns (uint256[] memory, address[] memory) {
        return (reserveIds, pools);
    }

    /// @notice Make the caller's vault.
    /// @param rule The borrower's rule; triggerHF == 0 leaves the vault switched off.
    /// @param budget USDC the automaton may spend before the borrower re-confirms.
    /// @param deposit USDC moved from the caller to the vault's reserve (caller approved this factory).
    /// @param checkEth Part of msg.value that becomes the vault's callback reserve (Base gas of the timer's checks).
    /// @param swapEth Part of msg.value swapped to REACT for the vault's checks; the rest pays the bridge fee.
    /// @param swapData KyberSwap router calldata built by the page for (ETH -> REACT, recipient = this factory).
    /// @param minReact Least REACT the swap must deliver.
    function create(
        ShieldVault.Rule calldata rule,
        uint256 budget,
        uint256 deposit,
        uint256 checkEth,
        uint256 swapEth,
        bytes calldata swapData,
        uint256 minReact
    ) external payable nonReentrant refundsSurplus returns (address vault) {
        if (vaultOf[msg.sender] != address(0)) revert HasVault();
        if (checkEth < MIN_CHECK_RESERVE || msg.value < checkEth + swapEth) revert TooLittleEth();
        vault = address(
            new ShieldVault{value: checkEth}(
                SPOKE,
                GIVER,
                USDC,
                SUGAR,
                CL_FACTORY,
                CALLBACK_PROXY,
                HUB,
                msg.sender,
                FEED_RESERVE,
                MIN_POOL_LIQUIDITY,
                reserveIds,
                pools
            )
        );
        vaultOf[msg.sender] = vault;
        isVault[vault] = true;
        uint256 credited;
        if (deposit != 0) {
            uint256 before = USDC.balanceOf(vault);
            if (!USDC.transferFrom(msg.sender, vault, deposit)) revert TransferFailed();
            credited = USDC.balanceOf(vault) - before;
        }
        ShieldVault(payable(vault)).initByFactory(rule, budget, credited);
        uint256 bridged = _buyAndBridge(swapEth, msg.value - checkEth - swapEth, swapData, minReact);
        emit VaultCreated(msg.sender, vault, bridged, ShieldVault(payable(vault)).active());
    }

    /// @notice Anyone may buy more checks for a vault.
    function fundChecks(address vault, uint256 swapEth, bytes calldata swapData, uint256 minReact)
        external
        payable
        nonReentrant
        refundsSurplus
    {
        if (!isVault[vault]) revert NotVault();
        if (swapEth == 0 || msg.value < swapEth) revert TooLittleEth();
        uint256 bridged = _buyAndBridge(swapEth, msg.value - swapEth, swapData, minReact);
        emit ChecksFunded(vault, msg.sender, bridged);
    }

    function _buyAndBridge(uint256 swapEth, uint256 feeEth, bytes calldata swapData, uint256 minReact)
        internal
        returns (uint256 got)
    {
        if (swapEth == 0) return 0;
        uint256 before = REACT.balanceOf(address(this));
        (bool ok,) = ROUTER.call{value: swapEth}(swapData);
        if (!ok) revert SwapFailed();
        got = REACT.balanceOf(address(this)) - before;
        if (got < minReact || got == 0) revert TooLittleReact(got);
        if (!REACT.approve(address(BRIDGE), got)) revert TransferFailed();
        BRIDGE.bridge{value: feeEth}(uint256(keccak256(abi.encode(msg.sender, block.number, ++nonce))), HUB, got);
        if (REACT.allowance(address(this), address(BRIDGE)) != 0) revert TransferFailed();
    }

    /// @dev Bridge and router refund excess ETH here; it goes back to the caller in the same call.
    ///      ETH sent here outside a call stays here; nobody can take it.
    receive() external payable {}
}
