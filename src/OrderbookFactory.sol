// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";

interface ILuaRexVault {
    function authorizeMarket(address market) external;
    function deauthorizeMarket(address market) external;
    function pause() external;
    function unpause() external;
    function setTrustedRouter(address router) external;
    function withdrawFees(address token, address to) external;
    function allowToken(address token) external;
    function disallowToken(address token) external;
    function allowTokensBatch(address[] calldata tokens) external;
    function setTokenAllowlistEnabled(bool enabled) external;
    function emergencyUnlock(address market, address user, address token) external;
    function emergencyUnlockBatch(address market, address[] calldata users, address[] calldata tokens) external;
    function enterLockdown() external;
    function forceWithdraw(address token, address user) external;
    function forceWithdrawBatch(address token, address[] calldata users) external;
function rescueTokens(address token, address to) external;
}

interface IOrderbookDeployer {
    function deploy(address vault, address baseToken, address quoteToken, int256 makerFee, uint256 takerFee)
        external
        returns (address);
    function setFactory(address _factory) external;
}

interface IOwnable2Step {
    function acceptOwnership() external;
}

interface IOrderbookSetup {
    function setTrustedRouter(address router) external;
    function transferOwnership(address newOwner) external;
    function pause() external;
    function unpause() external;
    function setFees(int256 makerFee, uint256 takerFee) external;
    function setMinOrderSize(uint256 minOrderSize) external;
    function setMinOrderValue(uint256 minOrderValue) external;
    function baseToken() external view returns (address);
    function quoteToken() external view returns (address);
}

/// @title Orderbook Factory
/// @notice Factory contract for creating and managing Orderbook markets
/// @dev Only owner can create markets
contract OrderbookFactory is Ownable2Step {
    // ============ State Variables ============

    /// @notice The LuaRexVault for balance management
    ILuaRexVault public immutable vault;

    /// @notice The deployer contract for creating Orderbook instances
    IOrderbookDeployer public immutable deployer;

    /// @notice Guardian address that can emergency-pause markets and vault (but NOT unpause)
    address public guardian;

    /// @notice Default maker fee for new markets (-0.05% = -50 tenths of bps)
    int256 public defaultMakerFee = -50;

    /// @notice Default taker fee for new markets (0.3% = 300 tenths of bps)
    uint256 public defaultTakerFee = 300;

    /// @notice Default min order size for new markets
    uint256 public defaultMinOrderSize = 0;

    /// @notice Default min order value for new markets
    uint256 public defaultMinOrderValue = 0;

    /// @notice Trusted router for all markets
    address public trustedRouter;

    /// @notice All created markets
    address[] public markets;

    /// @notice Mapping from token pair to market address
    /// @dev keccak256(baseToken, quoteToken) => market address
    mapping(bytes32 => address) public getMarket;

    /// @notice Whether an address is a market created by this factory
    mapping(address => bool) public isMarket;

    // ============ Events ============

    event MarketCreated(address indexed market, address indexed baseToken, address indexed quoteToken, address creator);
    event MarketOwnershipTransferred(address indexed market, address indexed newOwner);
    event DefaultFeesUpdated(int256 makerFee, uint256 takerFee);
    event DefaultMinOrderSizeUpdated(uint256 defaultMinOrderSize);
    event DefaultMinOrderValueUpdated(uint256 defaultMinOrderValue);
    event TrustedRouterUpdated(address indexed router);
    event MarketDelisted(address indexed market);
    event GuardianUpdated(address indexed guardian);
    event LockdownEntered();

    // ============ Errors ============

    error MarketAlreadyExists();
    error InvalidTokens();
    error InvalidFee();
    error ZeroAddress();
    error NotFactoryMarket();
    error NotGuardian();

    // ============ Modifiers ============

    modifier onlyFactoryMarket(address market) {
        if (!isMarket[market]) revert NotFactoryMarket();
        _;
    }

    // ============ Constructor ============

    /// @param _vault The LuaRexVault contract for balance management
    /// @param _deployer The OrderbookDeployer contract for creating markets
    /// @dev After deployment, the deployer's initialDeployer must call
    ///      deployer.setFactory(address(factory)) to lock the deployer.
    constructor(address _vault, address _deployer) Ownable(msg.sender) {
        if (_vault == address(0) || _deployer == address(0)) revert ZeroAddress();
        vault = ILuaRexVault(_vault);
        deployer = IOrderbookDeployer(_deployer);
    }

    // ============ Market Creation ============

    /// @notice Create a new orderbook market
    /// @param baseToken The base token of the trading pair
    /// @param quoteToken The quote token of the trading pair
    /// @return market The address of the created Orderbook
    function createMarket(address baseToken, address quoteToken) external onlyOwner returns (address market) {

        // Validate tokens
        if (baseToken == address(0) || quoteToken == address(0)) {
            revert InvalidTokens();
        }
        if (baseToken == quoteToken) {
            revert InvalidTokens();
        }

        // Check market doesn't already exist
        bytes32 pairHash = _getPairHash(baseToken, quoteToken);
        if (getMarket[pairHash] != address(0)) {
            revert MarketAlreadyExists();
        }

        // Deploy new Orderbook via external deployer
        market = deployer.deploy(address(vault), baseToken, quoteToken, defaultMakerFee, defaultTakerFee);

        // Accept ownership (deployer initiated transfer to this contract)
        IOwnable2Step(market).acceptOwnership();

        // Set trusted router if configured
        if (trustedRouter != address(0)) {
            IOrderbookSetup(market).setTrustedRouter(trustedRouter);
        }

        if (defaultMinOrderSize > 0) {
            IOrderbookSetup(market).setMinOrderSize(defaultMinOrderSize);
        }
        if (defaultMinOrderValue > 0) {
            IOrderbookSetup(market).setMinOrderValue(defaultMinOrderValue);
        }

        // Authorize market on vault
        vault.authorizeMarket(market);

        // Store market
        markets.push(market);
        getMarket[pairHash] = market;
        isMarket[market] = true;

        emit MarketCreated(market, baseToken, quoteToken, msg.sender);
    }

    // ============ View Functions ============

    /// @notice Get total number of markets
    function getMarketsCount() external view returns (uint256) {
        return markets.length;
    }

    /// @notice Get all markets
    function getAllMarkets() external view returns (address[] memory) {
        return markets;
    }

    /// @notice Get markets with pagination
    /// @param offset Starting index
    /// @param limit Maximum number of markets to return
    function getMarkets(uint256 offset, uint256 limit) external view returns (address[] memory result) {
        uint256 length = markets.length;
        if (offset >= length) return new address[](0);

        uint256 end = offset + limit;
        if (end > length) end = length;
        uint256 count = end - offset;

        result = new address[](count);
        for (uint256 i = 0; i < count; i++) {
            result[i] = markets[offset + i];
        }
    }

    /// @notice Get market by token pair
    /// @param baseToken The base token
    /// @param quoteToken The quote token
    function getMarketByPair(address baseToken, address quoteToken) external view returns (address) {
        return getMarket[_getPairHash(baseToken, quoteToken)];
    }

    // ============ Factory Admin Functions ============

    /// @notice Update default fees for new markets
    /// @param makerFee Default maker fee in tenths of basis points (can be negative)
    /// @param takerFee Default taker fee in tenths of basis points
    function setDefaultFees(int256 makerFee, uint256 takerFee) external onlyOwner {
        if (makerFee < -10000 || makerFee > 0 || takerFee > 10000) {
            revert InvalidFee();
        }
        if (int256(takerFee) + makerFee < 0) {
            revert InvalidFee();
        }
        defaultMakerFee = makerFee;
        defaultTakerFee = takerFee;
        emit DefaultFeesUpdated(makerFee, takerFee);
    }

    /// @notice Update default minimum order size for new markets
    /// @param _defaultMinOrderSize Default minimum order size
    function setDefaultMinOrderSize(uint256 _defaultMinOrderSize) external onlyOwner {
        defaultMinOrderSize = _defaultMinOrderSize;
        emit DefaultMinOrderSizeUpdated(_defaultMinOrderSize);
    }

    /// @notice Update default minimum order value for new markets
    /// @param _defaultMinOrderValue Default minimum order value
    function setDefaultMinOrderValue(uint256 _defaultMinOrderValue) external onlyOwner {
        defaultMinOrderValue = _defaultMinOrderValue;
        emit DefaultMinOrderValueUpdated(_defaultMinOrderValue);
    }

    /// @notice Set the trusted router for all new markets
    /// @param router The router address
    function setTrustedRouter(address router) external onlyOwner {
        trustedRouter = router;
        emit TrustedRouterUpdated(router);
    }

    /// @notice Set the guardian address for emergency pausing
    /// @param _guardian The guardian address (address(0) to disable)
    function setGuardian(address _guardian) external onlyOwner {
        guardian = _guardian;
        emit GuardianUpdated(_guardian);
    }

    // ============ Market Admin Functions ============

    /// @notice Update trusted router on an existing market
    function setMarketRouter(address market, address router) external onlyOwner onlyFactoryMarket(market) {
        IOrderbookSetup(market).setTrustedRouter(router);
    }

    /// @notice Set trusted router on a range of markets (paginated)
    /// @param router The new router address
    /// @param start Starting index (inclusive)
    /// @param end Ending index (exclusive)
    function setMarketsRouterRange(address router, uint256 start, uint256 end) external onlyOwner {
        uint256 length = markets.length;
        if (end > length) end = length;
        for (uint256 i = start; i < end; i++) {
            if (!isMarket[markets[i]]) continue;
            try IOrderbookSetup(markets[i]).setTrustedRouter(router) {} catch {}
        }
    }

    /// @notice Transfer ownership of a market out of the factory (2-step)
    /// @dev Initiates transfer. New owner must call acceptOwnership() on the market to complete.
    function transferMarketOwnership(address market, address newOwner) external onlyOwner onlyFactoryMarket(market) {
        if (newOwner == address(0)) revert ZeroAddress();
        IOrderbookSetup(market).transferOwnership(newOwner);
        emit MarketOwnershipTransferred(market, newOwner);
    }

    /// @notice Pause a market (callable by owner OR guardian)
    function pauseMarket(address market) external onlyFactoryMarket(market) {
        if (msg.sender != owner() && msg.sender != guardian) revert NotGuardian();
        IOrderbookSetup(market).pause();
    }

    /// @notice Unpause a market (owner only — guardian cannot unpause)
    function unpauseMarket(address market) external onlyOwner onlyFactoryMarket(market) {
        IOrderbookSetup(market).unpause();
    }

    /// @notice Emergency pause the vault (callable by owner OR guardian)
    /// @dev Guardian can pause but NOT unpause. Use unpauseVault() to unpause.
    function pauseVault() external {
        if (msg.sender != owner() && msg.sender != guardian) revert NotGuardian();
        vault.pause();
    }

    /// @notice Enter lockdown mode — irreversible emergency shutdown
    /// @dev Callable by owner OR guardian. Locks down vault. Call pauseMarketsRange() to pause markets.
    function enterLockdown() external {
        if (msg.sender != owner() && msg.sender != guardian) revert NotGuardian();

        // Lockdown the vault (pauses + sets lockdownMode)
        vault.enterLockdown();

        // Pause markets in first batch (up to 50 to avoid gas issues)
        uint256 length = markets.length;
        uint256 end = length < 50 ? length : 50;
        for (uint256 i = 0; i < end; i++) {
            if (!isMarket[markets[i]]) continue;
            try IOrderbookSetup(markets[i]).pause() {} catch {}
        }

        emit LockdownEntered();
    }

    /// @notice Pause a range of markets (for use after lockdown with many markets)
    /// @param start Starting index (inclusive)
    /// @param end Ending index (exclusive)
    function pauseMarketsRange(uint256 start, uint256 end) external {
        if (msg.sender != owner() && msg.sender != guardian) revert NotGuardian();
        uint256 length = markets.length;
        if (end > length) end = length;
        for (uint256 i = start; i < end; i++) {
            if (!isMarket[markets[i]]) continue;
            try IOrderbookSetup(markets[i]).pause() {} catch {}
        }
    }

    /// @notice Update fees on an existing market
    function setMarketFees(address market, int256 makerFee, uint256 takerFee)
        external
        onlyOwner
        onlyFactoryMarket(market)
    {
        IOrderbookSetup(market).setFees(makerFee, takerFee);
    }

    /// @notice Set minimum order size on a market
    function setMarketMinOrderSize(address market, uint256 _minOrderSize)
        external
        onlyOwner
        onlyFactoryMarket(market)
    {
        IOrderbookSetup(market).setMinOrderSize(_minOrderSize);
    }

    /// @notice Set minimum order value on a market
    function setMarketMinOrderValue(address market, uint256 _minOrderValue)
        external
        onlyOwner
        onlyFactoryMarket(market)
    {
        IOrderbookSetup(market).setMinOrderValue(_minOrderValue);
    }

    // ============ Vault Admin Functions ============

    /// @notice Unpause the vault (owner only — guardian cannot unpause)
    function unpauseVault() external onlyOwner {
        vault.unpause();
    }

    /// @notice Set the trusted router on the vault
    function setVaultRouter(address router) external onlyOwner {
        vault.setTrustedRouter(router);
    }

    /// @notice Withdraw collected protocol fees from the vault
    function withdrawVaultFees(address token, address to) external onlyOwner {
        vault.withdrawFees(token, to);
    }

    /// @notice Allow a token on the vault
    function allowVaultToken(address token) external onlyOwner {
        vault.allowToken(token);
    }

    /// @notice Disallow a token on the vault
    function disallowVaultToken(address token) external onlyOwner {
        vault.disallowToken(token);
    }

    /// @notice Batch allow tokens on the vault
    function allowVaultTokensBatch(address[] calldata tokens) external onlyOwner {
        vault.allowTokensBatch(tokens);
    }

    /// @notice Enable or disable the vault's token allowlist
    function setVaultTokenAllowlist(bool enabled) external onlyOwner {
        vault.setTokenAllowlistEnabled(enabled);
    }

    /// @notice Emergency unlock funds from a deauthorized market
    function emergencyUnlock(address market, address user, address token) external onlyOwner {
        vault.emergencyUnlock(market, user, token);
    }

    /// @notice Emergency unlock funds for multiple users from a deauthorized market
    function emergencyUnlockBatch(address market, address[] calldata users, address[] calldata tokens) external onlyOwner {
        vault.emergencyUnlockBatch(market, users, tokens);
    }

    /// @notice Force-withdraw a user's full balance (lockdown only)
    function forceWithdraw(address token, address user) external onlyOwner {
        vault.forceWithdraw(token, user);
    }

    /// @notice Force-withdraw multiple users' balances (lockdown only)
    function forceWithdrawBatch(address token, address[] calldata users) external onlyOwner {
        vault.forceWithdrawBatch(token, users);
    }

    /// @notice Rescue tokens accidentally sent directly to the vault
    function rescueVaultTokens(address token, address to) external onlyOwner {
        vault.rescueTokens(token, to);
    }

    /// @notice Accept pending vault ownership transfer (one-time setup)
    /// @dev Use this after calling vault.transferOwnership(address(factory))
    function acceptVaultOwnership() external onlyOwner {
        IOwnable2Step(address(vault)).acceptOwnership();
    }

    /// @notice Delist a market from the factory and deauthorize it on the vault
    /// @dev Marks isMarket as false and removes vault authorization.
    ///      Does not remove from markets array (gas expensive).
    function delistMarket(address market) external onlyOwner onlyFactoryMarket(market) {
        isMarket[market] = false;

        // Clear pair mapping so a replacement market can be created
        bytes32 pairHash = _getPairHash(
            IOrderbookSetup(market).baseToken(),
            IOrderbookSetup(market).quoteToken()
        );
        delete getMarket[pairHash];

        vault.deauthorizeMarket(market);
        emit MarketDelisted(market);
    }

    // ============ Internal Functions ============

    function _getPairHash(address baseToken, address quoteToken) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(baseToken, quoteToken));
    }
}
