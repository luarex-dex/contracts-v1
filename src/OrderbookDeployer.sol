// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Orderbook} from "./Orderbook.sol";

/// @title Orderbook Deployer
/// @notice Deploys Orderbook contracts on behalf of the Factory
/// @dev Extracted to keep Factory under EIP-170 size limit.
///      The deployer creates the Orderbook (becoming initial owner),
///      then transfers ownership to msg.sender (the Factory).
contract OrderbookDeployer {
    /// @notice The factory authorized to deploy orderbooks (set once)
    address public factory;

    /// @notice The deployer who can set the factory (prevents frontrunning)
    address public immutable initialDeployer;

    error OnlyFactory();
    error FactoryAlreadySet();
    error OnlyDeployer();

    event FactorySet(address indexed factory);

    constructor() {
        initialDeployer = msg.sender;
    }

    /// @notice Set the factory address (can only be called once, only by deployer)
    function setFactory(address _factory) external {
        if (msg.sender != initialDeployer) revert OnlyDeployer();
        if (factory != address(0)) revert FactoryAlreadySet();
        factory = _factory;
        emit FactorySet(_factory);
    }

    /// @notice Deploy a new Orderbook and transfer ownership to the caller
    /// @param vault The LuaRexVault contract address
    /// @param baseToken The base token of the trading pair
    /// @param quoteToken The quote token of the trading pair
    /// @param makerFee Fee for limit orders in tenths of basis points (can be negative for rebates)
    /// @param takerFee Fee for market orders in tenths of basis points
    /// @return market The address of the deployed Orderbook
    function deploy(address vault, address baseToken, address quoteToken, int256 makerFee, uint256 takerFee)
        external
        returns (address market)
    {
        if (msg.sender != factory) revert OnlyFactory();
        Orderbook ob = new Orderbook(vault, baseToken, quoteToken, makerFee, takerFee);
        ob.transferOwnership(msg.sender);
        return address(ob);
    }
}
