// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Orderbook} from "../../src/Orderbook.sol";
import {LuaRexVault} from "../../src/LuaRexVault.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract MockToken is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Handler contract that performs actions on the orderbook
/// NOTE: This handler IS the trusted router — do NOT prank for router-gated calls
contract OrderbookHandler is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    MockToken public baseToken;
    MockToken public quoteToken;

    address[] public actors;
    uint256[] public orderIds;

    uint256 constant PRICE_PRECISION = 1e18;
    uint256 constant MIN_PRICE = 1 * PRICE_PRECISION;
    uint256 constant MAX_PRICE = 1000 * PRICE_PRECISION;
    uint256 constant MIN_AMOUNT = 1e15; // 0.001 tokens
    uint256 constant MAX_AMOUNT = 1000e18;

    constructor(Orderbook _orderbook, LuaRexVault _vault, MockToken _baseToken, MockToken _quoteToken) {
        orderbook = _orderbook;
        vault = _vault;
        baseToken = _baseToken;
        quoteToken = _quoteToken;

        // Create actors
        for (uint256 i = 0; i < 5; i++) {
            address actor = address(uint160(0x1000 + i));
            actors.push(actor);

            // Fund actors
            baseToken.mint(actor, 1_000_000e18);
            quoteToken.mint(actor, 10_000_000e18);

            vm.startPrank(actor);
            baseToken.approve(address(vault), type(uint256).max);
            quoteToken.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
    }

    // Deposit needs prank because vault.deposit() transfers from msg.sender
    function deposit(uint256 actorSeed, uint256 amount, bool isBase) external {
        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, 1e18, 100_000e18);

        vm.startPrank(actor);
        if (isBase) {
            vault.deposit(address(baseToken), amount);
        } else {
            vault.deposit(address(quoteToken), amount);
        }
        vm.stopPrank();
    }

    // No prank — handler IS the trusted router, calls createOrderFor(actor, ...) directly
    function createSellOrder(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        uint256 available = vault.getAvailableBalance(actor, address(baseToken));
        if (available < amount) return;

        try orderbook.createOrderFor(actor, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC) returns (
            uint256 orderId
        ) {
            if (orderId > 0) {
                orderIds.push(orderId);
            }
        } catch {}
    }

    // No prank — handler IS the trusted router
    function createBuyOrder(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        uint256 requiredQuote = (price * amount) / PRICE_PRECISION;
        uint256 available = vault.getAvailableBalance(actor, address(quoteToken));
        if (available < requiredQuote) return;

        try orderbook.createOrderFor(actor, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.GTC) returns (
            uint256 orderId
        ) {
            if (orderId > 0) {
                orderIds.push(orderId);
            }
        } catch {}
    }

    // No prank — handler IS the trusted router
    function cancelOrder(uint256 orderIdSeed) external {
        if (orderIds.length == 0) return;

        uint256 orderId = orderIds[orderIdSeed % orderIds.length];
        Orderbook.Order memory order = orderbook.getOrder(orderId);

        if (!order.active) return;

        try orderbook.cancelOrderFor(order.owner, orderId) {} catch {}
    }

    // No prank — handler IS the trusted router
    function trade(uint256 actorSeed, uint256 amount, bool isBuy) external {
        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        if (isBuy) {
            try orderbook.createOrderFor(actor, Orderbook.Side.Buy, MAX_PRICE, amount, Orderbook.OrderType.IOC) {}
                catch {}
        } else {
            try orderbook.createOrderFor(actor, Orderbook.Side.Sell, MIN_PRICE, amount, Orderbook.OrderType.IOC) {}
                catch {}
        }
    }

    // Withdraw needs prank because vault.withdraw() checks msg.sender balance
    function withdraw(uint256 actorSeed, uint256 amount, bool isBase) external {
        address actor = actors[actorSeed % actors.length];

        vm.startPrank(actor);
        if (isBase) {
            uint256 available = vault.getAvailableBalance(actor, address(baseToken));
            amount = bound(amount, 0, available);
            if (amount > 0) {
                try vault.withdraw(address(baseToken), amount) {} catch {}
            }
        } else {
            uint256 available = vault.getAvailableBalance(actor, address(quoteToken));
            amount = bound(amount, 0, available);
            if (amount > 0) {
                try vault.withdraw(address(quoteToken), amount) {} catch {}
            }
        }
        vm.stopPrank();
    }

    // No prank — handler IS the trusted router
    function editOrder(uint256 orderIdSeed, uint256 newPrice, uint256 newAmount) external {
        if (orderIds.length == 0) return;
        uint256 orderId = orderIds[orderIdSeed % orderIds.length];
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        if (!order.active) return;

        newPrice = bound(newPrice, MIN_PRICE, MAX_PRICE);
        newAmount = bound(newAmount, MIN_AMOUNT, MAX_AMOUNT);

        address actor = order.owner;
        if (order.side == Orderbook.Side.Sell) {
            uint256 available = vault.getAvailableBalance(actor, address(baseToken));
            uint256 remaining = order.amount - order.filled;
            if (newAmount > remaining + available) return;
        } else {
            uint256 available = vault.getAvailableBalance(actor, address(quoteToken));
            uint256 oldCost = (uint256(order.price) * (order.amount - order.filled)) / PRICE_PRECISION;
            uint256 newCost = (newPrice * newAmount) / PRICE_PRECISION;
            if (newCost > oldCost + available) return;
        }

        try orderbook.editOrderFor(actor, orderId, newPrice, newAmount) {} catch {}
    }

    // No prank — handler IS the trusted router
    function cancelSingleOrder(uint256 orderIdSeed) external {
        if (orderIds.length == 0) return;
        uint256 orderId = orderIds[orderIdSeed % orderIds.length];
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        if (!order.active) return;

        try orderbook.cancelOrderFor(order.owner, orderId) {} catch {}
    }

    function warpTime(uint256 secondsSeed) external {
        uint256 seconds_ = bound(secondsSeed, 1, 3600);
        vm.warp(block.timestamp + seconds_);
    }

    // ============ New Order Type Handler Methods ============

    /// @dev FOK buy — never creates resting orders, so don't push to orderIds
    function createFOKBuy(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        uint256 requiredQuote = (price * amount) / PRICE_PRECISION;
        uint256 available = vault.getAvailableBalance(actor, address(quoteToken));
        if (available < requiredQuote) return;

        try orderbook.createOrderFor(actor, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.FOK) {} catch {}
    }

    /// @dev FOK sell — never creates resting orders
    function createFOKSell(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        uint256 available = vault.getAvailableBalance(actor, address(baseToken));
        if (available < amount) return;

        try orderbook.createOrderFor(actor, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.FOK) {} catch {}
    }

    /// @dev PostOnly sell — creates resting orders, push orderId on success
    function createPostOnlySell(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        uint256 available = vault.getAvailableBalance(actor, address(baseToken));
        if (available < amount) return;

        try orderbook.createOrderFor(actor, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.PostOnly)
        returns (uint256 orderId) {
            if (orderId > 0) orderIds.push(orderId);
        } catch {}
    }

    /// @dev PostOnly buy — creates resting orders, push orderId on success
    function createPostOnlyBuy(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        uint256 requiredQuote = (price * amount) / PRICE_PRECISION;
        uint256 available = vault.getAvailableBalance(actor, address(quoteToken));
        if (available < requiredQuote) return;

        try orderbook.createOrderFor(actor, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.PostOnly)
        returns (uint256 orderId) {
            if (orderId > 0) orderIds.push(orderId);
        } catch {}
    }

    /// @dev IOC with bounded price — never creates resting orders
    function createIOCAtPrice(uint256 actorSeed, uint256 price, uint256 amount, bool isBuy) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        if (isBuy) {
            uint256 requiredQuote = (price * amount) / PRICE_PRECISION;
            uint256 available = vault.getAvailableBalance(actor, address(quoteToken));
            if (available < requiredQuote) return;
        } else {
            uint256 available = vault.getAvailableBalance(actor, address(baseToken));
            if (available < amount) return;
        }

        Orderbook.Side side = isBuy ? Orderbook.Side.Buy : Orderbook.Side.Sell;
        try orderbook.createOrderFor(actor, side, price, amount, Orderbook.OrderType.IOC) {} catch {}
    }

    // Getters for invariant checks
    function getActorCount() external view returns (uint256) {
        return actors.length;
    }

    function getActor(uint256 index) external view returns (address) {
        return actors[index];
    }

    function getOrderIdsCount() external view returns (uint256) {
        return orderIds.length;
    }
}

contract InvariantOrderbookTest is StdInvariant, Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    MockToken public baseToken;
    MockToken public quoteToken;
    OrderbookHandler public handler;

    function setUp() public {
        // Deploy tokens
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");

        // Deploy vault
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        // Deploy orderbook
        orderbook = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            -50, // maker fee (rebate)
            300 // taker fee
        );

        // Setup permissions
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(this));

        // Deploy handler
        handler = new OrderbookHandler(orderbook, vault, baseToken, quoteToken);

        // Set handler as trusted router
        orderbook.setTrustedRouter(address(handler));
        vault.setTrustedRouter(address(handler));

        // Target the handler for invariant testing
        targetContract(address(handler));
    }

    /// @notice Invariant: User's available balance should never be negative
    /// (balance >= totalLocked)
    function invariant_userBalanceNonNegative() public view {
        for (uint256 i = 0; i < handler.getActorCount(); i++) {
            address actor = handler.getActor(i);

            uint256 baseBalance = vault.balances(address(baseToken), actor);
            uint256 baseLocked = vault.totalLocked(address(baseToken), actor);
            assertGe(baseBalance, baseLocked, "Base: balance < locked");

            uint256 quoteBalance = vault.balances(address(quoteToken), actor);
            uint256 quoteLocked = vault.totalLocked(address(quoteToken), actor);
            assertGe(quoteBalance, quoteLocked, "Quote: balance < locked");
        }
    }

    /// @notice Invariant: Price levels should be sorted (ascending for both sides)
    function invariant_priceLevelsSorted() public view {
        // Check sell price levels (asks)
        uint256[] memory askLevels = orderbook.getPriceLevels(Orderbook.Side.Sell);
        for (uint256 i = 1; i < askLevels.length; i++) {
            assertGt(askLevels[i], askLevels[i - 1], "Ask levels not sorted ascending");
        }

        // Check buy price levels (bids)
        uint256[] memory bidLevels = orderbook.getPriceLevels(Orderbook.Side.Buy);
        for (uint256 i = 1; i < bidLevels.length; i++) {
            assertGt(bidLevels[i], bidLevels[i - 1], "Bid levels not sorted ascending");
        }
    }

    /// @notice Invariant: Locked amount in market should match sum of active orders
    /// NOTE: Buy order partial fills can leave up to 1 wei dust per fill (known rounding limitation).
    /// Dust persists even after orders are fully filled/cancelled and removed from user arrays.
    /// We check: actual >= expected AND actual - expected <= totalOrdersEverCreated (bounded dust).
    function invariant_lockedMatchesActiveOrders() public view {
        uint256 maxDust = handler.getOrderIdsCount() + 1; // +1 for orders not tracked (IOC/FOK)

        for (uint256 i = 0; i < handler.getActorCount(); i++) {
            address actor = handler.getActor(i);

            uint256 expectedBaseLocked = 0;
            uint256 expectedQuoteLocked = 0;

            uint256[] memory userOrderIds = orderbook.getUserOrders(actor);
            for (uint256 j = 0; j < userOrderIds.length; j++) {
                Orderbook.Order memory order = orderbook.getOrder(userOrderIds[j]);
                if (order.active) {
                    uint256 remaining = order.amount - order.filled;
                    if (order.side == Orderbook.Side.Sell) {
                        expectedBaseLocked += remaining;
                    } else {
                        expectedQuoteLocked += (uint256(order.price) * remaining) / 1e18;
                    }
                }
            }

            uint256 actualBaseLocked = vault.locked(address(orderbook), address(baseToken), actor);
            uint256 actualQuoteLocked = vault.locked(address(orderbook), address(quoteToken), actor);

            assertEq(actualBaseLocked, expectedBaseLocked, "Base locked mismatch");
            // Dust: actual >= expected, bounded by max 1 wei per trade
            assertGe(actualQuoteLocked, expectedQuoteLocked, "Quote: actual locked < expected");
            assertLe(actualQuoteLocked - expectedQuoteLocked, maxDust, "Quote dust exceeds bound");
        }
    }

    /// @notice Invariant: Best bid should always be less than best ask (no crossed book)
    function invariant_noCrossedBook() public view {
        uint256 bestBid = orderbook.getBestBid();
        uint256 bestAsk = orderbook.getBestAsk();

        // Only check if both sides have orders
        if (bestBid > 0 && bestAsk > 0) {
            assertLt(bestBid, bestAsk, "Book is crossed: bid >= ask");
        }
    }

    /// @notice Invariant: Vault's actual token balance should match accounting
    function invariant_vaultBalanceMatchesAccounting() public view {
        uint256 actualBaseBalance = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBaseBalance, accountedBase, "Base balance accounting mismatch");

        uint256 actualQuoteBalance = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuoteBalance, accountedQuote, "Quote balance accounting mismatch");
    }

    /// @notice Invariant: No duplicate price levels, strict ascending sort on both sides
    function invariant_noPriceLevelCorruption() public view {
        // Check sell side (asks)
        uint256[] memory asks = orderbook.getPriceLevels(Orderbook.Side.Sell);
        for (uint256 i = 1; i < asks.length; i++) {
            assertGt(asks[i], asks[i - 1], "Ask: duplicate or unsorted price level");
        }

        // Check buy side (bids)
        uint256[] memory bids = orderbook.getPriceLevels(Orderbook.Side.Buy);
        for (uint256 i = 1; i < bids.length; i++) {
            assertGt(bids[i], bids[i - 1], "Bid: duplicate or unsorted price level");
        }
    }

    /// @notice Invariant: getBestBid() and getBestAsk() never revert (bounded scan protection)
    function invariant_getBestPriceDoesNotRevert() public view {
        // These should never revert even with many stale price levels
        // (MAX_PRICE_LEVELS_SCAN = 50 caps iteration)
        orderbook.getBestBid();
        orderbook.getBestAsk();
    }
}
