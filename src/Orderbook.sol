// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

interface ILuaRexVault {
    function lock(address user, address token, uint256 amount) external;
    function unlock(address user, address token, uint256 amount) external;
    function settleTrade(
        address maker,
        address taker,
        address makerGivesToken,
        address takerGivesToken,
        uint256 makerGivesAmount,
        uint256 takerGivesAmount,
        int256 makerFee,
        uint256 takerFee
    ) external;
    function getAvailableBalance(address user, address token) external view returns (uint256);
    function getLockedBalance(address market, address user, address token) external view returns (uint256);
    function authorizedMarkets(address market) external view returns (bool);
}

/// @title Orderbook DEX
/// @notice A fully on-chain orderbook for trading ERC20 token pairs
/// @dev Implements limit orders with price-time priority matching. Uses LuaRexVault for balance management.
contract Orderbook is ReentrancyGuard, Ownable2Step, Pausable {
    // ============ Enums ============

    enum Side {
        Buy,
        Sell
    }

    enum OrderType {
        GTC, // Good-Til-Cancelled: rests on book until filled or cancelled
        FOK, // Fill-or-Kill: must fill entirely or revert
        IOC, // Immediate-or-Cancel: fill what's possible, cancel rest
        PostOnly // Maker only: revert if would match immediately
    }

    // ============ Structs ============

    /// @dev Packed order struct - optimized for gas (4 storage slots instead of 9)
    struct Order {
        // Slot 1: price and amount (both uint128 - sufficient for most tokens)
        uint128 price; // Price in quote tokens per base token (scaled by PRICE_PRECISION)
        uint128 amount; // Original amount in base tokens
        // Slot 2: filled and id
        uint128 filled; // Amount already filled
        uint64 id; // Order ID (supports 18 quintillion orders)
        bool active;
        // Slot 3: owner
        address owner; // 20 bytes
        // Slot 4: side, userOrdersIndex, and doubly-linked list pointers for FIFO price level
        Side side;
        uint32 userOrdersIndex; // Index in userOrders array for O(1) removal
        uint64 nextInLevel; // Next order in price level linked list (0 = tail)
        uint64 prevInLevel; // Previous order in price level linked list (0 = head)
        // Slot 5: tracked locked amount in vault (eliminates rounding drift on edit/cancel)
        uint256 locked; // Actual locked amount in vault for this order
    }

    struct OrderParams {
        Side side;
        uint256 price;
        uint256 amount;
    }

    struct EditParams {
        uint256 orderId;
        uint256 newPrice; // 0 to keep current
        uint256 newAmount; // 0 to keep current
    }

    // ============ Constants ============

    uint256 public constant PRICE_PRECISION = 1e18;
    uint256 public constant FEE_PRECISION = 100000; // 1 unit = 0.001% (1/10th of a basis point)
    uint256 private constant MAX_PRICE_LEVELS_SCAN = 50;
    uint256 private constant MAX_ITER_PER_LEVEL = 500;

    // ============ State Variables ============

    IERC20 public immutable baseToken;
    IERC20 public immutable quoteToken;
    ILuaRexVault public immutable vault;

    uint64 public nextOrderId = 1;
    int256 public makerFee; // Fee for limit orders in tenths of basis points (can be negative for rebates)
    uint256 public takerFee; // Fee for market orders in tenths of basis points (always non-negative)

    // Trusted router for delegated operations
    address public trustedRouter;

    // Order storage
    mapping(uint256 => Order) public orders;

    // User's active orders (for efficient iteration)
    mapping(address => uint256[]) private userOrders;

    // Price level tracking via doubly-linked lists for FIFO matching
    // Side => price => head/tail order IDs (0 = empty, nextOrderId starts at 1)
    mapping(Side => mapping(uint256 => uint64)) private priceLevelHead;
    mapping(Side => mapping(uint256 => uint64)) private priceLevelTail;

    // Price level doubly-linked list (sorted ascending: lowest → highest)
    // O(1) insertion/removal eliminates gas griefing via bubble-sort or array shifting
    mapping(Side => mapping(uint256 => uint256)) private nextPriceLevel; // price → next higher price (0 = tail)
    mapping(Side => mapping(uint256 => uint256)) private prevPriceLevel; // price → next lower price (0 = head)
    mapping(Side => uint256) private lowestPriceLevel;  // lowest price in list (0 = empty)
    mapping(Side => uint256) private highestPriceLevel;  // highest price in list (0 = empty)
    mapping(Side => uint256) private priceLevelCount;    // number of price levels

    // Minimum order size in base token units (0 = no minimum beyond DustOrder check)
    uint256 public minOrderSize;
    // Minimum order value in quote token units
    uint256 public minOrderValue;

    // ============ Events ============

    event OrderCreated(
        uint256 indexed orderId, address indexed owner, Side side, uint256 price, uint256 amount
    );
    event OrderEdited(
        uint256 indexed orderId, uint256 oldPrice, uint256 newPrice, uint256 oldAmount, uint256 newAmount
    );
    event OrderCancelled(uint256 indexed orderId);
    event OrderFilled(
        uint256 indexed orderId,
        address indexed taker,
        uint256 filledAmount,
        uint256 remainingAmount,
        uint256 price,
        Side takerSide,
        int256 takerFee,
        int256 makerFee
    );
    event Trade(
        address indexed trader,
        bool isMaker,
        Side side,
        uint256 amount,
        uint256 totalCost,
        int256 fee // int256 to support maker rebates (negative fees)
    );
    event FeesUpdated(int256 makerFee, uint256 takerFee);
    event TrustedRouterUpdated(address indexed router);
    event MinOrderSizeUpdated(uint256 minOrderSize);
    event MinOrderValueUpdated(uint256 minOrderValue);


    // ============ Errors ============

    error InvalidAmount();
    error InvalidPrice();
    error InsufficientBalance();
    error OrderNotFound();
    error NotOrderOwner();
    error OrderNotActive();
    error InvalidFee();

    error ZeroAddress();
    error EmptyBatch();
    error BatchTooLarge();
    error FOKNotFilled();
    error PostOnlyWouldMatch();
    error NegativeNetFee();
    error NotTrustedRouter();
    error PriceOverflow();
    error AmountOverflow();
    error SameToken();
    error EditWouldCross();
    error DustOrder();
    error OrderTooSmall();

    // ============ Constructor ============

    /// @param _vault The LuaRexVault contract for balance management
    /// @param _baseToken The base token of the trading pair
    /// @param _quoteToken The quote token of the trading pair
    /// @param _makerFee Fee for limit orders in tenths of basis points (can be negative for rebates)
    /// @param _takerFee Fee for market orders in tenths of basis points (must be non-negative)
    constructor(address _vault, address _baseToken, address _quoteToken, int256 _makerFee, uint256 _takerFee)
        Ownable(msg.sender)
    {
        if (_vault == address(0) || _baseToken == address(0) || _quoteToken == address(0)) revert ZeroAddress();
        if (_baseToken == _quoteToken) revert SameToken();
        if (_makerFee < -10000 || _makerFee > 0 || _takerFee > 10000) revert InvalidFee();
        // Ensure net fee is non-negative (taker fee must cover maker rebates)
        if (int256(_takerFee) + _makerFee < 0) revert NegativeNetFee();

        vault = ILuaRexVault(_vault);
        baseToken = IERC20(_baseToken);
        quoteToken = IERC20(_quoteToken);
        makerFee = _makerFee;
        takerFee = _takerFee;
    }

    // ============ Modifiers ============

    modifier onlyTrustedRouter() {
        if (msg.sender != trustedRouter || trustedRouter == address(0)) {
            revert NotTrustedRouter();
        }
        _;
    }

    // ============ Order Management (Router Only) ============

    /// @notice Create a new limit order on behalf of a user (router only)
    /// @param user The user to create the order for
    /// @param side Buy or Sell
    /// @param price Price in quote tokens per base token (scaled by PRICE_PRECISION)
    /// @param amount Amount of base tokens
    /// @param orderType The order type (GTC, FOK, IOC, PostOnly)
    /// @return orderId The ID of the created order (0 for fully filled IOC/FOK)
    function createOrderFor(address user, Side side, uint256 price, uint256 amount, OrderType orderType)
        external
        nonReentrant
        whenNotPaused
        onlyTrustedRouter
        returns (uint256 orderId)
    {
        return _createOrderForUser(user, side, price, amount, orderType);
    }

    /// @notice Execute a budget-limited market buy on behalf of a user (router only)
    /// @dev For "spend exactly X quote" semantics. Matches against the ask book
    ///      from lowest to highest price until the quote budget is exhausted.
    ///      No resting order is created. Equivalent to an IOC buy with a quote spending cap.
    /// @param user The user to execute the market buy for
    /// @param maxQuoteSpend Maximum quote tokens to spend
    /// @return baseFilled Amount of base tokens filled
    /// @return quoteSpent Amount of quote tokens spent
    function marketBuyFor(address user, uint256 maxQuoteSpend)
        external
        nonReentrant
        whenNotPaused
        onlyTrustedRouter
        returns (uint256 baseFilled, uint256 quoteSpent)
    {
        if (maxQuoteSpend == 0) revert InvalidAmount();

        (uint256 filled, uint256 totalCost, uint256 totalTakerFee) =
            _executeTradeFor(user, Side.Buy, type(uint128).max, type(uint128).max, true, maxQuoteSpend);

        if (filled > 0) {
            emit Trade(user, false, Side.Buy, filled, totalCost, int256(totalTakerFee));
        }

        return (filled, totalCost);
    }

    /// @notice Create multiple orders on behalf of a user (router only)
    /// @param user The user to create the orders for
    /// @param orderParams Array of order parameters
    /// @return orderIds Array of created order IDs
    function createOrderBatchFor(address user, OrderParams[] calldata orderParams)
        external
        nonReentrant
        whenNotPaused
        onlyTrustedRouter
        returns (uint256[] memory orderIds)
    {
        if (orderParams.length == 0) revert EmptyBatch();
        if (orderParams.length > 50) revert BatchTooLarge();

        orderIds = new uint256[](orderParams.length);

        for (uint256 i = 0; i < orderParams.length; i++) {
            orderIds[i] = _createOrderForUser(
                user,
                orderParams[i].side,
                orderParams[i].price,
                orderParams[i].amount,
                OrderType.GTC
            );
        }
    }

    /// @notice Edit an existing order on behalf of a user (router only)
    /// @param user The user who owns the order
    /// @param orderId The order to edit
    /// @param newPrice New price (0 to keep current)
    /// @param newAmount New amount (0 to keep current)
    function editOrderFor(address user, uint256 orderId, uint256 newPrice, uint256 newAmount)
        external
        nonReentrant
        whenNotPaused
        onlyTrustedRouter
    {
        Order storage order = orders[orderId];

        if (order.id == 0) revert OrderNotFound();
        if (order.owner != user) revert NotOrderOwner();
        if (!order.active) revert OrderNotActive();

        _editOrderInternal(user, order, orderId, newPrice, newAmount);
    }

    /// @notice Edit multiple orders on behalf of a user (router only)
    /// @param user The user who owns the orders
    /// @param edits Array of edit parameters
    function editOrderBatchFor(address user, EditParams[] calldata edits)
        external
        nonReentrant
        whenNotPaused
        onlyTrustedRouter
    {
        if (edits.length == 0) revert EmptyBatch();
        if (edits.length > 50) revert BatchTooLarge();

        for (uint256 i = 0; i < edits.length; i++) {
            uint256 orderId = edits[i].orderId;
            Order storage order = orders[orderId];

            if (order.id == 0) revert OrderNotFound();
            if (order.owner != user) revert NotOrderOwner();

            if (!order.active) continue;

            _editOrderInternal(user, order, orderId, edits[i].newPrice, edits[i].newAmount);
        }
    }

    /// @notice Cancel a specific order on behalf of a user (router only)
    /// @param user The user who owns the order
    /// @param orderId The order to cancel
    function cancelOrderFor(address user, uint256 orderId) external nonReentrant onlyTrustedRouter {
        Order storage order = orders[orderId];

        if (order.id == 0) revert OrderNotFound();
        if (order.owner != user) revert NotOrderOwner();
        if (!order.active) revert OrderNotActive();

        _cancelOrder(order);
    }

    /// @notice Cancel multiple orders on behalf of a user (router only)
    /// @param user The user who owns the orders
    /// @param orderIds Array of order IDs to cancel
    function cancelOrderBatchFor(address user, uint256[] calldata orderIds) external nonReentrant onlyTrustedRouter {
        if (orderIds.length == 0) revert EmptyBatch();
        if (orderIds.length > 50) revert BatchTooLarge();

        for (uint256 i = 0; i < orderIds.length; i++) {
            Order storage order = orders[orderIds[i]];

            if (order.id == 0) revert OrderNotFound();
            if (order.owner != user) revert NotOrderOwner();
            if (!order.active) continue;

            _cancelOrder(order);
        }
    }



    // ============ Direct User Functions ============

    /// @notice Create a new limit order directly (no router needed)
    /// @param side Buy or Sell
    /// @param price Price in quote tokens per base token (scaled by PRICE_PRECISION)
    /// @param amount Amount of base tokens
    /// @param orderType The order type (GTC, FOK, IOC, PostOnly)
    /// @return orderId The ID of the created order (0 for fully filled IOC/FOK)
    function createOrder(Side side, uint256 price, uint256 amount, OrderType orderType)
        external
        nonReentrant
        whenNotPaused
        returns (uint256 orderId)
    {
        return _createOrderForUser(msg.sender, side, price, amount, orderType);
    }

    /// @notice Create multiple orders directly (no router needed)
    /// @param orderParams Array of order parameters
    /// @return orderIds Array of created order IDs
    function createOrderBatch(OrderParams[] calldata orderParams)
        external
        nonReentrant
        whenNotPaused
        returns (uint256[] memory orderIds)
    {
        if (orderParams.length == 0) revert EmptyBatch();
        if (orderParams.length > 50) revert BatchTooLarge();

        orderIds = new uint256[](orderParams.length);

        for (uint256 i = 0; i < orderParams.length; i++) {
            orderIds[i] = _createOrderForUser(
                msg.sender,
                orderParams[i].side,
                orderParams[i].price,
                orderParams[i].amount,
                OrderType.GTC
            );
        }
    }

    /// @notice Edit an existing order directly (no router needed)
    /// @param orderId The order to edit
    /// @param newPrice New price (0 to keep current)
    /// @param newAmount New amount (0 to keep current)
    function editOrder(uint256 orderId, uint256 newPrice, uint256 newAmount)
        external
        nonReentrant
        whenNotPaused
    {
        Order storage order = orders[orderId];

        if (order.id == 0) revert OrderNotFound();
        if (order.owner != msg.sender) revert NotOrderOwner();
        if (!order.active) revert OrderNotActive();

        _editOrderInternal(msg.sender, order, orderId, newPrice, newAmount);
    }

    /// @notice Edit multiple orders directly (no router needed)
    /// @param edits Array of edit parameters
    function editOrderBatch(EditParams[] calldata edits) external nonReentrant whenNotPaused {
        if (edits.length == 0) revert EmptyBatch();
        if (edits.length > 50) revert BatchTooLarge();

        for (uint256 i = 0; i < edits.length; i++) {
            uint256 oid = edits[i].orderId;
            Order storage order = orders[oid];

            if (order.id == 0) revert OrderNotFound();
            if (order.owner != msg.sender) revert NotOrderOwner();

            if (!order.active) continue;

            _editOrderInternal(msg.sender, order, oid, edits[i].newPrice, edits[i].newAmount);
        }
    }

    /// @notice Cancel a specific order directly (no router needed)
    /// @param orderId The order to cancel
    function cancelOrder(uint256 orderId) external nonReentrant {
        Order storage order = orders[orderId];

        if (order.id == 0) revert OrderNotFound();
        if (order.owner != msg.sender) revert NotOrderOwner();
        if (!order.active) revert OrderNotActive();

        _cancelOrder(order);
    }

    /// @notice Cancel multiple orders directly (no router needed)
    /// @param orderIds Array of order IDs to cancel
    function cancelOrderBatch(uint256[] calldata orderIds) external nonReentrant {
        if (orderIds.length == 0) revert EmptyBatch();
        if (orderIds.length > 50) revert BatchTooLarge();

        for (uint256 i = 0; i < orderIds.length; i++) {
            Order storage order = orders[orderIds[i]];

            if (order.id == 0) revert OrderNotFound();
            if (order.owner != msg.sender) revert NotOrderOwner();
            if (!order.active) continue;

            _cancelOrder(order);
        }
    }



    // ============ View Functions ============

    /// @notice Get order details
    function getOrder(uint256 orderId) external view returns (Order memory) {
        return orders[orderId];
    }

    /// @notice Get all order IDs for a user
    function getUserOrders(address user) external view returns (uint256[] memory) {
        return userOrders[user];
    }

    /// @notice Get the best bid price (highest buy price)
    /// @dev Returns 0 if no active bids found within scan cap
    function getBestBid() public view returns (uint256) {
        (uint256 price,) = _getBestPrice(Side.Buy);
        return price;
    }

    /// @notice Get the best ask price (lowest sell price)
    /// @dev Returns 0 if no active asks found within scan cap
    function getBestAsk() public view returns (uint256) {
        (uint256 price,) = _getBestPrice(Side.Sell);
        return price;
    }

    /// @notice Get orders at a specific price level (traverses linked list)
    function getOrdersAtPrice(Side side, uint256 price) external view returns (uint256[] memory) {
        // First pass: count orders
        uint256 count;
        uint64 current = priceLevelHead[side][price];
        while (current != 0) {
            unchecked { count++; }
            current = orders[current].nextInLevel;
        }

        // Second pass: build array
        uint256[] memory result = new uint256[](count);
        current = priceLevelHead[side][price];
        for (uint256 i = 0; i < count;) {
            result[i] = current;
            current = orders[current].nextInLevel;
            unchecked { i++; }
        }
        return result;
    }

    /// @notice Get all price levels for a side (ascending order)
    function getPriceLevels(Side side) external view returns (uint256[] memory) {
        uint256 count = priceLevelCount[side];
        uint256[] memory result = new uint256[](count);
        uint256 price = lowestPriceLevel[side];
        for (uint256 i = 0; i < count && price != 0; i++) {
            result[i] = price;
            price = nextPriceLevel[side][price];
        }
        return result;
    }

    /// @notice Get the lowest price level for a side (0 if empty)
    function getLowestPriceLevel(Side side) external view returns (uint256) {
        return lowestPriceLevel[side];
    }

    /// @notice Get the highest price level for a side (0 if empty)
    function getHighestPriceLevel(Side side) external view returns (uint256) {
        return highestPriceLevel[side];
    }

    /// @notice Get the next higher price level (0 if at end)
    function getNextPriceLevel(Side side, uint256 price) external view returns (uint256) {
        return nextPriceLevel[side][price];
    }

    /// @notice Get the next lower price level (0 if at start)
    function getPrevPriceLevel(Side side, uint256 price) external view returns (uint256) {
        return prevPriceLevel[side][price];
    }

    /// @notice Check if an order at given price would match immediately
    function wouldMatch(Side side, uint256 price) external view returns (bool) {
        return _wouldMatch(side, price);
    }

    // ============ Admin Functions ============

    /// @notice Pause the contract
    function pause() external onlyOwner {
        _pause();
    }

    /// @notice Unpause the contract
    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Update trading fees
    function setFees(int256 _makerFee, uint256 _takerFee) external onlyOwner {
        if (_makerFee < -10000 || _makerFee > 0 || _takerFee > 10000) revert InvalidFee();
        // Ensure net fee is non-negative (taker fee must cover maker rebates)
        if (int256(_takerFee) + _makerFee < 0) revert NegativeNetFee();
        makerFee = _makerFee;
        takerFee = _takerFee;
        emit FeesUpdated(_makerFee, _takerFee);
    }

    /// @notice Set the trusted router address
    /// @param _router The router address (address(0) to disable)
    function setTrustedRouter(address _router) external onlyOwner {
        trustedRouter = _router;
        emit TrustedRouterUpdated(_router);
    }

    /// @notice Set minimum order size in base token units
    /// @param _minOrderSize Minimum amount for GTC/PostOnly orders (0 to disable)
    function setMinOrderSize(uint256 _minOrderSize) external onlyOwner {
        minOrderSize = _minOrderSize;
        emit MinOrderSizeUpdated(_minOrderSize);
    }

    /// @notice Set minimum order value in quote token units
    /// @param _minOrderValue Minimum quote amount for GTC/PostOnly orders (0 to disable)
    function setMinOrderValue(uint256 _minOrderValue) external onlyOwner {
        minOrderValue = _minOrderValue;
        emit MinOrderValueUpdated(_minOrderValue);
    }

    // ============ Internal Functions ============

    /// @dev Helper to get total active amount at a price level (traverses linked list)
    function _getAmountAtPrice(Side side, uint256 price) internal view returns (uint256 totalAmount) {
        uint64 current = priceLevelHead[side][price];
        while (current != 0) {
            Order storage order = orders[current];
            if (order.active) {
                totalAmount += order.amount - order.filled;
            }
            current = order.nextInLevel;
        }
    }

    /// @dev Helper to quickly check if a price level has any active amount (O(1) in most cases)
    function _hasActiveOrder(Side side, uint256 price) internal view returns (bool) {
        uint64 current = priceLevelHead[side][price];
        while (current != 0) {
            Order storage order = orders[current];
            if (order.active && order.amount > order.filled) {
                return true; // Found active liquidity, return immediately
            }
            current = order.nextInLevel;
        }
        return false;
    }

    /// @dev Returns the best active price and whether the scan was exhaustive.
    /// Scans at most MAX_PRICE_LEVELS_SCAN levels to bound gas when many stale/expired
    /// price levels exist. When scanComplete is false, valid orders may exist beyond
    /// the scan window and callers must treat the result conservatively.
    function _getBestPrice(Side side) internal view returns (uint256 bestPrice, bool scanComplete) {
        uint256 scanned;
        if (side == Side.Buy) {
            // Best bid = highest price, walk descending
            uint256 price = highestPriceLevel[side];
            while (price != 0) {
                if (_hasActiveOrder(side, price)) return (price, true);
                price = prevPriceLevel[side][price];
                unchecked { scanned++; }
                if (scanned >= MAX_PRICE_LEVELS_SCAN) return (0, false);
            }
        } else {
            // Best ask = lowest price, walk ascending
            uint256 price = lowestPriceLevel[side];
            while (price != 0) {
                if (_hasActiveOrder(side, price)) return (price, true);
                price = nextPriceLevel[side][price];
                unchecked { scanned++; }
                if (scanned >= MAX_PRICE_LEVELS_SCAN) return (0, false);
            }
        }

        return (0, true);
    }

    /// @dev Returns true if an order at `price` on `side` would cross a known active order.
    /// If scan cap is reached without finding an active price, returns false (optimistic).
    /// Used for GTC post-matching checks where matching has already cleaned stale levels in its path.
    function _wouldMatch(Side side, uint256 price) internal view returns (bool) {
        if (side == Side.Buy) {
            (uint256 bestAsk,) = _getBestPrice(Side.Sell);
            return bestAsk > 0 && price >= bestAsk;
        } else {
            (uint256 bestBid,) = _getBestPrice(Side.Buy);
            return bestBid > 0 && price <= bestBid;
        }
    }

    struct TradeContext {
        address user;
        Side takerSide;
        Side bookSide;
        uint256 limitPrice;
        bool isIOC;
        uint256 maxQuoteSpend;    // 0 = no limit
        uint256 totalQuoteSpent;  // running total, updated by _matchAtPrice
    }

    /// @dev Execute trade for a specific user
    function _executeTradeFor(address user, Side side, uint256 amount, uint256 limitPrice, bool isIOC, uint256 maxQuoteSpend)
        internal
        returns (uint256 totalFilled, uint256 totalCost, uint256 totalTakerFee)
    {
        TradeContext memory ctx = TradeContext({
            user: user,
            takerSide: side,
            bookSide: side == Side.Buy ? Side.Sell : Side.Buy,
            limitPrice: limitPrice,
            isIOC: isIOC,
            maxQuoteSpend: maxQuoteSpend,
            totalQuoteSpent: 0
        });

        uint256 remainingAmount = amount;

        if (ctx.takerSide == Side.Buy) {
            // BUY order: match against SELL book (asks)
            // Iterate ascending (lowest ask first = best price for buyer)
            uint256 currentPrice = lowestPriceLevel[ctx.bookSide];
            while (currentPrice != 0 && remainingAmount > 0) {
                // Check price limit (buyer wants <= limit)
                if (ctx.limitPrice > 0 && currentPrice > ctx.limitPrice) break;

                // Save next before matching (matching may remove this price level)
                uint256 savedNext = nextPriceLevel[ctx.bookSide][currentPrice];

                (uint256 filled, uint256 cost, uint256 fee, uint256 newRemaining, bool hitCap) =
                    _matchAtPrice(ctx, currentPrice, remainingAmount);
                totalFilled += filled;
                totalCost += cost;
                totalTakerFee += fee;
                remainingAmount = newRemaining;

                // Budget exhausted — stop matching
                if (ctx.maxQuoteSpend > 0 && ctx.totalQuoteSpent >= ctx.maxQuoteSpend) break;

                if (priceLevelHead[ctx.bookSide][currentPrice] != 0 && hitCap && filled > 0) {
                    // Level still has orders and iter cap was hit with fills — retry same level
                    // (linked list head advanced past filled orders, so next call makes progress)
                } else {
                    // Level removed, or cap not hit, or cap hit with no fills — advance
                    currentPrice = savedNext;
                }
            }
        } else {
            // SELL order: match against BUY book (bids)
            // Iterate descending (highest bid first = best price for seller)
            uint256 currentPrice = highestPriceLevel[ctx.bookSide];
            while (currentPrice != 0 && remainingAmount > 0) {
                // Check price limit (seller wants >= limit)
                if (ctx.limitPrice > 0 && currentPrice < ctx.limitPrice) break;

                // Save prev before matching (matching may remove this price level)
                uint256 savedPrev = prevPriceLevel[ctx.bookSide][currentPrice];

                (uint256 filled, uint256 cost, uint256 fee, uint256 newRemaining, bool hitCap) =
                    _matchAtPrice(ctx, currentPrice, remainingAmount);
                totalFilled += filled;
                totalCost += cost;
                totalTakerFee += fee;
                remainingAmount = newRemaining;

                if (priceLevelHead[ctx.bookSide][currentPrice] != 0 && hitCap && filled > 0) {
                    // Level still has orders and iter cap was hit with fills — retry same level
                } else {
                    // Level removed, or cap not hit, or cap hit with no fills — advance
                    currentPrice = savedPrev;
                }
            }
        }
    }

    function _matchAtPrice(TradeContext memory ctx, uint256 price, uint256 remainingAmount)
        internal
        returns (uint256 filled, uint256 cost, uint256 fee, uint256 remaining, bool hitCap)
    {
        remaining = remainingAmount;
        uint256 iterCount;

        uint64 current = priceLevelHead[ctx.bookSide][price];
        while (current != 0 && remaining > 0) {
            // Bound total iterations per price level to prevent gas griefing
            // via mass inactive orders. Valid orders beyond the cap are left for
            // future matches. 500 iterations ≈ 3.15M gas in cold SLOADs.
            unchecked { iterCount++; }
            if (iterCount > MAX_ITER_PER_LEVEL) {
                hitCap = true;
                break;
            }

            Order storage order = orders[current];
            uint64 next = order.nextInLevel; // Save before potential unlink

            if (!order.active) {
                current = next;
                continue;
            }
            uint256 orderRemaining;
            unchecked {
                orderRemaining = order.amount - order.filled;
            }
            uint256 fillAmount = orderRemaining;
            if (remaining < fillAmount) fillAmount = remaining;

            uint256 fillCost = (price * fillAmount) / PRICE_PRECISION;
            if (fillCost == 0) {
                // If the order's FULL remaining has zero cost, it's a permanent zombie —
                // no taker can ever fill it. Auto-cancel to prevent wasting gas during matching.
                if ((price * orderRemaining) / PRICE_PRECISION == 0) {
                    _cancelOrder(order);
                }
                current = next;
                continue;
            }

            // Budget enforcement for buy-side with maxQuoteSpend
            if (ctx.maxQuoteSpend > 0 && ctx.takerSide == Side.Buy) {
                uint256 budgetLeft = ctx.maxQuoteSpend - ctx.totalQuoteSpent;
                if (fillCost > budgetLeft) {
                    fillAmount = (budgetLeft * PRICE_PRECISION) / price;
                    if (fillAmount == 0) break;
                    fillCost = (price * fillAmount) / PRICE_PRECISION;
                    if (fillCost == 0) break;
                }
            }

            // For IOC orders: check taker's available balance before fill to avoid revert-all.
            // If budget is insufficient for the full fill, constrain to a partial fill.
            if (ctx.isIOC) {
                address takerPaysToken = ctx.takerSide == Side.Buy ? address(quoteToken) : address(baseToken);
                uint256 takerNeeds = ctx.takerSide == Side.Buy ? fillCost : fillAmount;
                uint256 available = vault.getAvailableBalance(ctx.user, takerPaysToken);
                if (available < takerNeeds) {
                    if (ctx.takerSide == Side.Buy) {
                        fillAmount = (available * PRICE_PRECISION) / price;
                    } else {
                        fillAmount = available;
                    }
                    if (fillAmount == 0) break;
                    fillCost = (price * fillAmount) / PRICE_PRECISION;
                    if (fillCost == 0) break;
                }
            }

            uint256 fillTakerFee = _executeFill(order, ctx.user, fillAmount, fillCost, ctx.takerSide);

            unchecked {
                filled += fillAmount;
                cost += fillCost;
                fee += fillTakerFee;
                remaining -= fillAmount;
            }
            if (ctx.maxQuoteSpend > 0) {
                ctx.totalQuoteSpent += fillCost;
                if (ctx.totalQuoteSpent >= ctx.maxQuoteSpend) break;
            }

            current = next;
        }
    }

    /// @dev Create order for a specific user (used by router)
    function _createOrderForUser(
        address user,
        Side side,
        uint256 price,
        uint256 amount,
        OrderType orderType
    ) internal returns (uint256 orderId) {
        // Validate inputs
        if (amount == 0) revert InvalidAmount();
        if (price == 0 && orderType != OrderType.IOC && orderType != OrderType.FOK) revert InvalidPrice();
        if (price > type(uint128).max) revert PriceOverflow();
        if (amount > type(uint128).max) revert AmountOverflow();

        // Prevent unfillable orders where fillCost rounds to 0
        // IOC/FOK are exempt: they never rest on the book, and IOC uses price=1 as a floor
        if (
            price > 0 && orderType != OrderType.IOC && orderType != OrderType.FOK
                && (price * amount) / PRICE_PRECISION == 0
        ) {
            revert DustOrder();
        }

        // Enforce minimum order size for resting orders (GTC/PostOnly) to prevent
        // mass dust order attacks that exploit the per-level iteration cap
        if (orderType != OrderType.IOC && orderType != OrderType.FOK) {
            if (minOrderSize > 0 && amount < minOrderSize) {
                revert OrderTooSmall();
            }
            if (minOrderValue > 0 && (price * amount) / PRICE_PRECISION < minOrderValue) {
                revert OrderTooSmall();
            }
        }

        // Check if order would match immediately (for PostOnly)
        if (orderType == OrderType.PostOnly) {
            if (_wouldMatch(side, price)) revert PostOnlyWouldMatch();
        }

        // For FOK and IOC, try to fill immediately (no resting order)
        if (orderType == OrderType.FOK || orderType == OrderType.IOC) {
            return _executeImmediateOrderFor(user, side, price, amount, orderType);
        }

        // For GTC, always try matching (no _wouldMatch gate). The matching loop has no scan cap
        // and cleans stale price levels in its path, ensuring the post-matching cross check is accurate.
        uint256 remainingAmount = amount;
        if (orderType == OrderType.GTC) {
            // Execute matching (vault.settleTrade called per fill)
            (uint256 filled, uint256 totalCost, uint256 totalFee) = _executeTradeFor(user, side, amount, price, false, 0);

            // Emit trade event for matched portion (taker)
            if (filled > 0) {
                emit Trade(user, false, side, filled, totalCost, int256(totalFee));
            }

            // If fully filled, no resting order needed
            if (filled >= amount) {
                return 0;
            }

            unchecked {
                remainingAmount = amount - filled;
            }

            // After GTC matching, if buy-side remainder has zero quote value, treat as fully filled
            // (the DustOrder check at creation validates the original amount, but partial fills
            // can leave a remainder too small to lock)
            if (side == Side.Buy && (price * remainingAmount) / PRICE_PRECISION == 0) {
                return 0;
            }
        }

        // Lock funds for GTC/PostOnly resting order via vault
        uint256 lockedAmount;
        if (side == Side.Buy) {
            lockedAmount = (price * remainingAmount) / PRICE_PRECISION;
            vault.lock(user, address(quoteToken), lockedAmount);
        } else {
            lockedAmount = remainingAmount;
            vault.lock(user, address(baseToken), lockedAmount);
        }

        // Use unchecked for order ID increment - won't overflow in practice
        unchecked {
            orderId = nextOrderId++;
        }

        // Get user orders index for O(1) removal later
        uint32 userOrdersIdx = uint32(userOrders[user].length);

        orders[orderId] = Order({
            price: uint128(price),
            amount: uint128(remainingAmount),
            filled: 0,
            id: uint64(orderId),
            active: true,
            owner: user,
            side: side,
            userOrdersIndex: userOrdersIdx,
            nextInLevel: 0,
            prevInLevel: 0,
            locked: lockedAmount
        });

        userOrders[user].push(orderId);
        _addOrderToPriceLevel(side, price, orderId);

        emit OrderCreated(orderId, user, side, price, remainingAmount);
    }

    /// @dev Execute immediate order for a specific user (used by router)
    function _executeImmediateOrderFor(address user, Side side, uint256 price, uint256 amount, OrderType orderType)
        internal
        returns (uint256 orderId)
    {
        // Try to fill immediately (vault.settleTrade called per fill)
        (uint256 filled, uint256 totalCost, uint256 totalFee) =
            _executeTradeFor(user, side, amount, price, orderType == OrderType.IOC, 0);

        // Handle FOK - must fill entirely
        if (orderType == OrderType.FOK) {
            if (filled < amount) revert FOKNotFilled();
        }

        if (filled > 0) {
            emit Trade(user, false, side, filled, totalCost, int256(totalFee));
        }

        // IOC and FOK don't create resting orders
        return 0;
    }

    function _editOrderInternal(address user, Order storage order, uint256 orderId, uint256 newPrice, uint256 newAmount)
        internal
    {
        // Validate overflow before truncation to uint128
        if (newPrice > type(uint128).max) revert PriceOverflow();
        if (newAmount > type(uint128).max) revert AmountOverflow();

        // Cache order fields to avoid repeated storage reads
        uint128 oldPrice128 = order.price;
        uint128 oldAmount128 = order.amount;
        uint128 filled128 = order.filled;
        Side side = order.side;

        uint256 oldPrice = oldPrice128;
        uint256 oldAmount = oldAmount128;
        uint256 remainingAmount;
        unchecked {
            remainingAmount = oldAmount - filled128;
        }

        // Use tracked locked amount (avoids rounding drift from partial fills)
        uint256 oldLocked = order.locked;

        // Track if price changed for event
        uint256 currentPrice = oldPrice;

        // Apply price change
        if (newPrice > 0 && newPrice != oldPrice) {
            // Reject edit if new price would cross the spread
            if (_wouldMatch(side, newPrice)) revert EditWouldCross();
            _removeOrderFromPriceLevel(side, oldPrice, orderId);
            order.price = uint128(newPrice);
            currentPrice = newPrice;
            _addOrderToPriceLevel(side, newPrice, orderId);
        }

        // Apply amount change
        uint256 finalAmount = oldAmount;
        if (newAmount > 0 && newAmount != oldAmount) {
            if (newAmount <= filled128) revert InvalidAmount();
            order.amount = uint128(newAmount);
            finalAmount = newAmount;

            // Amount increase loses time priority (re-queue to tail of price level).
            // Price changes already re-queue above, so only do this if price didn't change.
            if (newAmount > oldAmount && (newPrice == 0 || newPrice == oldPrice)) {
                _removeOrderFromPriceLevel(side, currentPrice, orderId);
                _addOrderToPriceLevel(side, currentPrice, orderId);
            }
        }

        // Calculate new locked amount
        uint256 newRemainingAmount;
        unchecked {
            newRemainingAmount = finalAmount - filled128;
        }

        // Prevent unfillable orders where fillCost rounds to 0 (same check as _createOrderForUser)
        if (currentPrice > 0 && (currentPrice * newRemainingAmount) / PRICE_PRECISION == 0) {
            revert DustOrder();
        }

        // Enforce minimum order size on edits — any edit on a sub-minimum order is blocked
        // (the order can still sit and get filled, but cannot be moved to a new price level)
        if (minOrderSize > 0 && newRemainingAmount < minOrderSize) {
            revert OrderTooSmall();
        }
        if (minOrderValue > 0 && (currentPrice * newRemainingAmount) / PRICE_PRECISION < minOrderValue) {
            revert OrderTooSmall();
        }

        uint256 newLocked;
        if (side == Side.Buy) {
            newLocked = (currentPrice * newRemainingAmount) / PRICE_PRECISION;
        } else {
            newLocked = newRemainingAmount;
        }

        // Update tracked locked amount and adjust vault
        order.locked = newLocked;
        if (newLocked != oldLocked) {
            address tokenToAdjust = side == Side.Buy ? address(quoteToken) : address(baseToken);

            if (newLocked > oldLocked) {
                unchecked {
                    vault.lock(user, tokenToAdjust, newLocked - oldLocked);
                }
            } else {
                unchecked {
                    vault.unlock(user, tokenToAdjust, oldLocked - newLocked);
                }
            }
        }

        emit OrderEdited(orderId, oldPrice, currentPrice, oldAmount, finalAmount);
    }

    function _cancelOrder(Order storage order) internal {
        order.active = false;

        // Cache storage reads
        uint128 amount = order.amount;
        uint128 filled = order.filled;
        uint128 price = order.price;
        Side side = order.side;
        uint64 id = order.id;
        address owner = order.owner;
        uint32 userOrdersIdx = order.userOrdersIndex;

        uint256 remainingAmount;
        unchecked {
            remainingAmount = amount - filled;
        }

        // Use tracked locked amount (avoids rounding drift from partial fills)
        // Skip vault.unlock if market is delisted (admin handles via emergencyUnlockBatch)
        uint256 orderLocked = order.locked;
        if (orderLocked > 0 && vault.authorizedMarkets(address(this))) {
            if (side == Side.Buy) {
                vault.unlock(owner, address(quoteToken), orderLocked);
            } else {
                vault.unlock(owner, address(baseToken), orderLocked);
            }
        }

        _removeOrderFromPriceLevel(side, price, id);
        _removeOrderFromUserOrders(owner, id, userOrdersIdx);

        emit OrderCancelled(id);
    }

    function _executeFill(Order storage order, address taker, uint256 fillAmount, uint256 cost, Side takerSide)
        internal
        returns (uint256 takerFeeAmount)
    {
        // Cache storage reads
        address orderOwner = order.owner;
        uint128 orderAmount = order.amount;
        uint64 orderId = order.id;
        uint128 orderPrice = order.price;
        uint32 userOrdersIdx = order.userOrdersIndex;
        Side orderSide = order.side;

        uint128 newFilled;
        unchecked {
            newFilled = order.filled + uint128(fillAmount);
        }
        order.filled = newFilled;

        bool fullyFilled = newFilled >= orderAmount;
        if (fullyFilled) {
            order.active = false;
            // Remove from userOrders and price level when fully filled
            _removeOrderFromUserOrders(orderOwner, orderId, userOrdersIdx);
            _removeOrderFromPriceLevel(orderSide, orderPrice, orderId);
        }
        // Auto-cancel orders whose remaining fell below minOrderSize or minOrderValue after partial fill.
        // Prevents gas-griefing DoS via accumulated dust orders clogging a price level.
        else if (minOrderSize > 0 || minOrderValue > 0) {
            uint256 postFillRemaining;
            unchecked {
                postFillRemaining = orderAmount - newFilled;
            }
            bool tooSmall = false;
            if (minOrderSize > 0 && postFillRemaining < minOrderSize) tooSmall = true;
            if (minOrderValue > 0 && (orderPrice * postFillRemaining) / PRICE_PRECISION < minOrderValue) tooSmall = true;
            if (tooSmall) {
                fullyFilled = true;
                order.active = false;
                _removeOrderFromUserOrders(orderOwner, orderId, userOrdersIdx);
                _removeOrderFromPriceLevel(orderSide, orderPrice, orderId);
                emit OrderCancelled(orderId);
            }
        }

        // Calculate fees from taker's received amount (Binance-style)
        // Buy: taker receives base (fillAmount), Sell: taker receives quote (cost)
        int256 _makerFee = makerFee;
        uint256 _takerFee = takerFee;
        uint256 feeBase = takerSide == Side.Buy ? fillAmount : cost;
        int256 makerFeeAmount = (int256(feeBase) * _makerFee) / int256(FEE_PRECISION);
        takerFeeAmount = (feeBase * _takerFee) / FEE_PRECISION;

        // Settle trade via vault
        // The vault handles: unlock maker's locked funds, transfer tokens, collect fees
        if (takerSide == Side.Buy) {
            // Taker buys base (pays quote), Maker sells base (gives base, receives quote)
            vault.settleTrade(
                orderOwner, // maker
                taker, // taker
                address(baseToken), // makerGivesToken
                address(quoteToken), // takerGivesToken
                fillAmount, // makerGivesAmount (base tokens)
                cost, // takerGivesAmount (quote tokens before fees)
                makerFeeAmount, // makerFee (can be negative for rebate)
                takerFeeAmount // takerFee
            );
        } else {
            // Taker sells base (gives base), Maker buys base (gives quote, receives base)
            vault.settleTrade(
                orderOwner, // maker
                taker, // taker
                address(quoteToken), // makerGivesToken (locked quote)
                address(baseToken), // takerGivesToken
                cost, // makerGivesAmount (quote tokens)
                fillAmount, // takerGivesAmount (base tokens)
                makerFeeAmount, // makerFee (can be negative for rebate)
                takerFeeAmount // takerFee
            );
        }

        // Update tracked locked amount
        if (orderSide == Side.Buy) {
            unchecked { order.locked -= cost; }
        } else {
            unchecked { order.locked -= fillAmount; }
        }

        // Unlock rounding dust on full fill (buy-side only; sell-side is exact)
        if (fullyFilled && order.locked > 0) {
            vault.unlock(orderOwner, orderSide == Side.Buy ? address(quoteToken) : address(baseToken), order.locked);
            order.locked = 0;
        }

        uint256 remainingAmount;
        unchecked {
            remainingAmount = orderAmount - newFilled;
        }
        emit OrderFilled(
            orderId, taker, fillAmount, remainingAmount, orderPrice, takerSide, int256(takerFeeAmount), makerFeeAmount
        );
    }

    function _addOrderToPriceLevel(Side side, uint256 price, uint256 orderId) internal {
        uint64 oid = uint64(orderId);
        uint64 tail = priceLevelTail[side][price];

        if (tail == 0) {
            // Empty list: set both head and tail, insert price level
            priceLevelHead[side][price] = oid;
            priceLevelTail[side][price] = oid;
            _insertPriceLevel(side, price);
        } else {
            // Append to tail
            orders[tail].nextInLevel = oid;
            orders[orderId].prevInLevel = tail;
            priceLevelTail[side][price] = oid;
        }
    }

    function _removeOrderFromPriceLevel(Side side, uint256 price, uint256 orderId) internal {
        Order storage order = orders[orderId];
        uint64 prev = order.prevInLevel;
        uint64 next = order.nextInLevel;

        // Update prev's next pointer (or head if this was the head)
        if (prev == 0) {
            priceLevelHead[side][price] = next;
        } else {
            orders[prev].nextInLevel = next;
        }

        // Update next's prev pointer (or tail if this was the tail)
        if (next == 0) {
            priceLevelTail[side][price] = prev;
        } else {
            orders[next].prevInLevel = prev;
        }

        // Clear order's pointers
        order.nextInLevel = 0;
        order.prevInLevel = 0;

        // If list is now empty, remove the price level
        if (priceLevelHead[side][price] == 0) {
            _removePriceLevel(side, price);
        }
    }

    function _removeOrderFromUserOrders(address user, uint256 orderId, uint32 index) internal {
        uint256[] storage orderIds = userOrders[user];
        uint256 len = orderIds.length;
        if (len == 0) return;

        // O(1) removal using stored index
        if (index < len && orderIds[index] == orderId) {
            unchecked {
                uint256 lastIdx = len - 1;
                if (index != lastIdx) {
                    uint256 lastOrderId = orderIds[lastIdx];
                    orderIds[index] = lastOrderId;
                    orders[lastOrderId].userOrdersIndex = index;
                }
            }
            orderIds.pop();
        } else {
            // Fallback to linear search if index is stale (shouldn't happen)
            unchecked {
                for (uint256 i = 0; i < len; i++) {
                    if (orderIds[i] == orderId) {
                        uint256 lastIdx = len - 1;
                        if (i != lastIdx) {
                            uint256 lastOrderId = orderIds[lastIdx];
                            orderIds[i] = lastOrderId;
                            orders[lastOrderId].userOrdersIndex = uint32(i);
                        }
                        orderIds.pop();
                        break;
                    }
                }
            }
        }
    }

    /// @dev Insert a new price into the sorted doubly-linked list.
    /// Walk from the end nearest the spread (sell: lowest, buy: highest) so typical
    /// insertions near the best price are O(1). Worst case O(N) SLOADs but O(1) SSTOREs.
    function _insertPriceLevel(Side side, uint256 price) internal {
        unchecked { priceLevelCount[side]++; }

        uint256 lowest = lowestPriceLevel[side];
        if (lowest == 0) {
            // Empty list
            lowestPriceLevel[side] = price;
            highestPriceLevel[side] = price;
            return;
        }

        if (price < lowest) {
            // New lowest
            nextPriceLevel[side][price] = lowest;
            prevPriceLevel[side][lowest] = price;
            lowestPriceLevel[side] = price;
            return;
        }

        uint256 highest = highestPriceLevel[side];
        if (price > highest) {
            // New highest
            prevPriceLevel[side][price] = highest;
            nextPriceLevel[side][highest] = price;
            highestPriceLevel[side] = price;
            return;
        }

        // Insert in sorted position. Walk from the end nearest the spread
        // (best price) to prevent cheap DoS attacks at the tail of the orderbook.
        // For Buy orders, cheap levels can be created near price 0. We walk from highest.
        // For Sell orders, cheap levels can be created near infinity. We walk from lowest.
        if (side == Side.Buy) {
            uint256 current = highest;
            while (prevPriceLevel[side][current] > price) {
                current = prevPriceLevel[side][current];
            }
            // Insert between current.prev and current
            uint256 prev = prevPriceLevel[side][current];
            prevPriceLevel[side][current] = price;
            nextPriceLevel[side][price] = current;
            prevPriceLevel[side][price] = prev;
            nextPriceLevel[side][prev] = price;
        } else {
            uint256 current = lowest;
            while (nextPriceLevel[side][current] < price) {
                current = nextPriceLevel[side][current];
            }
            // Insert between current and current.next
            uint256 next = nextPriceLevel[side][current];
            nextPriceLevel[side][current] = price;
            prevPriceLevel[side][price] = current;
            nextPriceLevel[side][price] = next;
            prevPriceLevel[side][next] = price;
        }
    }

    /// @dev Remove a price from the doubly-linked list. O(1) — no searching, shifting, or bubbling.
    function _removePriceLevel(Side side, uint256 price) internal {
        uint256 prev = prevPriceLevel[side][price];
        uint256 next = nextPriceLevel[side][price];

        if (prev != 0) {
            nextPriceLevel[side][prev] = next;
        } else {
            lowestPriceLevel[side] = next;
        }

        if (next != 0) {
            prevPriceLevel[side][next] = prev;
        } else {
            highestPriceLevel[side] = prev;
        }

        delete nextPriceLevel[side][price];
        delete prevPriceLevel[side][price];

        unchecked { priceLevelCount[side]--; }
    }

}
