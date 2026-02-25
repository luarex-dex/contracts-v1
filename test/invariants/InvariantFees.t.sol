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

/// @dev Handler that extends VaultHandler pattern with withdrawFees action.
/// Tracks ghost_totalFeesWithdrawn for fee monotonicity invariant.
/// NOTE: This handler IS the trusted router.
contract FeesHandler is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    MockToken public baseToken;
    MockToken public quoteToken;
    address public vaultOwner;

    address[] public actors;
    uint256[] public orderIds;

    uint256 constant PRICE_PRECISION = 1e18;
    uint256 constant MIN_PRICE = 1 * PRICE_PRECISION;
    uint256 constant MAX_PRICE = 100 * PRICE_PRECISION;
    uint256 constant MIN_AMOUNT = 1e16;
    uint256 constant MAX_AMOUNT = 10_000e18;

    // Ghost variables for invariant checking
    uint256 public ghost_totalBaseFeesWithdrawn;
    uint256 public ghost_totalQuoteFeesWithdrawn;
    uint256 public ghost_tradeCount;

    // Track high watermark of (collectedFees + totalFeesWithdrawn) — must never decrease
    uint256 public ghost_baseFeesHWM;
    uint256 public ghost_quoteFeesHWM;

    constructor(Orderbook _orderbook, LuaRexVault _vault, MockToken _baseToken, MockToken _quoteToken, address _vaultOwner) {
        orderbook = _orderbook;
        vault = _vault;
        baseToken = _baseToken;
        quoteToken = _quoteToken;
        vaultOwner = _vaultOwner;

        for (uint256 i = 0; i < 5; i++) {
            address actor = address(uint160(0x6000 + i));
            actors.push(actor);

            baseToken.mint(actor, 10_000_000e18);
            quoteToken.mint(actor, 10_000_000e18);

            vm.startPrank(actor);
            baseToken.approve(address(vault), type(uint256).max);
            quoteToken.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
    }

    // ============ Standard Actions ============

    function depositBase(uint256 actorSeed, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, 1e18, 100_000e18);
        vm.prank(actor);
        vault.deposit(address(baseToken), amount);
    }

    function depositQuote(uint256 actorSeed, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, 1e18, 100_000e18);
        vm.prank(actor);
        vault.deposit(address(quoteToken), amount);
    }

    function withdrawBase(uint256 actorSeed, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        uint256 available = vault.getAvailableBalance(actor, address(baseToken));
        amount = bound(amount, 0, available);
        if (amount == 0) return;
        vm.prank(actor);
        vault.withdraw(address(baseToken), amount);
    }

    function withdrawQuote(uint256 actorSeed, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        uint256 available = vault.getAvailableBalance(actor, address(quoteToken));
        amount = bound(amount, 0, available);
        if (amount == 0) return;
        vm.prank(actor);
        vault.withdraw(address(quoteToken), amount);
    }

    function createSellOrder(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        uint256 available = vault.getAvailableBalance(actor, address(baseToken));
        if (available < amount) return;

        try orderbook.createOrderFor(actor, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC)
        returns (uint256 orderId) {
            if (orderId > 0) orderIds.push(orderId);
        } catch {}

        // GTC sell orders can match existing buy orders and generate fees
        _updateHWM();
    }

    function createBuyOrder(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        uint256 requiredQuote = (price * amount) / PRICE_PRECISION;
        uint256 available = vault.getAvailableBalance(actor, address(quoteToken));
        if (available < requiredQuote) return;

        try orderbook.createOrderFor(actor, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.GTC)
        returns (uint256 orderId) {
            if (orderId > 0) orderIds.push(orderId);
        } catch {}

        // GTC buy orders can match existing sell orders and generate fees
        _updateHWM();
    }

    function cancelOrder(uint256 orderIdSeed) external {
        if (orderIds.length == 0) return;
        uint256 orderId = orderIds[orderIdSeed % orderIds.length];
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        if (!order.active) return;
        try orderbook.cancelOrderFor(order.owner, orderId) {} catch {}
    }

    function tradeIOC(uint256 actorSeed, uint256 amount, bool isBuy) external {
        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        if (isBuy) {
            try orderbook.createOrderFor(actor, Orderbook.Side.Buy, MAX_PRICE, amount, Orderbook.OrderType.IOC) {
                ghost_tradeCount++;
            } catch {}
        } else {
            try orderbook.createOrderFor(actor, Orderbook.Side.Sell, MIN_PRICE, amount, Orderbook.OrderType.IOC) {
                ghost_tradeCount++;
            } catch {}
        }

        // Update HWM after potential fee collection
        _updateHWM();
    }

    // ============ Fee Withdrawal Action ============

    function withdrawFees(bool isBase) external {
        address token = isBase ? address(baseToken) : address(quoteToken);
        uint256 fees = vault.collectedFees(token);
        if (fees == 0) return;

        address feeTo = makeAddr("feeTo");
        vm.prank(vaultOwner);
        try vault.withdrawFees(token, feeTo) {
            if (isBase) {
                ghost_totalBaseFeesWithdrawn += fees;
            } else {
                ghost_totalQuoteFeesWithdrawn += fees;
            }
        } catch {}

        _updateHWM();
    }

    // ============ Time Warp ============

    function warpTime(uint256 secondsSeed) external {
        uint256 seconds_ = bound(secondsSeed, 1, 3600);
        vm.warp(block.timestamp + seconds_);
    }

    // ============ Helpers ============

    function _updateHWM() internal {
        uint256 currentBase = vault.collectedFees(address(baseToken)) + ghost_totalBaseFeesWithdrawn;
        if (currentBase > ghost_baseFeesHWM) ghost_baseFeesHWM = currentBase;

        uint256 currentQuote = vault.collectedFees(address(quoteToken)) + ghost_totalQuoteFeesWithdrawn;
        if (currentQuote > ghost_quoteFeesHWM) ghost_quoteFeesHWM = currentQuote;
    }

    function getActorCount() external view returns (uint256) {
        return actors.length;
    }

    function getActor(uint256 index) external view returns (address) {
        return actors[index];
    }

    function getOrderIdsLength() external view returns (uint256) {
        return orderIds.length;
    }
}

contract InvariantFeesTest is StdInvariant, Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    MockToken public baseToken;
    MockToken public quoteToken;
    FeesHandler public handler;

    function setUp() public {
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");

        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        orderbook = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            -50,
            300
        );

        vault.authorizeMarket(address(orderbook));

        handler = new FeesHandler(orderbook, vault, baseToken, quoteToken, address(this));
        orderbook.setTrustedRouter(address(handler));
        vault.setTrustedRouter(address(handler));

        targetContract(address(handler));
    }

    /// @notice INVARIANT: (collectedFees + totalFeesWithdrawn) never decreases.
    /// Fees are monotonically non-decreasing: trades add fees, withdrawFees moves fees out but ghost tracks it.
    function invariant_collectedFeesMonotonicallyNonDecreasing() public view {
        uint256 currentBase = vault.collectedFees(address(baseToken)) + handler.ghost_totalBaseFeesWithdrawn();
        assertGe(currentBase, handler.ghost_baseFeesHWM() == 0 ? 0 : handler.ghost_baseFeesHWM(),
            "BASE: fees + withdrawn < HWM (fees decreased!)");

        uint256 currentQuote = vault.collectedFees(address(quoteToken)) + handler.ghost_totalQuoteFeesWithdrawn();
        assertGe(currentQuote, handler.ghost_quoteFeesHWM() == 0 ? 0 : handler.ghost_quoteFeesHWM(),
            "QUOTE: fees + withdrawn < HWM (fees decreased!)");
    }

    /// @notice INVARIANT: Every price in getPriceLevels(side) has at least one active order at that price.
    /// Empty price levels should be removed when last order is cancelled/filled.
    function invariant_emptyPriceLevelsNeverAppear() public view {
        // Check sell side
        uint256[] memory asks = orderbook.getPriceLevels(Orderbook.Side.Sell);
        for (uint256 i = 0; i < asks.length; i++) {
            uint256[] memory ordersAtPrice = orderbook.getOrdersAtPrice(Orderbook.Side.Sell, asks[i]);
            bool hasActive = false;
            for (uint256 j = 0; j < ordersAtPrice.length; j++) {
                Orderbook.Order memory order = orderbook.getOrder(ordersAtPrice[j]);
                if (order.active) {
                    hasActive = true;
                    break;
                }
            }
            assertTrue(hasActive, "Sell price level has no active orders - should be removed");
        }

        // Check buy side
        uint256[] memory bids = orderbook.getPriceLevels(Orderbook.Side.Buy);
        for (uint256 i = 0; i < bids.length; i++) {
            uint256[] memory ordersAtPrice = orderbook.getOrdersAtPrice(Orderbook.Side.Buy, bids[i]);
            bool hasActive = false;
            for (uint256 j = 0; j < ordersAtPrice.length; j++) {
                Orderbook.Order memory order = orderbook.getOrder(ordersAtPrice[j]);
                if (order.active) {
                    hasActive = true;
                    break;
                }
            }
            assertTrue(hasActive, "Buy price level has no active orders - should be removed");
        }
    }

    /// @notice INVARIANT: Every active order has amount > filled (no 0-remaining active orders).
    /// Validates SA-L2 fix: edit can't create ghost orders with 0 remaining.
    function invariant_noGhostOrders() public view {
        for (uint256 i = 0; i < handler.getActorCount(); i++) {
            address actor = handler.getActor(i);
            uint256[] memory userOrderIds = orderbook.getUserOrders(actor);

            for (uint256 j = 0; j < userOrderIds.length; j++) {
                Orderbook.Order memory order = orderbook.getOrder(userOrderIds[j]);
                if (order.active) {
                    assertGt(order.amount, order.filled,
                        "Active order has amount <= filled (ghost order detected)");
                }
            }
        }
    }
}
