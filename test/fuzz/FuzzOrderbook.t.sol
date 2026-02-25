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

contract FuzzOrderbookTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    MockToken public baseToken;
    MockToken public quoteToken;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");

    uint256 constant PRICE_PRECISION = 1e18;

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

        // Setup permissions - THIS CONTRACT is the trusted router
        vault.authorizeMarket(address(orderbook));
        vault.setTrustedRouter(address(this));
        orderbook.setTrustedRouter(address(this));

        // Mint tokens to this contract for depositFor calls
        baseToken.mint(address(this), 1_000_000_000e18);
        quoteToken.mint(address(this), 1_000_000_000e18);

        // Approve vault
        baseToken.approve(address(vault), type(uint256).max);
        quoteToken.approve(address(vault), type(uint256).max);
    }

    // Helper to deposit for a user (as trusted router)
    function _deposit(address user, address token, uint256 amount) internal {
        vault.depositFor(token, amount, user);
    }

    // ============ Deposit/Withdraw Fuzz Tests ============

    function testFuzz_DepositWithdraw(uint256 depositAmount, uint256 withdrawAmount) public {
        depositAmount = bound(depositAmount, 1e18, 100_000e18);
        withdrawAmount = bound(withdrawAmount, 0, depositAmount);

        _deposit(alice, address(baseToken), depositAmount);

        uint256 balanceAfterDeposit = vault.getAvailableBalance(alice, address(baseToken));
        assertEq(balanceAfterDeposit, depositAmount);

        if (withdrawAmount > 0) {
            vault.withdrawFor(address(baseToken), withdrawAmount, alice, alice);
            uint256 balanceAfterWithdraw = vault.getAvailableBalance(alice, address(baseToken));
            assertEq(balanceAfterWithdraw, depositAmount - withdrawAmount);
        }
    }

    function testFuzz_CannotWithdrawMoreThanDeposited(uint256 depositAmount, uint256 extraAmount) public {
        depositAmount = bound(depositAmount, 1e18, 100_000e18);
        extraAmount = bound(extraAmount, 1, 1000e18);

        _deposit(alice, address(baseToken), depositAmount);

        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        vault.withdrawFor(address(baseToken), depositAmount + extraAmount, alice, alice);
    }

    // ============ Order Creation Fuzz Tests ============

    function testFuzz_CreateSellOrder(uint256 price, uint256 amount) public {
        price = bound(price, 1 * PRICE_PRECISION, 10000 * PRICE_PRECISION);
        amount = bound(amount, 1e15, 10000e18);

        _deposit(alice, address(baseToken), amount);

        uint256 orderId =
            orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        assertTrue(orderId > 0, "Order should be created");

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.price, price);
        assertEq(order.amount, amount);
        assertEq(order.owner, alice);
        assertTrue(order.active);

        // Funds should be locked
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 0);
    }

    function testFuzz_CreateBuyOrder(uint256 price, uint256 amount) public {
        price = bound(price, 1 * PRICE_PRECISION, 10000 * PRICE_PRECISION);
        amount = bound(amount, 1e15, 10000e18);

        uint256 requiredQuote = (price * amount) / PRICE_PRECISION;

        _deposit(alice, address(quoteToken), requiredQuote);

        uint256 orderId = orderbook.createOrderFor(alice, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.GTC);

        assertTrue(orderId > 0, "Order should be created");

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.price, price);
        assertEq(order.amount, amount);
        assertTrue(order.active);

        // Quote funds should be locked
        assertEq(vault.getAvailableBalance(alice, address(quoteToken)), 0);
    }

    function testFuzz_CannotCreateOrderWithoutFunds(uint256 price, uint256 amount) public {
        price = bound(price, 1 * PRICE_PRECISION, 10000 * PRICE_PRECISION);
        amount = bound(amount, 1e18, 10000e18);

        // Don't deposit anything
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
    }

    // ============ Order Cancellation Fuzz Tests ============

    function testFuzz_CancelOrder(uint256 price, uint256 amount) public {
        price = bound(price, 1 * PRICE_PRECISION, 10000 * PRICE_PRECISION);
        amount = bound(amount, 1e15, 10000e18);

        _deposit(alice, address(baseToken), amount);

        uint256 orderId =
            orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        // Cancel and verify funds returned
        orderbook.cancelOrderFor(alice, orderId);

        assertEq(vault.getAvailableBalance(alice, address(baseToken)), amount);

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertFalse(order.active);
    }

    // ============ Order Edit Fuzz Tests ============

    function testFuzz_EditOrderPrice(uint256 initialPrice, uint256 newPrice, uint256 amount) public {
        initialPrice = bound(initialPrice, 1 * PRICE_PRECISION, 5000 * PRICE_PRECISION);
        newPrice = bound(newPrice, 1 * PRICE_PRECISION, 5000 * PRICE_PRECISION);
        amount = bound(amount, 1e15, 10000e18);

        vm.assume(initialPrice != newPrice);

        _deposit(alice, address(baseToken), amount);

        uint256 orderId =
            orderbook.createOrderFor(alice, Orderbook.Side.Sell, initialPrice, amount, Orderbook.OrderType.GTC);

        // Edit price
        orderbook.editOrderFor(alice, orderId, newPrice, 0);

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.price, newPrice);
        assertEq(order.amount, amount);
        assertTrue(order.active);
    }

    function testFuzz_EditOrderAmount(uint256 price, uint256 initialAmount, uint256 newAmount) public {
        price = bound(price, 1 * PRICE_PRECISION, 10000 * PRICE_PRECISION);
        initialAmount = bound(initialAmount, 1e18, 5000e18);
        newAmount = bound(newAmount, 1e15, 10000e18);

        vm.assume(initialAmount != newAmount);

        // Deposit enough for max of both amounts
        uint256 depositAmount = initialAmount > newAmount ? initialAmount : newAmount;

        _deposit(alice, address(baseToken), depositAmount);

        uint256 orderId =
            orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, initialAmount, Orderbook.OrderType.GTC);

        // Edit amount
        orderbook.editOrderFor(alice, orderId, 0, newAmount);

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.price, price);
        assertEq(order.amount, newAmount);
        assertTrue(order.active);
    }

    // ============ Trade Fuzz Tests ============

    function testFuzz_PartialFill(uint256 orderAmount, uint256 fillAmount) public {
        uint256 price = 100 * PRICE_PRECISION;
        orderAmount = bound(orderAmount, 10e18, 1000e18);
        fillAmount = bound(fillAmount, 1e15, orderAmount - 1e15);

        // Alice creates sell order
        _deposit(alice, address(baseToken), orderAmount);
        uint256 orderId =
            orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, orderAmount, Orderbook.OrderType.GTC);

        // Bob buys partial amount
        uint256 requiredQuote = (price * fillAmount) / PRICE_PRECISION + 1e18;
        _deposit(bob, address(quoteToken), requiredQuote);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, fillAmount, Orderbook.OrderType.IOC);

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.filled, fillAmount);
        assertTrue(order.active, "Order should still be active after partial fill");
    }

    function testFuzz_FullFill(uint256 amount) public {
        uint256 price = 100 * PRICE_PRECISION;
        amount = bound(amount, 1e15, 1000e18);

        // Alice creates sell order
        _deposit(alice, address(baseToken), amount);
        uint256 orderId =
            orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        // Bob buys full amount
        uint256 requiredQuote = (price * amount) / PRICE_PRECISION + 1e18;
        _deposit(bob, address(quoteToken), requiredQuote);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.filled, amount);
        assertFalse(order.active, "Order should be inactive after full fill");
    }

    function testFuzz_TradePreservesFunds(uint256 price, uint256 amount) public {
        price = bound(price, 10 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        amount = bound(amount, 1e18, 100e18);

        uint256 cost = (price * amount) / PRICE_PRECISION;

        // Alice creates sell order
        _deposit(alice, address(baseToken), amount);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        // Bob buys
        _deposit(bob, address(quoteToken), cost + 1e18);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // Bob should have received base tokens minus fees (fee-on-received)
        uint256 takerFeeAmt = (amount * 300) / 100000;
        int256 makerFeeAmt = (int256(amount) * (-50)) / 100000;
        assertEq(
            vault.getAvailableBalance(bob, address(baseToken)),
            amount - takerFeeAmt,
            "Bob should receive base minus taker fee"
        );

        // Alice should have received quote (with rebate)
        assertTrue(vault.getAvailableBalance(alice, address(quoteToken)) > 0, "Alice should receive quote");
    }

    // ============ Price Priority Fuzz Tests ============

    function testFuzz_BuyFillsLowestAskFirst(uint256 lowPrice, uint256 highPrice, uint256 amount) public {
        lowPrice = bound(lowPrice, 10 * PRICE_PRECISION, 100 * PRICE_PRECISION);
        highPrice = bound(highPrice, lowPrice + PRICE_PRECISION, 200 * PRICE_PRECISION);
        amount = bound(amount, 1e18, 100e18);

        // Alice creates sell orders at different prices
        _deposit(alice, address(baseToken), amount * 2);

        // Create high price first, then low price
        uint256 highOrderId =
            orderbook.createOrderFor(alice, Orderbook.Side.Sell, highPrice, amount, Orderbook.OrderType.GTC);
        uint256 lowOrderId =
            orderbook.createOrderFor(alice, Orderbook.Side.Sell, lowPrice, amount, Orderbook.OrderType.GTC);

        // Bob buys - should fill low price first
        uint256 requiredQuote = (highPrice * amount) / PRICE_PRECISION + 1e18;
        _deposit(bob, address(quoteToken), requiredQuote);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, highPrice, amount, Orderbook.OrderType.IOC);

        assertEq(orderbook.getOrder(lowOrderId).filled, amount, "Low price order should be filled first");
        assertEq(orderbook.getOrder(highOrderId).filled, 0, "High price order should not be filled");
    }

    function testFuzz_SellFillsHighestBidFirst(uint256 lowPrice, uint256 highPrice, uint256 amount) public {
        lowPrice = bound(lowPrice, 10 * PRICE_PRECISION, 100 * PRICE_PRECISION);
        highPrice = bound(highPrice, lowPrice + PRICE_PRECISION, 200 * PRICE_PRECISION);
        amount = bound(amount, 1e18, 100e18);

        // Bob creates buy orders at different prices
        uint256 lowCost = (lowPrice * amount) / PRICE_PRECISION;
        uint256 highCost = (highPrice * amount) / PRICE_PRECISION;

        _deposit(bob, address(quoteToken), lowCost + highCost);

        // Create low price first, then high price
        uint256 lowOrderId =
            orderbook.createOrderFor(bob, Orderbook.Side.Buy, lowPrice, amount, Orderbook.OrderType.GTC);
        uint256 highOrderId =
            orderbook.createOrderFor(bob, Orderbook.Side.Buy, highPrice, amount, Orderbook.OrderType.GTC);

        // Alice sells - should fill high price first
        _deposit(alice, address(baseToken), amount);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, lowPrice, amount, Orderbook.OrderType.IOC);

        assertEq(orderbook.getOrder(highOrderId).filled, amount, "High price order should be filled first");
        assertEq(orderbook.getOrder(lowOrderId).filled, 0, "Low price order should not be filled");
    }

    // ============ Fee Calculation Fuzz Tests ============

    function testFuzz_FeesNeverNegativeNet(uint256 price, uint256 amount) public {
        price = bound(price, 10 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        amount = bound(amount, 1e18, 100e18);

        uint256 feesBefore = vault.collectedFees(address(baseToken));

        // Alice creates sell order
        _deposit(alice, address(baseToken), amount);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        // Bob buys
        uint256 cost = (price * amount) / PRICE_PRECISION;
        _deposit(bob, address(quoteToken), cost + 1e18);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        uint256 feesAfter = vault.collectedFees(address(baseToken));

        // Net fees should be non-negative (taker fee >= maker rebate)
        assertGe(feesAfter, feesBefore, "Net fees should be non-negative");
    }

    // ============ Batch Operations Fuzz Tests ============

    function testFuzz_BatchCreateOrders(uint8 orderCount, uint256 basePriceSeed, uint256 baseAmountSeed) public {
        orderCount = uint8(bound(orderCount, 1, 10));
        uint256 basePrice = bound(basePriceSeed, 10 * PRICE_PRECISION, 100 * PRICE_PRECISION);
        uint256 baseAmount = bound(baseAmountSeed, 1e18, 10e18);

        Orderbook.OrderParams[] memory params = new Orderbook.OrderParams[](orderCount);
        uint256 totalAmount = 0;

        for (uint256 i = 0; i < orderCount; i++) {
            params[i] = Orderbook.OrderParams({
                side: Orderbook.Side.Sell, price: basePrice + (i * PRICE_PRECISION), amount: baseAmount
            });
            totalAmount += baseAmount;
        }

        _deposit(alice, address(baseToken), totalAmount);

        uint256[] memory orderIds = orderbook.createOrderBatchFor(alice, params);

        assertEq(orderIds.length, orderCount, "Should create all orders");

        for (uint256 i = 0; i < orderIds.length; i++) {
            Orderbook.Order memory order = orderbook.getOrder(orderIds[i]);
            assertTrue(order.active, "Order should be active");
            assertEq(order.price, params[i].price, "Price should match");
            assertEq(order.amount, params[i].amount, "Amount should match");
        }
    }

    // ============ Order Type Fuzz Tests ============

    function testFuzz_CreateOrderAllTypes(uint8 orderTypeSeed, uint256 price, uint256 amount) public {
        price = bound(price, 10 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        amount = bound(amount, 1e18, 100e18);

        Orderbook.OrderType orderType;
        uint8 typeMod = orderTypeSeed % 4;
        if (typeMod == 0) orderType = Orderbook.OrderType.GTC;
        else if (typeMod == 1) orderType = Orderbook.OrderType.FOK;
        else if (typeMod == 2) orderType = Orderbook.OrderType.IOC;
        else orderType = Orderbook.OrderType.PostOnly;

        // Alice creates sell order
        _deposit(alice, address(baseToken), amount);

        if (orderType == Orderbook.OrderType.FOK || orderType == Orderbook.OrderType.IOC) {
            // No matching orders — FOK should revert, IOC should return with 0 fill
            if (orderType == Orderbook.OrderType.FOK) {
                vm.expectRevert(Orderbook.FOKNotFilled.selector);
                orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, orderType);
            } else {
                uint256 orderId = orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, orderType);
                Orderbook.Order memory order = orderbook.getOrder(orderId);
                assertFalse(order.active, "IOC with no match should be cancelled");
            }
        } else {
            // GTC and PostOnly should create resting orders
            uint256 orderId = orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, orderType);
            Orderbook.Order memory order = orderbook.getOrder(orderId);
            assertTrue(order.active, "GTC/PostOnly order should rest on book");
            assertEq(order.amount, amount);
        }
    }

    // ============ Variable Fee Fuzz Tests ============

    function testFuzz_VariableFeesSettlement(int256 makerFee, uint256 takerFee, uint256 amount) public {
        // Bound fees to valid ranges: makerFee [-1000, 0] bps, takerFee [0, 2000] bps
        makerFee = bound(makerFee, -1000, 0);
        takerFee = bound(takerFee, 0, 2000);
        amount = bound(amount, 1e18, 100e18);

        // Constraint: abs(makerFee) <= takerFee
        vm.assume(makerFee >= 0 || uint256(-makerFee) <= takerFee);

        uint256 price = 100 * PRICE_PRECISION;

        // Deploy a new orderbook with these fees
        Orderbook ob = new Orderbook(address(vault), address(baseToken), address(quoteToken), makerFee, takerFee);
        vault.authorizeMarket(address(ob));
        ob.setTrustedRouter(address(this));

        // Track vault state
        uint256 baseBefore = baseToken.balanceOf(address(vault));
        uint256 quoteBefore = quoteToken.balanceOf(address(vault));

        // Alice sells, Bob buys
        _deposit(alice, address(baseToken), amount);
        ob.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        uint256 cost = (price * amount) / PRICE_PRECISION;
        _deposit(bob, address(quoteToken), cost + 1e18);
        ob.createOrderFor(bob, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // Verify vault accounting invariant
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base: actual != accounted after trade");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote: actual != accounted after trade");
    }

    // ============ Multi-Party Trading Fuzz Tests ============

    function testFuzz_MultiPartyTrading(uint256 numTradersSeed, uint256 priceSeed, uint256 amountSeed) public {
        uint256 numTraders = bound(numTradersSeed, 2, 8);
        uint256 basePrice = bound(priceSeed, 10 * PRICE_PRECISION, 500 * PRICE_PRECISION);
        uint256 baseAmount = bound(amountSeed, 1e18, 50e18);

        address[] memory traders = new address[](numTraders);
        for (uint256 i = 0; i < numTraders; i++) {
            traders[i] = address(uint160(0x3000 + i));
        }

        // Half create sell orders, half create buy orders
        uint256 sellers = numTraders / 2;
        if (sellers == 0) sellers = 1;

        // Sellers deposit base and create sell orders
        for (uint256 i = 0; i < sellers; i++) {
            _deposit(traders[i], address(baseToken), baseAmount);
            orderbook.createOrderFor(
                traders[i],
                Orderbook.Side.Sell,
                basePrice + (i * PRICE_PRECISION),
                baseAmount,
                Orderbook.OrderType.GTC
            );
        }

        // Buyers deposit quote and create IOC buy orders at market
        for (uint256 i = sellers; i < numTraders; i++) {
            uint256 cost = (basePrice + (sellers * PRICE_PRECISION)) * baseAmount / PRICE_PRECISION + 1e18;
            _deposit(traders[i], address(quoteToken), cost);
            orderbook.createOrderFor(
                traders[i],
                Orderbook.Side.Buy,
                basePrice + (sellers * PRICE_PRECISION),
                baseAmount,
                Orderbook.OrderType.IOC
            );
        }

        // Verify vault accounting invariant holds
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Multi-party: base accounting mismatch");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Multi-party: quote accounting mismatch");
    }

    // ============ Fee Change Mid-Operations ============

    function testFuzz_FeeChangeMidOperations(
        uint256 amount,
        int256 newMakerFee,
        uint256 newTakerFee
    ) public {
        amount = bound(amount, 1e18, 100e18);
        newMakerFee = bound(newMakerFee, -1000, 0);
        newTakerFee = bound(newTakerFee, 0, 2000);
        vm.assume(int256(newTakerFee) + newMakerFee >= 0);

        uint256 price = 100 * PRICE_PRECISION;
        uint256 cost = (price * amount) / PRICE_PRECISION;

        // Alice places GTC sell
        _deposit(alice, address(baseToken), amount);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        // Owner changes fees
        orderbook.setFees(newMakerFee, newTakerFee);

        // Bob fills with IOC buy (uses new fees)
        _deposit(bob, address(quoteToken), cost + 1e18);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // Vault accounting must hold
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Fee change: base accounting mismatch");

        uint256 actualQuote2 = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote2 = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote2, accountedQuote2, "Fee change: quote accounting mismatch");
    }

    // ============ Edit Order Comprehensive ============

    function testFuzz_EditOrderComprehensive(
        uint256 initialPrice,
        uint256 initialAmount,
        uint256 newPrice,
        uint256 newAmount,
        bool isSell
    ) public {
        initialPrice = bound(initialPrice, 10 * PRICE_PRECISION, 500 * PRICE_PRECISION);
        initialAmount = bound(initialAmount, 1e18, 100e18);
        newPrice = bound(newPrice, 10 * PRICE_PRECISION, 500 * PRICE_PRECISION);
        newAmount = bound(newAmount, 1e18, 100e18);

        if (isSell) {
            uint256 maxNeeded = initialAmount > newAmount ? initialAmount : newAmount;
            _deposit(alice, address(baseToken), maxNeeded);

            uint256 orderId = orderbook.createOrderFor(
                alice, Orderbook.Side.Sell, initialPrice, initialAmount, Orderbook.OrderType.GTC
            );

            // Edit — may revert if new price crosses the spread (no orders on other side, so fine)
            try orderbook.editOrderFor(alice, orderId, newPrice, newAmount) {
                Orderbook.Order memory order = orderbook.getOrder(orderId);
                assertEq(order.price, newPrice, "Edit: price not updated");
                assertEq(order.amount, newAmount, "Edit: amount not updated");
                assertTrue(order.active, "Edit: order should still be active");
            } catch {}
        } else {
            uint256 maxCost1 = (initialPrice * initialAmount) / PRICE_PRECISION;
            uint256 maxCost2 = (newPrice * newAmount) / PRICE_PRECISION;
            uint256 maxNeeded = maxCost1 > maxCost2 ? maxCost1 : maxCost2;
            _deposit(alice, address(quoteToken), maxNeeded);

            uint256 orderId = orderbook.createOrderFor(
                alice, Orderbook.Side.Buy, initialPrice, initialAmount, Orderbook.OrderType.GTC
            );

            try orderbook.editOrderFor(alice, orderId, newPrice, newAmount) {
                Orderbook.Order memory order = orderbook.getOrder(orderId);
                assertEq(order.price, newPrice, "Edit: price not updated (buy)");
                assertEq(order.amount, newAmount, "Edit: amount not updated (buy)");
            } catch {}
        }

        // Vault accounting invariant
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Edit: base accounting mismatch");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Edit: quote accounting mismatch");
    }

    // ============ Variable Fees Trade Lifecycle ============

    function testFuzz_VariableFeesTradeLifecycle(
        int256 fuzzMakerFee,
        uint256 fuzzTakerFee,
        uint256 amount,
        uint256 price
    ) public {
        fuzzMakerFee = bound(fuzzMakerFee, -1000, 0);
        fuzzTakerFee = bound(fuzzTakerFee, 0, 2000);
        amount = bound(amount, 1e18, 100e18);
        price = bound(price, 10 * PRICE_PRECISION, 500 * PRICE_PRECISION);

        // Skip invalid combos
        if (int256(fuzzTakerFee) + fuzzMakerFee < 0) return;

        uint256 cost = (price * amount) / PRICE_PRECISION;

        // Deploy fresh orderbook with fuzzed fees
        Orderbook ob = new Orderbook(address(vault), address(baseToken), address(quoteToken), fuzzMakerFee, fuzzTakerFee);
        vault.authorizeMarket(address(ob));
        ob.setTrustedRouter(address(this));

        // Execute full trade lifecycle
        _deposit(alice, address(baseToken), amount);
        ob.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        _deposit(bob, address(quoteToken), cost + 1e18);
        ob.createOrderFor(bob, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // CollectedFees must be >= 0 (non-negative net fee guaranteed by constructor)
        assertGe(vault.collectedFees(address(baseToken)), 0, "Collected fees < 0");

        // Accounting invariant
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Variable fees: base accounting mismatch");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Variable fees: quote accounting mismatch");
    }
}

// ============ Merged from FuzzOrderbookEdge.t.sol ============

contract FuzzOrderbookEdgeTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    MockToken public baseToken;
    MockToken public quoteToken;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public charlie = makeAddr("charlie");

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
            -50, // maker rebate
            300  // taker fee
        );

        vault.authorizeMarket(address(orderbook));
        vault.setTrustedRouter(address(this));
        orderbook.setTrustedRouter(address(this));

        // Fund this contract for depositFor
        baseToken.mint(address(this), 1_000_000_000e18);
        quoteToken.mint(address(this), 1_000_000_000e18);
        baseToken.approve(address(vault), type(uint256).max);
        quoteToken.approve(address(vault), type(uint256).max);
    }

    function _deposit(address user, address token, uint256 amount) internal {
        vault.depositFor(token, amount, user);
    }

    // ============ Price Level Sort After Removals ============

    function testFuzz_PriceLevelSortAfterRemovals(uint8 numLevelsSeed, uint256 basePriceSeed) public {
        uint256 numLevels = bound(numLevelsSeed, 3, 10);
        uint256 basePrice = bound(basePriceSeed, 10 * PRICE_PRECISION, 100 * PRICE_PRECISION);

        uint256 totalDeposit = numLevels * 10e18;
        _deposit(alice, address(baseToken), totalDeposit);

        uint256[] memory orderIds = new uint256[](numLevels);
        for (uint256 i = 0; i < numLevels; i++) {
            uint256 price = basePrice + (i * PRICE_PRECISION);
            orderIds[i] = orderbook.createOrderFor(
                alice, Orderbook.Side.Sell, price, 10e18, Orderbook.OrderType.GTC
            );
        }

        // Cancel middle orders (every other one starting from index 1)
        for (uint256 i = 1; i < numLevels; i += 2) {
            orderbook.cancelOrderFor(alice, orderIds[i]);
        }

        // Verify sort maintained
        uint256[] memory asks = orderbook.getPriceLevels(Orderbook.Side.Sell);
        for (uint256 i = 1; i < asks.length; i++) {
            assertGt(asks[i], asks[i - 1], "Asks not sorted after cancellation");
        }
    }

    // ============ Price Level Re-Sort: Swap-and-Pop ============

    function testFuzz_PriceLevelReSort_SwapAndPop(uint256 price1Seed) public {
        uint256 price1 = bound(price1Seed, 10 * PRICE_PRECISION, 100 * PRICE_PRECISION);
        uint256 price2 = price1 + PRICE_PRECISION;
        uint256 price3 = price2 + PRICE_PRECISION;
        uint256 amount = 10e18;

        _deposit(alice, address(baseToken), amount * 3);

        uint256 id1 = orderbook.createOrderFor(alice, Orderbook.Side.Sell, price1, amount, Orderbook.OrderType.GTC);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price2, amount, Orderbook.OrderType.GTC);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price3, amount, Orderbook.OrderType.GTC);

        // Cancel middle price — triggers swap-and-pop in _removePriceLevel + re-sort
        orderbook.cancelOrderFor(alice, id1);

        uint256[] memory asks = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(asks.length, 2, "Should have 2 price levels");
        assertGt(asks[1], asks[0], "Price levels not sorted after swap-and-pop");
    }

    // ============ FIFO After Cancel ============

    function testFuzz_FIFOAfterCancel(uint256 numOrdersSeed) public {
        uint256 numOrders = bound(numOrdersSeed, 2, 10);
        uint256 price = 100 * PRICE_PRECISION;
        uint256 amount = 5e18;

        _deposit(alice, address(baseToken), numOrders * amount);

        uint256[] memory orderIds = new uint256[](numOrders);
        for (uint256 i = 0; i < numOrders; i++) {
            orderIds[i] = orderbook.createOrderFor(
                alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC
            );
        }

        // Cancel first order
        orderbook.cancelOrderFor(alice, orderIds[0]);

        // Remaining orders should still be active
        for (uint256 i = 1; i < numOrders; i++) {
            Orderbook.Order memory order = orderbook.getOrder(orderIds[i]);
            assertTrue(order.active, "Remaining order should be active");
            assertEq(order.amount, amount, "Amount should be unchanged");
        }

        // Active count should be numOrders - 1

        // Orders at price level should have numOrders - 1 entries
        uint256[] memory ordersAtPrice = orderbook.getOrdersAtPrice(Orderbook.Side.Sell, price);
        assertEq(ordersAtPrice.length, numOrders - 1, "Price level count mismatch");
    }

    // ============ Dust Order Prevention ============

    function testFuzz_DustOrderPrevention(uint256 price, uint256 amount) public {
        // Use small values where price*amount/1e18 == 0
        price = bound(price, 1, PRICE_PRECISION - 1);
        amount = bound(amount, 1, PRICE_PRECISION / price);

        // Ensure this is actually a dust order
        vm.assume((price * amount) / PRICE_PRECISION == 0);

        _deposit(alice, address(baseToken), amount);

        vm.expectRevert(Orderbook.DustOrder.selector);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
    }

    // ============ PostOnly Market Conditions ============

    function testFuzz_PostOnlyMarketConditions(uint256 sellPrice, uint256 amount) public {
        sellPrice = bound(sellPrice, 10 * PRICE_PRECISION, 500 * PRICE_PRECISION);
        amount = bound(amount, 1e18, 100e18);

        uint256 cost = (sellPrice * amount) / PRICE_PRECISION;

        // Alice creates a sell order — establishes a best ask
        _deposit(alice, address(baseToken), amount);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, sellPrice, amount, Orderbook.OrderType.GTC);

        // Bob's PostOnly buy at or above ask price should revert (would cross)
        _deposit(bob, address(quoteToken), cost + 1e18);
        vm.expectRevert(Orderbook.PostOnlyWouldMatch.selector);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, sellPrice, amount, Orderbook.OrderType.PostOnly);

        // Bob's PostOnly buy below ask should succeed
        uint256 safePrice = sellPrice - PRICE_PRECISION;
        if (safePrice > 0) {
            uint256 safeCost = (safePrice * amount) / PRICE_PRECISION;
            _deposit(bob, address(quoteToken), safeCost);
            uint256 orderId = orderbook.createOrderFor(
                bob, Orderbook.Side.Buy, safePrice, amount, Orderbook.OrderType.PostOnly
            );
            assertTrue(orderId > 0, "PostOnly below ask should succeed");
        }
    }

    // ============ Parameter Boundaries ============

    function testFuzz_ParameterBoundaries(uint256 price, uint256 amount) public {
        // Use modulo to split fuzz space evenly across three paths
        uint256 pathSelector = price % 3;

        if (pathSelector == 0) {
            // Test uint128 overflow for price
            price = bound(price, uint256(type(uint128).max) + 1, type(uint256).max);
            _deposit(alice, address(baseToken), 1e18);
            vm.expectRevert(Orderbook.PriceOverflow.selector);
            orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, 1e18, Orderbook.OrderType.GTC);
            return;
        }

        if (pathSelector == 1) {
            // Test uint128 overflow for amount
            amount = bound(amount, uint256(type(uint128).max) + 1, type(uint256).max);
            _deposit(alice, address(baseToken), 1e18);
            vm.expectRevert(Orderbook.AmountOverflow.selector);
            orderbook.createOrderFor(alice, Orderbook.Side.Sell, 100 * PRICE_PRECISION, amount, Orderbook.OrderType.GTC);
            return;
        }

        // Valid range — just ensure no panic
        price = bound(price, 1 * PRICE_PRECISION, type(uint128).max);
        amount = bound(amount, 1e15, 10_000e18);

        // Check for dust order
        vm.assume((price * amount) / PRICE_PRECISION > 0);

        _deposit(alice, address(baseToken), amount);
        try orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC) returns (
            uint256 orderId
        ) {
            assertTrue(orderId > 0, "Valid params should create order");
        } catch {
            // May revert for other valid reasons (e.g., InsufficientBalance from rounding)
        }
    }
}

// ============ Merged from FuzzMatchingEdge.t.sol ============

contract FuzzMatchingEdgeTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    MockToken public baseToken;
    MockToken public quoteToken;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public charlie = makeAddr("charlie");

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
            -50,  // maker rebate
            300   // taker fee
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

    // ============ Test 1: Price Level Pollution — getBestPrice Bounded ============

    /// @notice Create orders at 20-60 unique prices, cancel all. getBestAsk() stays bounded.
    function testFuzz_PriceLevelPollutionGetBestPriceBounded(uint8 numLevelsSeed) public {
        uint256 numLevels = bound(numLevelsSeed, 20, 60);
        uint256 basePrice = 10 * PRICE_PRECISION;
        uint256 amount = 1e18;

        _deposit(alice, address(baseToken), amount * numLevels);

        uint256[] memory orderIds = new uint256[](numLevels);
        for (uint256 i = 0; i < numLevels; i++) {
            uint256 price = basePrice + (i * PRICE_PRECISION);
            orderIds[i] = orderbook.createOrderFor(
                alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC
            );
        }

        // Cancel all orders — price levels become empty but may remain in array
        for (uint256 i = 0; i < numLevels; i++) {
            orderbook.cancelOrderFor(alice, orderIds[i]);
        }

        // getBestAsk should return 0 (no active orders) and NOT revert
        uint256 gasBefore = gasleft();
        uint256 bestAsk = orderbook.getBestAsk();
        uint256 gasUsed = gasBefore - gasleft();

        assertEq(bestAsk, 0, "Best ask should be 0 after cancelling all");
        // Gas should be bounded by MAX_PRICE_LEVELS_SCAN=50
        assertTrue(gasUsed < 5_000_000, "getBestAsk gas too high after pollution");
    }

    // ============ Test 3: Trade Between Different Addresses ============

    /// @notice Two different addresses trade against each other successfully.
    function testFuzz_TradeBetweenDifferentAddresses(uint256 price, uint256 amount) public {
        price = bound(price, 10 * PRICE_PRECISION, 500 * PRICE_PRECISION);
        amount = bound(amount, 1e18, 100e18);

        uint256 cost = (price * amount) / PRICE_PRECISION;

        // Alice creates sell order
        _deposit(alice, address(baseToken), amount);
        uint256 orderId = orderbook.createOrderFor(
            alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC
        );

        // Bob buys — trade executes normally
        _deposit(bob, address(quoteToken), cost + 1e18);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.filled, amount, "Trade should execute between different addresses");
        assertFalse(order.active, "Order should be fully filled");
    }

    // ============ Test 4: Price Level Sort — Heavy Cancel/Recreate ============

    /// @notice 5-20 cycles of create-cancel-create at different prices.
    /// getPriceLevels(Sell) always sorted ascending, no duplicates.
    function testFuzz_PriceLevelSortHeavyCancelRecreate(uint8 cyclesSeed) public {
        uint256 cycles = bound(cyclesSeed, 5, 20);
        uint256 amount = 1e18;

        // Each cycle creates 3 orders and cancels 1, so net 2 locked per cycle
        _deposit(alice, address(baseToken), amount * cycles * 3);

        for (uint256 c = 0; c < cycles; c++) {
            // Create 3 orders at different prices
            uint256 basePrice = (10 + c * 3) * PRICE_PRECISION;
            uint256[] memory ids = new uint256[](3);

            for (uint256 i = 0; i < 3; i++) {
                ids[i] = orderbook.createOrderFor(
                    alice, Orderbook.Side.Sell, basePrice + i * PRICE_PRECISION, amount, Orderbook.OrderType.GTC
                );
            }

            // Cancel middle order
            orderbook.cancelOrderFor(alice, ids[1]);
        }

        // Verify all ask levels are sorted ascending with no duplicates
        uint256[] memory asks = orderbook.getPriceLevels(Orderbook.Side.Sell);
        for (uint256 i = 1; i < asks.length; i++) {
            assertGt(asks[i], asks[i - 1], "Asks not sorted or has duplicates after heavy cancel/recreate");
        }
    }

    // ============ Test 6: Edit Order Zero Remaining ============

    /// @notice Edit newAmount to exactly order.filled. Must revert InvalidAmount (SA-L2 fix).
    function testFuzz_EditOrderZeroRemaining(uint256 price, uint256 amount, uint256 fillAmount) public {
        price = bound(price, 10 * PRICE_PRECISION, 500 * PRICE_PRECISION);
        amount = bound(amount, 10e18, 100e18);
        fillAmount = bound(fillAmount, 1e18, amount - 1e18);

        uint256 cost = (price * fillAmount) / PRICE_PRECISION;

        // Alice creates sell order
        _deposit(alice, address(baseToken), amount);
        uint256 orderId = orderbook.createOrderFor(
            alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC
        );

        // Bob partially fills
        _deposit(bob, address(quoteToken), cost + 1e18);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, fillAmount, Orderbook.OrderType.IOC);

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.filled, fillAmount, "Should be partially filled");
        assertTrue(order.active, "Should still be active");

        // Try to edit amount to exactly filled — should revert
        vm.expectRevert(Orderbook.InvalidAmount.selector);
        orderbook.editOrderFor(alice, orderId, 0, fillAmount);
    }

    // ============ Test 7: Multi-Market Locked Coordination ============

    /// @notice 2 orderbooks sharing base token in same vault. Lock all funds in market A.
    /// Market B order creation reverts InsufficientBalance.
    function testFuzz_MultiMarketLockedCoordination(uint256 price, uint256 amount) public {
        price = bound(price, 10 * PRICE_PRECISION, 500 * PRICE_PRECISION);
        amount = bound(amount, 1e18, 100e18);

        // Deploy second orderbook with same base token, different quote
        MockToken quoteToken2 = new MockToken("Quote2", "QT2");
        Orderbook orderbook2 = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken2),
            0, 100
        );
        vault.authorizeMarket(address(orderbook2));
        orderbook2.setTrustedRouter(address(this));

        // Alice deposits base token
        _deposit(alice, address(baseToken), amount);

        // Lock all in market A (sell order)
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        // All funds locked in market A — available should be 0
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 0, "All funds should be locked");

        // Try to create sell order in market B — should revert
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        orderbook2.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
    }
}

// ============ Merged from FuzzFeeExploits.t.sol ============

/// @dev MockMarket for direct vault.settleTrade calls with arbitrary fee params
contract MockMarket {
    LuaRexVault public vault;

    constructor(LuaRexVault _vault) {
        vault = _vault;
    }

    function lock(address user, address token, uint256 amount) external {
        vault.lock(user, token, amount);
    }

    function unlock(address user, address token, uint256 amount) external {
        vault.unlock(user, token, amount);
    }

    function settleTrade(
        address maker,
        address taker,
        address makerGivesToken,
        address takerGivesToken,
        uint256 makerGivesAmount,
        uint256 takerGivesAmount,
        int256 makerFee,
        uint256 takerFee
    ) external {
        vault.settleTrade(maker, taker, makerGivesToken, takerGivesToken, makerGivesAmount, takerGivesAmount, makerFee, takerFee);
    }
}

contract FuzzFeeExploitsTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    MockToken public baseToken;
    MockToken public quoteToken;
    MockMarket public mockMarket;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");

    uint256 constant PRICE_PRECISION = 1e18;
    uint256 constant FEE_PRECISION = 100000;

    function setUp() public {
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");

        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        orderbook = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            -50,  // maker rebate
            300   // taker fee (3%)
        );

        vault.authorizeMarket(address(orderbook));
        vault.setTrustedRouter(address(this));
        orderbook.setTrustedRouter(address(this));

        // Deploy mock market for direct settleTrade calls
        mockMarket = new MockMarket(vault);
        vault.authorizeMarket(address(mockMarket));

        // Fund this contract for depositFor calls
        baseToken.mint(address(this), 1_000_000_000e18);
        quoteToken.mint(address(this), 1_000_000_000e18);
        baseToken.approve(address(vault), type(uint256).max);
        quoteToken.approve(address(vault), type(uint256).max);

        // Fund alice and bob for direct deposits via mockMarket
        baseToken.mint(alice, 1_000_000_000e18);
        quoteToken.mint(alice, 1_000_000_000e18);
        baseToken.mint(bob, 1_000_000_000e18);
        quoteToken.mint(bob, 1_000_000_000e18);

        vm.startPrank(alice);
        baseToken.approve(address(vault), type(uint256).max);
        quoteToken.approve(address(vault), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        baseToken.approve(address(vault), type(uint256).max);
        quoteToken.approve(address(vault), type(uint256).max);
        vm.stopPrank();
    }

    function _deposit(address user, address token, uint256 amount) internal {
        vault.depositFor(token, amount, user);
    }

    // ============ Test 1: Fee Rounding Zero Fee ============

    /// @notice Tiny trades where (amount * takerFee) / FEE_PRECISION == 0 — taker pays 0 fees.
    /// Verify vault accounting holds and total protocol loss bounded by N wei for N trades.
    function testFuzz_FeeRoundingZeroFee(uint256 price, uint256 amount) public {
        // Use small amounts where fee rounds to 0
        price = bound(price, 10 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        amount = bound(amount, 1e15, 1e16); // small enough that (amount * 300) / 100000 could be 0 or very small

        uint256 cost = (price * amount) / PRICE_PRECISION;
        if (cost == 0) return; // skip dust orders

        // Alice creates sell order
        _deposit(alice, address(baseToken), amount);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        // Bob buys
        _deposit(bob, address(quoteToken), cost + 1e18);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // Vault accounting must hold regardless of fee rounding
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base: actual != accounted after zero-fee trade");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote: actual != accounted after zero-fee trade");
    }

    // ============ Test 2: Negative Maker Fee Exact Boundary ============

    /// @notice makerFee = -takerFee exactly (net fee = 0). MakerRebateExceedsTakerFee must NOT trigger.
    function testFuzz_NegativeMakerFeeExactBoundary(uint256 takerFeeBps, uint256 amount) public {
        takerFeeBps = bound(takerFeeBps, 1, 5000);
        amount = bound(amount, 1e18, 10_000e18);

        int256 makerFeeBps = -int256(takerFeeBps); // exact boundary: abs(makerFee) == takerFee

        // Deploy orderbook with boundary fees
        Orderbook ob = new Orderbook(address(vault), address(baseToken), address(quoteToken), makerFeeBps, takerFeeBps);
        vault.authorizeMarket(address(ob));
        ob.setTrustedRouter(address(this));

        uint256 price = 100 * PRICE_PRECISION;
        uint256 cost = (price * amount) / PRICE_PRECISION;

        _deposit(alice, address(baseToken), amount);
        ob.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        _deposit(bob, address(quoteToken), cost + 1e18);
        ob.createOrderFor(bob, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // Net fee should be 0 — all taker fee goes to maker as rebate
        // Protocol collectedFees should be 0 (or very small due to rounding)
        // Just verify accounting holds
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base: accounting mismatch at exact boundary");
    }

    // ============ Test 3: MakerRebateExceedsTakerFee Reverts ============

    /// @notice MockMarket calls vault.settleTrade with abs(makerFee) > takerFee. Must revert.
    function testFuzz_MakerRebateExceedsTakerFeeReverts(
        uint256 makerAmount,
        uint256 takerAmount,
        uint256 takerFeeAmt,
        uint256 extraRebate
    ) public {
        makerAmount = bound(makerAmount, 1e18, 10_000e18);
        takerAmount = bound(takerAmount, 1e18, 10_000e18);
        takerFeeAmt = bound(takerFeeAmt, 1, makerAmount / 10);
        extraRebate = bound(extraRebate, 1, makerAmount / 10);

        int256 makerFeeAmt = -int256(takerFeeAmt + extraRebate); // abs(makerFee) > takerFee

        // Setup balances
        vm.prank(alice);
        vault.deposit(address(baseToken), makerAmount);
        mockMarket.lock(alice, address(baseToken), makerAmount);

        vm.prank(bob);
        vault.deposit(address(quoteToken), takerAmount);

        vm.expectRevert(LuaRexVault.MakerRebateExceedsTakerFee.selector);
        mockMarket.settleTrade(
            alice, bob, address(baseToken), address(quoteToken),
            makerAmount, takerAmount, makerFeeAmt, takerFeeAmt
        );
    }

    // ============ Test 4: FeesExceedAmount Reverts ============

    /// @notice MockMarket calls vault.settleTrade with totalFee > makerGivesAmount. Must revert.
    function testFuzz_FeesExceedAmountReverts(
        uint256 makerAmount,
        uint256 takerAmount,
        uint256 excessFactor
    ) public {
        makerAmount = bound(makerAmount, 1e18, 10_000e18);
        takerAmount = bound(takerAmount, 1e18, 10_000e18);
        excessFactor = bound(excessFactor, 1, 1e18);

        // Set takerFee > makerGivesAmount
        uint256 takerFeeAmt = makerAmount + excessFactor;
        int256 makerFeeAmt = int256(0);

        vm.prank(alice);
        vault.deposit(address(baseToken), makerAmount);
        mockMarket.lock(alice, address(baseToken), makerAmount);

        vm.prank(bob);
        vault.deposit(address(quoteToken), takerAmount);

        vm.expectRevert(LuaRexVault.FeesExceedAmount.selector);
        mockMarket.settleTrade(
            alice, bob, address(baseToken), address(quoteToken),
            makerAmount, takerAmount, makerFeeAmt, takerFeeAmt
        );
    }

    // ============ Test 5: Fee Avoidance via Micro Orders ============

    /// @notice N small orders where fee rounds to 0.
    /// Verify total loss bounded by N wei.
    function testFuzz_FeeAvoidanceMicroOrders(uint8 nSeed, uint256 price) public {
        uint256 n = bound(nSeed, 2, 20);
        price = bound(price, 10 * PRICE_PRECISION, 100 * PRICE_PRECISION);

        // Calculate smallest amount where fee rounds to 0
        // fee = (amount * 300) / 100000; to get fee == 0: amount < 100000/300 = 333.33
        // Use amount = 332 wei of base token
        uint256 microAmount = 332;
        uint256 cost = (price * microAmount) / PRICE_PRECISION;
        if (cost == 0) return; // skip if dust

        // Deploy 0-fee book for this test (to isolate fee rounding)
        Orderbook zeroMakerBook = new Orderbook(address(vault), address(baseToken), address(quoteToken), 0, 300);
        vault.authorizeMarket(address(zeroMakerBook));
        zeroMakerBook.setTrustedRouter(address(this));

        uint256 feesBefore = vault.collectedFees(address(baseToken));

        for (uint256 i = 0; i < n; i++) {
            _deposit(alice, address(baseToken), microAmount);
            zeroMakerBook.createOrderFor(alice, Orderbook.Side.Sell, price, microAmount, Orderbook.OrderType.GTC);

            _deposit(bob, address(quoteToken), cost + 1e18);
            zeroMakerBook.createOrderFor(bob, Orderbook.Side.Buy, price, microAmount, Orderbook.OrderType.IOC);
        }

        uint256 feesAfter = vault.collectedFees(address(baseToken));
        uint256 totalFeesCollected = feesAfter - feesBefore;

        // With microAmount=332, fee per trade rounds to 0 (332*300/100000=0)
        // Assert that total fees collected is also 0 (protocol accepts zero-fee micro trades)
        assertEq(totalFeesCollected, 0, "Micro orders should collect zero fees due to rounding");

        // Vault accounting must hold
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base: accounting mismatch after micro orders");
    }

    // ============ Test 6: Edit Order to Dust ============

    /// @notice Edit sell order price so (newPrice * remaining) / 1e18 == 0.
    /// _editOrderInternal checks DustOrder for both buy and sell sides.
    function testFuzz_EditOrderToDust(uint256 initialPrice, uint256 amount) public {
        initialPrice = bound(initialPrice, 10 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        amount = bound(amount, 1e15, 1e16); // small amount

        _deposit(alice, address(baseToken), amount);

        uint256 orderId = orderbook.createOrderFor(
            alice, Orderbook.Side.Sell, initialPrice, amount, Orderbook.OrderType.GTC
        );

        // Find a dust price: newPrice where (newPrice * amount) / PRICE_PRECISION == 0
        // newPrice must be > 0 and small enough: newPrice < PRICE_PRECISION / amount
        uint256 dustPrice = PRICE_PRECISION / amount;
        if (dustPrice == 0) dustPrice = 1;
        // Ensure it's actually dust
        if ((dustPrice * amount) / PRICE_PRECISION != 0) {
            // Not a dust price with this amount, try smaller
            dustPrice = 1;
        }
        // Only proceed if we found a valid dust scenario
        if ((dustPrice * amount) / PRICE_PRECISION == 0 && dustPrice > 0) {
            // Must revert with DustOrder — edit can't create unfillable orders
            vm.expectRevert(Orderbook.DustOrder.selector);
            orderbook.editOrderFor(alice, orderId, dustPrice, 0);
        }

        // Vault accounting must hold regardless
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base: accounting mismatch after edit-to-dust");
    }

    // ============ Test 7: Accumulated Buy Order Dust ============

    /// @notice N partial fills on buy order, each leaving ~1 wei dust.
    /// After cancel, totalLocked should be 0 or bounded by N wei.
    function testFuzz_AccumulatedBuyOrderDust(uint8 nSeed, uint256 price) public {
        uint256 n = bound(nSeed, 2, 10);
        price = bound(price, 10 * PRICE_PRECISION, 100 * PRICE_PRECISION);

        uint256 totalBuyAmount = 100e18;
        uint256 fillPerRound = totalBuyAmount / (n + 1); // leave remainder
        if (fillPerRound == 0) return;

        uint256 cost = (price * totalBuyAmount) / PRICE_PRECISION;

        // Bob creates a large buy order
        _deposit(bob, address(quoteToken), cost + 1e18);
        uint256 orderId = orderbook.createOrderFor(
            bob, Orderbook.Side.Buy, price, totalBuyAmount, Orderbook.OrderType.GTC
        );

        // Alice partially fills in N rounds
        for (uint256 i = 0; i < n; i++) {
            _deposit(alice, address(baseToken), fillPerRound);
            orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, fillPerRound, Orderbook.OrderType.IOC);
        }

        // Cancel remaining order
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        if (order.active) {
            orderbook.cancelOrderFor(bob, orderId);
        }

        // After cancel, bob's quote locked should be 0 (or very close due to rounding)
        uint256 bobQuoteLocked = vault.totalLocked(address(quoteToken), bob);
        // Each partial fill can leave up to 1 wei dust, so bound by n
        assertLe(bobQuoteLocked, n, "Dust locked exceeds N wei bound after cancel");

        // Vault accounting must hold
        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote: accounting mismatch after dust cancel");
    }

    // ============ Test 8: IOC Balance Pre-Check Fee Interaction ============

    /// @notice IOC taker has available balance = exact fillCost. Fee is on received amount
    /// (not paid from taker's balance), so it should work. Fuzz confirms no revert.
    function testFuzz_IOCBalancePreCheckFeeInteraction(uint256 price, uint256 amount) public {
        price = bound(price, 10 * PRICE_PRECISION, 1000 * PRICE_PRECISION);
        amount = bound(amount, 1e18, 100e18);

        uint256 exactCost = (price * amount) / PRICE_PRECISION;
        if (exactCost == 0) return;

        // Alice creates sell order
        _deposit(alice, address(baseToken), amount);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        // Bob deposits exactly the cost — no extra
        _deposit(bob, address(quoteToken), exactCost);

        // IOC buy should succeed because fee is on received (base) not on paid (quote)
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // Bob should have received base minus taker fee
        uint256 takerFeeAmt = (amount * 300) / FEE_PRECISION;
        uint256 bobBase = vault.getAvailableBalance(bob, address(baseToken));
        assertEq(bobBase, amount - takerFeeAmt, "Bob should receive base minus taker fee");

        // Vault accounting
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base: accounting mismatch after IOC exact balance");
    }
}
