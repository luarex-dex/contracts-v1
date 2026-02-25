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

/// @dev Handler that IS the trusted router — no prank needed for router-gated calls.
/// Exercises all order lifecycle operations to stress-test the linked list data structure.
contract LinkedListHandler is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    MockToken public baseToken;
    MockToken public quoteToken;

    address[] public actors;
    uint256[] public orderIds;

    uint256 constant PRICE_PRECISION = 1e18;
    uint256 constant MIN_PRICE = 1 * PRICE_PRECISION;
    uint256 constant MAX_PRICE = 500 * PRICE_PRECISION;
    uint256 constant MIN_AMOUNT = 1e15;
    uint256 constant MAX_AMOUNT = 1000e18;

    constructor(Orderbook _orderbook, LuaRexVault _vault, MockToken _baseToken, MockToken _quoteToken) {
        orderbook = _orderbook;
        vault = _vault;
        baseToken = _baseToken;
        quoteToken = _quoteToken;

        for (uint256 i = 0; i < 5; i++) {
            address actor = address(uint160(0x3000 + i));
            actors.push(actor);

            baseToken.mint(actor, 1_000_000e18);
            quoteToken.mint(actor, 10_000_000e18);

            vm.startPrank(actor);
            baseToken.approve(address(vault), type(uint256).max);
            quoteToken.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
    }

    // ============ Handler Actions ============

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

    function createGTCBuy(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        uint256 requiredQuote = (price * amount) / PRICE_PRECISION;
        uint256 available = vault.getAvailableBalance(actor, address(quoteToken));
        if (available < requiredQuote) return;

        try orderbook.createOrderFor(actor, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.GTC) returns (
            uint256 orderId
        ) {
            if (orderId > 0) orderIds.push(orderId);
        } catch {}
    }

    function createGTCSell(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        uint256 available = vault.getAvailableBalance(actor, address(baseToken));
        if (available < amount) return;

        try orderbook.createOrderFor(actor, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC) returns (
            uint256 orderId
        ) {
            if (orderId > 0) orderIds.push(orderId);
        } catch {}
    }

    function createIOCBuy(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        uint256 requiredQuote = (price * amount) / PRICE_PRECISION;
        uint256 available = vault.getAvailableBalance(actor, address(quoteToken));
        if (available < requiredQuote) return;

        try orderbook.createOrderFor(actor, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC) {} catch {}
    }

    function createIOCSell(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        uint256 available = vault.getAvailableBalance(actor, address(baseToken));
        if (available < amount) return;

        try orderbook.createOrderFor(actor, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.IOC) {} catch {}
    }

    function createPostOnlyBuy(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        uint256 requiredQuote = (price * amount) / PRICE_PRECISION;
        uint256 available = vault.getAvailableBalance(actor, address(quoteToken));
        if (available < requiredQuote) return;

        try orderbook.createOrderFor(actor, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.PostOnly) returns (
            uint256 orderId
        ) {
            if (orderId > 0) orderIds.push(orderId);
        } catch {}
    }

    function createPostOnlySell(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        uint256 available = vault.getAvailableBalance(actor, address(baseToken));
        if (available < amount) return;

        try orderbook.createOrderFor(actor, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.PostOnly) returns (
            uint256 orderId
        ) {
            if (orderId > 0) orderIds.push(orderId);
        } catch {}
    }

    function cancelOrder(uint256 orderIdSeed) external {
        if (orderIds.length == 0) return;

        uint256 orderId = orderIds[orderIdSeed % orderIds.length];
        Orderbook.Order memory order = orderbook.getOrder(orderId);

        if (!order.active) return;

        try orderbook.cancelOrderFor(order.owner, orderId) {} catch {}
    }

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

    function marketBuyFor(uint256 actorSeed, uint256 maxQuoteSpend) external {
        address actor = actors[actorSeed % actors.length];
        maxQuoteSpend = bound(maxQuoteSpend, 1e18, 100_000e18);

        uint256 available = vault.getAvailableBalance(actor, address(quoteToken));
        if (available < maxQuoteSpend) return;

        try orderbook.marketBuyFor(actor, maxQuoteSpend) {} catch {}
    }

    // ============ View Helpers ============

    function getActorCount() external view returns (uint256) {
        return actors.length;
    }

    function getActor(uint256 index) external view returns (address) {
        return actors[index];
    }

    function getOrderIdsCount() external view returns (uint256) {
        return orderIds.length;
    }

    function getOrderId(uint256 index) external view returns (uint256) {
        return orderIds[index];
    }
}

contract InvariantLinkedListTest is StdInvariant, Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    MockToken public baseToken;
    MockToken public quoteToken;
    LinkedListHandler public handler;

    function setUp() public {
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");

        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        orderbook = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            -50, // maker fee (rebate)
            300 // taker fee
        );

        vault.authorizeMarket(address(orderbook));

        handler = new LinkedListHandler(orderbook, vault, baseToken, quoteToken);

        orderbook.setTrustedRouter(address(handler));
        vault.setTrustedRouter(address(handler));

        targetContract(address(handler));
    }

    /// @notice Invariant 1: Doubly-linked list structural integrity.
    /// For every price level, the forward chain (nextInLevel) and backward chain (prevInLevel)
    /// are consistent: head.prev==0, tail.next==0, and adjacent pointers agree.
    function invariant_linkedListStructuralIntegrity() public view {
        Orderbook.Side[2] memory sides = [Orderbook.Side.Buy, Orderbook.Side.Sell];

        for (uint256 s = 0; s < 2; s++) {
            uint256[] memory prices = orderbook.getPriceLevels(sides[s]);

            for (uint256 p = 0; p < prices.length; p++) {
                uint256[] memory idsAtPrice = orderbook.getOrdersAtPrice(sides[s], prices[p]);
                uint256 count = idsAtPrice.length;
                if (count == 0) continue;

                // Head must have prevInLevel == 0
                Orderbook.Order memory head = orderbook.getOrder(idsAtPrice[0]);
                assertEq(head.prevInLevel, 0, "LL: head has non-zero prev");

                // Tail must have nextInLevel == 0
                Orderbook.Order memory tail = orderbook.getOrder(idsAtPrice[count - 1]);
                assertEq(tail.nextInLevel, 0, "LL: tail has non-zero next");

                // Adjacent pairs: forward and backward pointers must agree
                for (uint256 i = 0; i + 1 < count; i++) {
                    Orderbook.Order memory curr = orderbook.getOrder(idsAtPrice[i]);
                    Orderbook.Order memory next = orderbook.getOrder(idsAtPrice[i + 1]);

                    assertEq(curr.nextInLevel, next.id, "LL: forward pointer mismatch");
                    assertEq(next.prevInLevel, curr.id, "LL: backward pointer mismatch");
                }
            }
        }
    }

    /// @notice Invariant 2: Every order reachable from a price level's linked list is active,
    /// has the correct price and side, and its id matches the lookup key.
    function invariant_linkedListOrdersActiveAndCorrectPriceSide() public view {
        Orderbook.Side[2] memory sides = [Orderbook.Side.Buy, Orderbook.Side.Sell];

        for (uint256 s = 0; s < 2; s++) {
            uint256[] memory prices = orderbook.getPriceLevels(sides[s]);

            for (uint256 p = 0; p < prices.length; p++) {
                uint256[] memory idsAtPrice = orderbook.getOrdersAtPrice(sides[s], prices[p]);

                for (uint256 i = 0; i < idsAtPrice.length; i++) {
                    Orderbook.Order memory order = orderbook.getOrder(idsAtPrice[i]);

                    assertTrue(order.active, "LL: inactive order in price level");
                    assertEq(uint256(order.price), prices[p], "LL: order price mismatch");
                    assertEq(uint8(order.side), uint8(sides[s]), "LL: order side mismatch");
                    assertEq(uint256(order.id), idsAtPrice[i], "LL: order id mismatch");
                }
            }
        }
    }

    /// @notice Invariant 3: Every price in getPriceLevels has at least one order.
    /// No stale empty price levels should exist.
    function invariant_priceLevelsNonEmpty() public view {
        Orderbook.Side[2] memory sides = [Orderbook.Side.Buy, Orderbook.Side.Sell];

        for (uint256 s = 0; s < 2; s++) {
            uint256[] memory prices = orderbook.getPriceLevels(sides[s]);

            for (uint256 p = 0; p < prices.length; p++) {
                uint256[] memory idsAtPrice = orderbook.getOrdersAtPrice(sides[s], prices[p]);
                assertGt(idsAtPrice.length, 0, "Empty price level in priceLevels array");
            }
        }
    }

    /// @notice Invariant 4: For each actor, every orderId in getUserOrders() has correct
    /// owner, correct userOrdersIndex, and is active.
    function invariant_userOrdersOwnershipConsistency() public view {
        for (uint256 i = 0; i < handler.getActorCount(); i++) {
            address actor = handler.getActor(i);
            uint256[] memory userOids = orderbook.getUserOrders(actor);

            for (uint256 j = 0; j < userOids.length; j++) {
                Orderbook.Order memory order = orderbook.getOrder(userOids[j]);

                assertEq(order.owner, actor, "UserOrders: owner mismatch");
                assertEq(uint256(order.userOrdersIndex), j, "UserOrders: index mismatch");
                assertTrue(order.active, "UserOrders: inactive order in user array");
            }
        }
    }

    /// @notice Invariant 5: No duplicate order IDs in any user's getUserOrders() array.
    /// Catches swap-and-pop bugs in _removeOrderFromUserOrders.
    function invariant_userOrdersNoDuplicates() public view {
        for (uint256 i = 0; i < handler.getActorCount(); i++) {
            address actor = handler.getActor(i);
            uint256[] memory userOids = orderbook.getUserOrders(actor);

            for (uint256 j = 0; j < userOids.length; j++) {
                for (uint256 k = j + 1; k < userOids.length; k++) {
                    assertTrue(userOids[j] != userOids[k], "UserOrders: duplicate orderId");
                }
            }
        }
    }

    /// @notice Invariant 6: Every active order in a price level's linked list is present
    /// in its owner's getUserOrders(). Catches orders orphaned from user tracking.
    function invariant_activeOrdersReachableFromUserOrders() public view {
        Orderbook.Side[2] memory sides = [Orderbook.Side.Buy, Orderbook.Side.Sell];

        for (uint256 s = 0; s < 2; s++) {
            uint256[] memory prices = orderbook.getPriceLevels(sides[s]);

            for (uint256 p = 0; p < prices.length; p++) {
                uint256[] memory idsAtPrice = orderbook.getOrdersAtPrice(sides[s], prices[p]);

                for (uint256 i = 0; i < idsAtPrice.length; i++) {
                    Orderbook.Order memory order = orderbook.getOrder(idsAtPrice[i]);
                    if (!order.active) continue;

                    uint256[] memory userOids = orderbook.getUserOrders(order.owner);
                    bool found = false;
                    for (uint256 j = 0; j < userOids.length; j++) {
                        if (userOids[j] == idsAtPrice[i]) {
                            found = true;
                            break;
                        }
                    }
                    assertTrue(found, "Active order not in owner's userOrders");
                }
            }
        }
    }

    /// @notice Invariant 7: Inactive tracked orders have cleared linked list pointers
    /// and do not appear in their owner's getUserOrders().
    function invariant_inactiveOrdersNotInListOrUserOrders() public view {
        for (uint256 i = 0; i < handler.getOrderIdsCount(); i++) {
            uint256 orderId = handler.getOrderId(i);
            Orderbook.Order memory order = orderbook.getOrder(orderId);

            if (order.active) continue;

            // Linked list pointers must be cleared after removal
            assertEq(order.nextInLevel, 0, "Inactive: non-zero nextInLevel");
            assertEq(order.prevInLevel, 0, "Inactive: non-zero prevInLevel");

            // Must not appear in owner's userOrders
            if (order.owner != address(0)) {
                uint256[] memory userOids = orderbook.getUserOrders(order.owner);
                for (uint256 j = 0; j < userOids.length; j++) {
                    assertTrue(userOids[j] != orderId, "Inactive order still in userOrders");
                }
            }
        }
    }

    /// @notice Invariant 8: All orderIds in getUserOrders() are within valid range
    /// (0 < orderId < nextOrderId) and the stored order.id matches the key.
    function invariant_orderIdsBelowNextOrderId() public view {
        uint256 nextId = orderbook.nextOrderId();

        for (uint256 i = 0; i < handler.getActorCount(); i++) {
            address actor = handler.getActor(i);
            uint256[] memory userOids = orderbook.getUserOrders(actor);

            for (uint256 j = 0; j < userOids.length; j++) {
                uint256 oid = userOids[j];
                assertGt(oid, 0, "Order ID is 0");
                assertLt(oid, nextId, "Order ID >= nextOrderId");

                Orderbook.Order memory order = orderbook.getOrder(oid);
                assertEq(uint256(order.id), oid, "Order.id != storage key");
            }
        }
    }

    /// @notice Invariant 9: Every active order has valid state: amount > 0, price > 0,
    /// filled < amount, owner != address(0), id > 0.
    function invariant_activeOrdersHaveValidState() public view {
        for (uint256 i = 0; i < handler.getActorCount(); i++) {
            address actor = handler.getActor(i);
            uint256[] memory userOids = orderbook.getUserOrders(actor);

            for (uint256 j = 0; j < userOids.length; j++) {
                Orderbook.Order memory order = orderbook.getOrder(userOids[j]);

                assertTrue(order.active, "Order in userOrders but not active");
                assertGt(order.amount, 0, "Active order: amount == 0");
                assertGt(order.price, 0, "Active order: price == 0");
                assertLt(order.filled, order.amount, "Active order: filled >= amount");
                assertTrue(order.owner != address(0), "Active order: owner is zero");
                assertGt(order.id, 0, "Active order: id == 0");
            }
        }
    }

    /// @notice Invariant 10: Best bid < best ask when both sides have orders (no crossed book).
    function invariant_noCrossedBook() public view {
        uint256 bestBid = orderbook.getBestBid();
        uint256 bestAsk = orderbook.getBestAsk();

        if (bestBid > 0 && bestAsk > 0) {
            assertLt(bestBid, bestAsk, "Book is crossed: bid >= ask");
        }
    }
}
