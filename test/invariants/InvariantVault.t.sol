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

/// @dev Handler that performs vault+orderbook operations for invariant testing
/// NOTE: This handler IS the trusted router — do NOT prank for router-gated calls
contract VaultHandler is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    MockToken public baseToken;
    MockToken public quoteToken;

    address[] public actors;
    uint256[] public orderIds;

    uint256 constant PRICE_PRECISION = 1e18;
    uint256 constant MIN_PRICE = 1 * PRICE_PRECISION;
    uint256 constant MAX_PRICE = 100 * PRICE_PRECISION;
    uint256 constant MIN_AMOUNT = 1e16;
    uint256 constant MAX_AMOUNT = 10_000e18;

    // Track ghost state for invariant checking
    uint256 public ghost_totalBaseDeposited;
    uint256 public ghost_totalQuoteDeposited;
    uint256 public ghost_totalBaseWithdrawn;
    uint256 public ghost_totalQuoteWithdrawn;
    uint256 public ghost_tradeCount;

    constructor(Orderbook _orderbook, LuaRexVault _vault, MockToken _baseToken, MockToken _quoteToken) {
        orderbook = _orderbook;
        vault = _vault;
        baseToken = _baseToken;
        quoteToken = _quoteToken;

        for (uint256 i = 0; i < 5; i++) {
            address actor = address(uint160(0x2000 + i));
            actors.push(actor);

            baseToken.mint(actor, 10_000_000e18);
            quoteToken.mint(actor, 10_000_000e18);

            vm.startPrank(actor);
            baseToken.approve(address(vault), type(uint256).max);
            quoteToken.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
    }

    // Deposit needs prank because vault.deposit() transfers from msg.sender
    function depositBase(uint256 actorSeed, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, 1e18, 100_000e18);

        vm.prank(actor);
        vault.deposit(address(baseToken), amount);
        ghost_totalBaseDeposited += amount;
    }

    // Deposit needs prank
    function depositQuote(uint256 actorSeed, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, 1e18, 100_000e18);

        vm.prank(actor);
        vault.deposit(address(quoteToken), amount);
        ghost_totalQuoteDeposited += amount;
    }

    // Withdraw needs prank
    function withdrawBase(uint256 actorSeed, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        uint256 available = vault.getAvailableBalance(actor, address(baseToken));
        amount = bound(amount, 0, available);
        if (amount == 0) return;

        vm.prank(actor);
        vault.withdraw(address(baseToken), amount);
        ghost_totalBaseWithdrawn += amount;
    }

    // Withdraw needs prank
    function withdrawQuote(uint256 actorSeed, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        uint256 available = vault.getAvailableBalance(actor, address(quoteToken));
        amount = bound(amount, 0, available);
        if (amount == 0) return;

        vm.prank(actor);
        vault.withdraw(address(quoteToken), amount);
        ghost_totalQuoteWithdrawn += amount;
    }

    // No prank — handler IS the trusted router
    function createSellOrder(uint256 actorSeed, uint256 price, uint256 amount) external {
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
            if (orderId > 0) orderIds.push(orderId);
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
    }

    // No prank — handler IS the trusted router
    function editOrder(uint256 actorSeed, uint256 orderSeed, uint256 newPrice, uint256 newAmount) external {
        if (orderIds.length == 0) return;
        uint256 orderId = orderIds[orderSeed % orderIds.length];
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

    function getActorCount() external view returns (uint256) {
        return actors.length;
    }

    function getActor(uint256 index) external view returns (address) {
        return actors[index];
    }
}

contract InvariantVaultTest is StdInvariant, Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    MockToken public baseToken;
    MockToken public quoteToken;
    VaultHandler public handler;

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

        handler = new VaultHandler(orderbook, vault, baseToken, quoteToken);
        orderbook.setTrustedRouter(address(handler));
        vault.setTrustedRouter(address(handler));

        targetContract(address(handler));
    }

    /// @notice CRITICAL INVARIANT: Vault actual token balance == totalDeposited + collectedFees
    /// This catches the fee accounting bug (totalDeposited not reduced on fee collection)
    function invariant_vaultAccountingMatchesActualBalance() public view {
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "BASE: actual != totalDeposited + collectedFees");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "QUOTE: actual != totalDeposited + collectedFees");
    }

    /// @notice INVARIANT: For each user, balance >= totalLocked (available >= 0)
    function invariant_userAvailableBalanceNonNegative() public view {
        for (uint256 i = 0; i < handler.getActorCount(); i++) {
            address actor = handler.getActor(i);

            uint256 baseBalance = vault.balances(address(baseToken), actor);
            uint256 baseLocked = vault.totalLocked(address(baseToken), actor);
            assertGe(baseBalance, baseLocked, "BASE: balance < locked for user");

            uint256 quoteBalance = vault.balances(address(quoteToken), actor);
            uint256 quoteLocked = vault.totalLocked(address(quoteToken), actor);
            assertGe(quoteBalance, quoteLocked, "QUOTE: balance < locked for user");
        }
    }

    /// @notice INVARIANT: Sum of all user balances + collectedFees == actual vault balance
    /// This is a stronger check that cross-references individual balances
    function invariant_sumUserBalancesPlusFeesEqualsActual() public view {
        uint256 sumBase = 0;
        uint256 sumQuote = 0;

        for (uint256 i = 0; i < handler.getActorCount(); i++) {
            address actor = handler.getActor(i);
            sumBase += vault.balances(address(baseToken), actor);
            sumQuote += vault.balances(address(quoteToken), actor);
        }

        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 actualQuote = quoteToken.balanceOf(address(vault));

        assertEq(sumBase + vault.collectedFees(address(baseToken)), actualBase, "BASE: sum(balances) + fees != actual");
        assertEq(
            sumQuote + vault.collectedFees(address(quoteToken)), actualQuote, "QUOTE: sum(balances) + fees != actual"
        );
    }

    /// @notice INVARIANT: totalDeposited == sum of user balances
    /// (After the fix, totalDeposited tracks only user-owned funds)
    function invariant_totalDepositedEqualsSumBalances() public view {
        uint256 sumBase = 0;
        uint256 sumQuote = 0;

        for (uint256 i = 0; i < handler.getActorCount(); i++) {
            address actor = handler.getActor(i);
            sumBase += vault.balances(address(baseToken), actor);
            sumQuote += vault.balances(address(quoteToken), actor);
        }

        assertEq(vault.totalDeposited(address(baseToken)), sumBase, "BASE: totalDeposited != sum(balances)");
        assertEq(vault.totalDeposited(address(quoteToken)), sumQuote, "QUOTE: totalDeposited != sum(balances)");
    }

    /// @notice INVARIANT: Market-locked per user <= totalLocked per user
    function invariant_marketLockedLeTotalLocked() public view {
        for (uint256 i = 0; i < handler.getActorCount(); i++) {
            address actor = handler.getActor(i);

            uint256 marketBaseLocked = vault.locked(address(orderbook), address(baseToken), actor);
            uint256 totalBaseLocked = vault.totalLocked(address(baseToken), actor);
            assertLe(marketBaseLocked, totalBaseLocked, "BASE: market locked > total locked");

            uint256 marketQuoteLocked = vault.locked(address(orderbook), address(quoteToken), actor);
            uint256 totalQuoteLocked = vault.totalLocked(address(quoteToken), actor);
            assertLe(marketQuoteLocked, totalQuoteLocked, "QUOTE: market locked > total locked");
        }
    }

    /// @notice INVARIANT: No crossed book
    function invariant_noCrossedBook() public view {
        uint256 bestBid = orderbook.getBestBid();
        uint256 bestAsk = orderbook.getBestAsk();
        if (bestBid > 0 && bestAsk > 0) {
            assertLt(bestBid, bestAsk, "Crossed book: bestBid >= bestAsk");
        }
    }

    /// @notice INVARIANT: Price levels sorted ascending
    function invariant_priceLevelsSorted() public view {
        uint256[] memory asks = orderbook.getPriceLevels(Orderbook.Side.Sell);
        for (uint256 i = 1; i < asks.length; i++) {
            assertGt(asks[i], asks[i - 1], "Ask levels not sorted");
        }

        uint256[] memory bids = orderbook.getPriceLevels(Orderbook.Side.Buy);
        for (uint256 i = 1; i < bids.length; i++) {
            assertGt(bids[i], bids[i - 1], "Bid levels not sorted");
        }
    }

    /// @notice INVARIANT: Cumulative deposits >= cumulative withdrawals for each token.
    /// Uses ghost variables tracked in the handler to detect accounting anomalies.
    function invariant_depositWithdrawTrackingConsistent() public view {
        assertGe(handler.ghost_totalBaseDeposited(), handler.ghost_totalBaseWithdrawn(),
            "Base: more withdrawn than deposited");
        assertGe(handler.ghost_totalQuoteDeposited(), handler.ghost_totalQuoteWithdrawn(),
            "Quote: more withdrawn than deposited");
    }

}
