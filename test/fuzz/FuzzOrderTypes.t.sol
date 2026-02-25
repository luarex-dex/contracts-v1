// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Orderbook} from "../../src/Orderbook.sol";
import {LuaRexVault} from "../../src/LuaRexVault.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract MockToken is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract FuzzOrderTypesTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    MockToken public baseToken;
    MockToken public quoteToken;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");

    uint256 constant PRICE_PRECISION = 1e18;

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
        vault.setTrustedRouter(address(this));
        orderbook.setTrustedRouter(address(this));
        baseToken.mint(address(this), 1_000_000_000e18);
        quoteToken.mint(address(this), 1_000_000_000e18);

        baseToken.approve(address(vault), type(uint256).max);
        quoteToken.approve(address(vault), type(uint256).max);
    }

    function _deposit(address user, address token, uint256 amount) internal {
        vault.depositFor(token, amount, user);
    }

    // ============ FOK Tests (5) ============

    /// @notice FOK buy fills exactly when matching GTC sell exists
    function testFuzz_FOK_FullFillSuccess(uint256 price, uint256 amount) public {
        price = bound(price, 1 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        amount = bound(amount, 1e15, 100e18);

        uint256 cost = (price * amount) / PRICE_PRECISION;
        vm.assume(cost > 0);

        // Alice creates GTC sell
        _deposit(alice, address(baseToken), amount);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        // Bob creates FOK buy — should succeed
        _deposit(bob, address(quoteToken), cost + 1e18);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.FOK);

        // Bob should have received base tokens (minus taker fee)
        uint256 takerFee = (amount * 300) / 100000;
        assertEq(
            vault.getAvailableBalance(bob, address(baseToken)), amount - takerFee, "Bob should receive base minus fee"
        );
    }

    /// @notice FOK buy succeeds when liquidity exceeds demand
    function testFuzz_FOK_SucceedsWithExcessLiquidity(uint256 price, uint256 buyAmount, uint256 sellAmount) public {
        price = bound(price, 1 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        buyAmount = bound(buyAmount, 1e15, 50e18);
        sellAmount = bound(sellAmount, buyAmount, 100e18);

        uint256 cost = (price * buyAmount) / PRICE_PRECISION;
        vm.assume(cost > 0);

        // Alice creates GTC sell with excess liquidity
        _deposit(alice, address(baseToken), sellAmount);
        uint256 sellOrderId =
            orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, sellAmount, Orderbook.OrderType.GTC);

        // Bob FOK buy for less than available
        _deposit(bob, address(quoteToken), cost + 1e18);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, buyAmount, Orderbook.OrderType.FOK);

        // Sell order should be partially filled
        Orderbook.Order memory order = orderbook.getOrder(sellOrderId);
        assertEq(order.filled, buyAmount, "Sell order should be partially filled");
        if (sellAmount > buyAmount) {
            assertTrue(order.active, "Sell order should remain active");
        }
    }

    /// @notice FOK buy reverts when insufficient liquidity
    function testFuzz_FOK_RevertsInsufficientLiquidity(uint256 price, uint256 buyAmount, uint256 sellAmount) public {
        price = bound(price, 1 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        sellAmount = bound(sellAmount, 1e15, 49e18);
        buyAmount = bound(buyAmount, sellAmount + 1e15, 100e18);

        uint256 cost = (price * buyAmount) / PRICE_PRECISION;
        vm.assume(cost > 0);
        vm.assume((price * sellAmount) / PRICE_PRECISION > 0);

        // Alice creates GTC sell with less than Bob wants
        _deposit(alice, address(baseToken), sellAmount);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, sellAmount, Orderbook.OrderType.GTC);

        // Bob FOK buy for more — should revert
        _deposit(bob, address(quoteToken), cost + 1e18);
        vm.expectRevert(Orderbook.FOKNotFilled.selector);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, buyAmount, Orderbook.OrderType.FOK);
    }

    /// @notice FOK reverts on empty book
    function testFuzz_FOK_RevertsOnEmptyBook(uint256 price, uint256 amount) public {
        price = bound(price, 1 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        amount = bound(amount, 1e15, 100e18);

        uint256 cost = (price * amount) / PRICE_PRECISION;
        vm.assume(cost > 0);

        _deposit(bob, address(quoteToken), cost + 1e18);
        vm.expectRevert(Orderbook.FOKNotFilled.selector);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.FOK);
    }

    /// @notice FOK sell side fills when matching GTC buy exists
    function testFuzz_FOK_SellSide(uint256 price, uint256 amount) public {
        price = bound(price, 1 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        amount = bound(amount, 1e15, 100e18);

        uint256 cost = (price * amount) / PRICE_PRECISION;
        vm.assume(cost > 0);

        // Bob creates GTC buy
        _deposit(bob, address(quoteToken), cost);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.GTC);

        // Alice creates FOK sell — should succeed
        _deposit(alice, address(baseToken), amount);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.FOK);

        // Alice should have received quote tokens
        assertTrue(vault.getAvailableBalance(alice, address(quoteToken)) > 0, "Alice should receive quote");
    }

    // ============ PostOnly Tests (4) ============

    /// @notice PostOnly rests on empty book
    function testFuzz_PostOnly_RestsOnEmptyBook(uint256 price, uint256 amount, bool isSell) public {
        price = bound(price, 1 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        amount = bound(amount, 1e15, 100e18);

        if (isSell) {
            vm.assume((price * amount) / PRICE_PRECISION > 0); // avoid DustOrder
            _deposit(alice, address(baseToken), amount);
            uint256 orderId =
                orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.PostOnly);
            Orderbook.Order memory order = orderbook.getOrder(orderId);
            assertTrue(order.active, "PostOnly sell should rest on book");
            assertEq(order.amount, amount);
        } else {
            uint256 cost = (price * amount) / PRICE_PRECISION;
            vm.assume(cost > 0);
            _deposit(alice, address(quoteToken), cost);
            uint256 orderId =
                orderbook.createOrderFor(alice, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.PostOnly);
            Orderbook.Order memory order = orderbook.getOrder(orderId);
            assertTrue(order.active, "PostOnly buy should rest on book");
            assertEq(order.amount, amount);
        }
    }

    /// @notice PostOnly rests when price doesn't cross spread
    function testFuzz_PostOnly_RestsWhenNotCrossing(uint256 sellPrice, uint256 buyPrice, uint256 amount) public {
        sellPrice = bound(sellPrice, 2 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        buyPrice = bound(buyPrice, 1 * PRICE_PRECISION, sellPrice - 1);
        amount = bound(amount, 1e15, 100e18);

        vm.assume((sellPrice * amount) / PRICE_PRECISION > 0); // avoid DustOrder
        uint256 buyCost = (buyPrice * amount) / PRICE_PRECISION;
        vm.assume(buyCost > 0);

        // Alice creates GTC sell at sellPrice
        _deposit(alice, address(baseToken), amount);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, sellPrice, amount, Orderbook.OrderType.GTC);

        // Bob creates PostOnly buy at buyPrice (below sell) — should rest
        _deposit(bob, address(quoteToken), buyCost);
        uint256 orderId =
            orderbook.createOrderFor(bob, Orderbook.Side.Buy, buyPrice, amount, Orderbook.OrderType.PostOnly);

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertTrue(order.active, "PostOnly buy below best ask should rest");
    }

    /// @notice PostOnly buy reverts when crossing spread
    function testFuzz_PostOnly_BuyRevertsWhenCrossing(uint256 sellPrice, uint256 buyPrice, uint256 amount) public {
        sellPrice = bound(sellPrice, 1 * PRICE_PRECISION, 500 * PRICE_PRECISION);
        buyPrice = bound(buyPrice, sellPrice, 1000 * PRICE_PRECISION);
        amount = bound(amount, 1e15, 100e18);

        vm.assume((sellPrice * amount) / PRICE_PRECISION > 0); // avoid DustOrder
        uint256 buyCost = (buyPrice * amount) / PRICE_PRECISION;
        vm.assume(buyCost > 0);

        // Alice creates GTC sell
        _deposit(alice, address(baseToken), amount);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, sellPrice, amount, Orderbook.OrderType.GTC);

        // Bob tries PostOnly buy at or above sell — should revert
        _deposit(bob, address(quoteToken), buyCost);
        vm.expectRevert(Orderbook.PostOnlyWouldMatch.selector);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, buyPrice, amount, Orderbook.OrderType.PostOnly);
    }

    /// @notice PostOnly sell reverts when crossing spread
    function testFuzz_PostOnly_SellRevertsWhenCrossing(uint256 buyPrice, uint256 sellPrice, uint256 amount) public {
        buyPrice = bound(buyPrice, 1 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        sellPrice = bound(sellPrice, 1 * PRICE_PRECISION, buyPrice);
        amount = bound(amount, 1e15, 100e18);

        uint256 buyCost = (buyPrice * amount) / PRICE_PRECISION;
        vm.assume(buyCost > 0);
        vm.assume((sellPrice * amount) / PRICE_PRECISION > 0); // avoid DustOrder

        // Bob creates GTC buy
        _deposit(bob, address(quoteToken), buyCost);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, buyPrice, amount, Orderbook.OrderType.GTC);

        // Alice tries PostOnly sell at or below buy — should revert
        _deposit(alice, address(baseToken), amount);
        vm.expectRevert(Orderbook.PostOnlyWouldMatch.selector);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, sellPrice, amount, Orderbook.OrderType.PostOnly);
    }

    // ============ IOC Tests (4) ============

    /// @notice IOC partial fill when demand exceeds supply
    function testFuzz_IOC_PartialFillExcessDemand(uint256 price, uint256 sellAmount, uint256 buyAmount) public {
        price = bound(price, 1 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        sellAmount = bound(sellAmount, 1e15, 50e18);
        buyAmount = bound(buyAmount, sellAmount + 1e15, 100e18);

        vm.assume((price * sellAmount) / PRICE_PRECISION > 0); // avoid DustOrder
        uint256 buyCost = (price * buyAmount) / PRICE_PRECISION;
        vm.assume(buyCost > 0);

        // Alice creates GTC sell for sellAmount
        _deposit(alice, address(baseToken), sellAmount);
        uint256 sellOrderId =
            orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, sellAmount, Orderbook.OrderType.GTC);

        // Bob IOC buy for more — should fill sellAmount, cancel rest
        _deposit(bob, address(quoteToken), buyCost + 1e18);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, buyAmount, Orderbook.OrderType.IOC);

        // Alice's sell should be fully filled
        Orderbook.Order memory sellOrder = orderbook.getOrder(sellOrderId);
        assertEq(sellOrder.filled, sellAmount, "Sell order should be fully filled");
        assertFalse(sellOrder.active, "Sell order should be inactive");

        // Bob should have received base tokens (amount = sellAmount minus taker fee)
        uint256 takerFee = (sellAmount * 300) / 100000;
        assertEq(
            vault.getAvailableBalance(bob, address(baseToken)),
            sellAmount - takerFee,
            "Bob should receive partial fill minus fee"
        );
    }

    /// @notice IOC graceful when taker has insufficient balance
    function testFuzz_IOC_GracefulWithInsufficientBalance(uint256 price, uint256 sellAmount, uint256 bobQuote) public {
        price = bound(price, 10 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        sellAmount = bound(sellAmount, 1e18, 50e18);

        uint256 fullCost = (price * sellAmount) / PRICE_PRECISION;
        vm.assume(fullCost > 0);
        // Bob has less than full cost but some
        bobQuote = bound(bobQuote, 1e18, fullCost > 1e18 ? fullCost - 1 : 1e18);

        // Alice creates GTC sell
        _deposit(alice, address(baseToken), sellAmount);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, sellAmount, Orderbook.OrderType.GTC);

        // Bob IOC buy with limited funds — should NOT revert (graceful partial/no fill)
        _deposit(bob, address(quoteToken), bobQuote);
        // This should not revert — IOC handles insufficient balance gracefully
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, sellAmount, Orderbook.OrderType.IOC);

        // Vault accounting should still hold
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base accounting mismatch after IOC");
    }

    /// @notice IOC on empty book returns gracefully with 0 fill
    function testFuzz_IOC_NoMatchGraceful(uint256 price, uint256 amount) public {
        price = bound(price, 1 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        amount = bound(amount, 1e15, 100e18);

        uint256 cost = (price * amount) / PRICE_PRECISION;
        vm.assume(cost > 0);

        _deposit(bob, address(quoteToken), cost + 1e18);
        uint256 orderId =
            orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // IOC with no match should return an inactive order
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertFalse(order.active, "IOC with no match should be inactive");
        assertEq(order.filled, 0, "IOC with no match should have 0 fill");
    }

    /// @notice IOC sell side partial fill
    function testFuzz_IOC_SellSidePartialFill(uint256 price, uint256 buyAmount, uint256 sellAmount) public {
        price = bound(price, 1 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        buyAmount = bound(buyAmount, 1e15, 50e18);
        sellAmount = bound(sellAmount, buyAmount + 1e15, 100e18);

        uint256 buyCost = (price * buyAmount) / PRICE_PRECISION;
        vm.assume(buyCost > 0);

        // Bob creates GTC buy
        _deposit(bob, address(quoteToken), buyCost);
        uint256 buyOrderId =
            orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, buyAmount, Orderbook.OrderType.GTC);

        // Alice IOC sell for more than available buys — partial fill
        _deposit(alice, address(baseToken), sellAmount);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, sellAmount, Orderbook.OrderType.IOC);

        // Bob's buy order should be fully filled
        Orderbook.Order memory buyOrder = orderbook.getOrder(buyOrderId);
        assertEq(buyOrder.filled, buyAmount, "Buy order should be fully filled");
        assertFalse(buyOrder.active, "Buy order should be inactive after full fill");

        // Alice should have received quote tokens
        assertTrue(vault.getAvailableBalance(alice, address(quoteToken)) > 0, "Alice should receive quote from fill");
    }

    /// @notice GTC partial match then rests with correct remaining
    function testFuzz_GTC_PartialMatchThenRests(uint256 price, uint256 sellAmount, uint256 buyAmount) public {
        price = bound(price, 1 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        sellAmount = bound(sellAmount, 1e15, 50e18);
        buyAmount = bound(buyAmount, sellAmount + 1e15, 100e18);

        vm.assume((price * sellAmount) / PRICE_PRECISION > 0); // avoid DustOrder
        vm.assume((price * buyAmount) / PRICE_PRECISION > 0);

        uint256 buyCost = (price * buyAmount) / PRICE_PRECISION;

        // Alice creates GTC sell (smaller)
        _deposit(alice, address(baseToken), sellAmount);
        uint256 sellOrderId =
            orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, sellAmount, Orderbook.OrderType.GTC);

        // Bob creates GTC buy (larger) — fills sell, rests remainder
        _deposit(bob, address(quoteToken), buyCost);
        uint256 buyOrderId =
            orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, buyAmount, Orderbook.OrderType.GTC);

        // Alice's sell should be fully filled
        Orderbook.Order memory sellOrder = orderbook.getOrder(sellOrderId);
        assertEq(sellOrder.filled, sellAmount, "Sell should be fully filled");
        assertFalse(sellOrder.active, "Sell should be inactive");

        // Bob's buy should rest with remaining amount
        if (buyOrderId > 0) {
            Orderbook.Order memory buyOrder = orderbook.getOrder(buyOrderId);
            assertTrue(buyOrder.active, "Buy should rest on book");
            uint256 expectedRemaining = buyAmount - sellAmount;
            assertEq(buyOrder.amount - buyOrder.filled, expectedRemaining, "Remaining should match");

            // Locked quote should match remaining cost
            uint256 expectedLockedQuote = (price * expectedRemaining) / PRICE_PRECISION;
            uint256 actualLockedQuote = vault.locked(address(orderbook), address(quoteToken), bob);
            assertEq(actualLockedQuote, expectedLockedQuote, "Locked quote should match remaining");
        }
    }

    // ============ Mixed / Accounting Tests (3) ============

    /// @notice Vault accounting holds after mixed order types
    function testFuzz_VaultAccountingAfterMixedTypes(uint256 orderTypeSeed, uint256 price, uint256 amount) public {
        price = bound(price, 10 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        amount = bound(amount, 1e18, 100e18);

        uint256 cost = (price * amount) / PRICE_PRECISION;

        // Alice creates GTC sell (liquidity)
        _deposit(alice, address(baseToken), amount);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        // Bob places order of random type
        _deposit(bob, address(quoteToken), cost + 1e18);

        uint8 typeMod = uint8(orderTypeSeed % 3); // GTC, FOK, IOC (skip PostOnly since it would revert at crossing)
        Orderbook.OrderType orderType;
        if (typeMod == 0) orderType = Orderbook.OrderType.GTC;
        else if (typeMod == 1) orderType = Orderbook.OrderType.FOK;
        else orderType = Orderbook.OrderType.IOC;

        try orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, amount, orderType) {} catch {}

        // Vault accounting invariant must hold
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base accounting mismatch");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote accounting mismatch");
    }

    /// @notice FOK with variable fees maintains vault accounting
    function testFuzz_FOK_AccountingIntegrity(uint256 price, uint256 amount, int256 makerFee, uint256 takerFee)
        public
    {
        price = bound(price, 10 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        amount = bound(amount, 1e18, 100e18);
        makerFee = bound(makerFee, -1000, 0);
        takerFee = bound(takerFee, 0, 2000);

        // abs(makerFee) <= takerFee
        if (makerFee < 0 && uint256(-makerFee) > takerFee) return;

        uint256 cost = (price * amount) / PRICE_PRECISION;

        // Deploy orderbook with custom fees
        Orderbook ob = new Orderbook(address(vault), address(baseToken), address(quoteToken), makerFee, takerFee);
        vault.authorizeMarket(address(ob));
        ob.setTrustedRouter(address(this));

        // Alice creates GTC sell
        _deposit(alice, address(baseToken), amount);
        ob.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        // Bob creates FOK buy
        _deposit(bob, address(quoteToken), cost + 1e18);
        ob.createOrderFor(bob, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.FOK);

        // Vault accounting: actual == totalDeposited + collectedFees
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "FOK base accounting mismatch");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "FOK quote accounting mismatch");
    }
}
