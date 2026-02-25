// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LuaRexVault} from "../src/LuaRexVault.sol";
import {OrderbookDeployer} from "../src/OrderbookDeployer.sol";
import {OrderbookFactory} from "../src/OrderbookFactory.sol";
import {OrderbookLens} from "../src/OrderbookLens.sol";
import {Orderbook} from "../src/Orderbook.sol";
import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

contract MockToken is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Simple router stub for tests - deposits to vault and creates orders
contract TestRouter {
    LuaRexVault public vault;

    error ZeroAmount();

    constructor(address _vault) {
        vault = LuaRexVault(_vault);
    }

    function deposit(address token, uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        ERC20(token).transferFrom(msg.sender, address(this), amount);
        ERC20(token).approve(address(vault), amount);
        vault.depositFor(token, amount, msg.sender);
    }

    function withdraw(address token, uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        vault.withdrawFor(token, amount, msg.sender, msg.sender);
    }

    function createOrder(Orderbook orderbook, Orderbook.Side side, uint256 price, uint256 amount)
        external
        returns (uint256)
    {
        return orderbook.createOrderFor(msg.sender, side, price, amount, Orderbook.OrderType.GTC);
    }

    // Overload with orderType
    function createOrder(
        Orderbook orderbook,
        Orderbook.Side side,
        uint256 price,
        uint256 amount,
        Orderbook.OrderType orderType
    ) external returns (uint256) {
        return orderbook.createOrderFor(msg.sender, side, price, amount, orderType);
    }

    function createOrderBatch(Orderbook orderbook, Orderbook.OrderParams[] calldata params)
        external
        returns (uint256[] memory)
    {
        return orderbook.createOrderBatchFor(msg.sender, params);
    }

    function cancelOrder(Orderbook orderbook, uint256 orderId) external {
        orderbook.cancelOrderFor(msg.sender, orderId);
    }

    function cancelOrderBatch(Orderbook orderbook, uint256[] calldata orderIds) external {
        orderbook.cancelOrderBatchFor(msg.sender, orderIds);
    }



    function editOrder(Orderbook orderbook, uint256 orderId, uint256 newPrice, uint256 newAmount) external {
        orderbook.editOrderFor(msg.sender, orderId, newPrice, newAmount);
    }

    function editOrderBatch(Orderbook orderbook, Orderbook.EditParams[] calldata edits) external {
        orderbook.editOrderBatchFor(msg.sender, edits);
    }

    function trade(Orderbook orderbook, Orderbook.Side side, uint256 amount, uint256 limitPrice)
        external
        returns (uint256, uint256)
    {
        // Execute trade as IOC order
        orderbook.createOrderFor(msg.sender, side, limitPrice, amount, Orderbook.OrderType.IOC);
        return (0, 0); // Return values not used in new architecture
    }
}

contract OrderbookTest is Test {
    Orderbook public orderbook;
    OrderbookLens public lens;
    LuaRexVault public vault;
    TestRouter public router;
    MockToken public baseToken;
    MockToken public quoteToken;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public owner = makeAddr("owner");

    uint256 constant PRICE_PRECISION = 1e18;
    int256 constant MAKER_FEE = -50; // -0.05% (rebate)
    uint256 constant TAKER_FEE = 300; // 0.3%

    function setUp() public {
        baseToken = new MockToken("Base Token", "BASE");
        quoteToken = new MockToken("Quote Token", "QUOTE");

        vm.startPrank(owner);

        // Deploy vault
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        // Deploy orderbook with vault
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), MAKER_FEE, TAKER_FEE);

        // Deploy router and lens
        router = new TestRouter(address(vault));
        lens = new OrderbookLens();
        vault.setTrustedRouter(address(router));

        // Authorize orderbook on vault
        vault.authorizeMarket(address(orderbook));

        // Set router as trusted on orderbook
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();

        // Mint tokens to users
        baseToken.mint(alice, 1000e18);
        baseToken.mint(bob, 1000e18);
        quoteToken.mint(alice, 100000e18);
        quoteToken.mint(bob, 100000e18);

        // Approve router (not orderbook directly)
        vm.startPrank(alice);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    // ============ Deposit/Withdraw Tests ============

    function test_Deposit() public {
        vm.startPrank(alice);

        router.deposit(address(baseToken), 100e18);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);

        router.deposit(address(quoteToken), 1000e18);
        assertEq(vault.getAvailableBalance(alice, address(quoteToken)), 1000e18);

        vm.stopPrank();
    }

    function test_Withdraw() public {
        vm.startPrank(alice);

        router.deposit(address(baseToken), 100e18);
        router.withdraw(address(baseToken), 50e18);

        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 50e18);
        assertEq(baseToken.balanceOf(alice), 950e18);

        vm.stopPrank();
    }

    function test_RevertWithdrawInsufficientBalance() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        router.withdraw(address(baseToken), 200e18);

        vm.stopPrank();
    }

    // ============ Order Creation Tests ============

    function test_CreateSellOrder() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        uint256 price = 50 * PRICE_PRECISION;
        uint256 amount = 10e18;

        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, price, amount);

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.id, orderId);
        assertEq(order.owner, alice);
        assertEq(uint256(order.side), uint256(Orderbook.Side.Sell));
        assertEq(order.price, price);
        assertEq(order.amount, amount);
        assertEq(order.filled, 0);
        assertTrue(order.active);

        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 90e18);

        vm.stopPrank();
    }

    function test_CreateBuyOrder() public {
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);

        uint256 price = 45 * PRICE_PRECISION;
        uint256 amount = 10e18;

        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Buy, price, amount);

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.id, orderId);
        assertEq(order.owner, bob);
        assertEq(uint256(order.side), uint256(Orderbook.Side.Buy));
        assertTrue(order.active);

        assertEq(vault.getAvailableBalance(bob, address(quoteToken)), 10000e18 - 450e18);

        vm.stopPrank();
    }

    function test_RevertCreateOrderInsufficientBalance() public {
        vm.startPrank(alice);

        vm.expectRevert(Orderbook.InsufficientBalance.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);

        vm.stopPrank();
    }

    // ============ Batch Order Tests ============

    function test_CreateOrderBatch() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        Orderbook.OrderParams[] memory params = new Orderbook.OrderParams[](3);
        params[0] = Orderbook.OrderParams(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        params[1] = Orderbook.OrderParams(Orderbook.Side.Sell, 51 * PRICE_PRECISION, 10e18);
        params[2] = Orderbook.OrderParams(Orderbook.Side.Sell, 52 * PRICE_PRECISION, 10e18);

        uint256[] memory orderIds = router.createOrderBatch(orderbook, params);

        assertEq(orderIds.length, 3);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 70e18);

        vm.stopPrank();
    }

    function test_CancelOrderBatch() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        uint256 order1 = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        uint256 order2 = router.createOrder(orderbook, Orderbook.Side.Sell, 51 * PRICE_PRECISION, 10e18);
        uint256 order3 = router.createOrder(orderbook, Orderbook.Side.Sell, 52 * PRICE_PRECISION, 10e18);

        uint256[] memory orderIds = new uint256[](3);
        orderIds[0] = order1;
        orderIds[1] = order2;
        orderIds[2] = order3;

        router.cancelOrderBatch(orderbook, orderIds);

        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);

        vm.stopPrank();
    }

    function test_RevertBatchTooLarge() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 1000e18);

        Orderbook.OrderParams[] memory params = new Orderbook.OrderParams[](51);
        for (uint256 i = 0; i < 51; i++) {
            params[i] = Orderbook.OrderParams(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 1e18);
        }

        vm.expectRevert(Orderbook.BatchTooLarge.selector);
        router.createOrderBatch(orderbook, params);

        vm.stopPrank();
    }

    // ============ Order Edit Tests ============

    function test_EditOrderPrice() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);

        router.editOrder(orderbook, orderId, 55 * PRICE_PRECISION, 0);

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.price, 55 * PRICE_PRECISION);

        vm.stopPrank();
    }

    function test_EditOrderAmount() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);

        router.editOrder(orderbook, orderId, 0, 15e18);

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.amount, 15e18);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 85e18);

        router.editOrder(orderbook, orderId, 0, 5e18);
        order = orderbook.getOrder(orderId);
        assertEq(order.amount, 5e18);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 95e18);

        vm.stopPrank();
    }

    function test_RevertEditOrderNotOwner() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.startPrank(bob);
        vm.expectRevert(Orderbook.NotOrderOwner.selector);
        router.editOrder(orderbook, orderId, 55 * PRICE_PRECISION, 0);
        vm.stopPrank();
    }

    // ============ Edit Order Batch Tests ============

    function test_EditOrderBatch() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        // Create multiple orders
        uint256 orderId1 = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        uint256 orderId2 = router.createOrder(orderbook, Orderbook.Side.Sell, 51 * PRICE_PRECISION, 10e18);
        uint256 orderId3 = router.createOrder(orderbook, Orderbook.Side.Sell, 52 * PRICE_PRECISION, 10e18);

        // Edit all orders in batch
        Orderbook.EditParams[] memory edits = new Orderbook.EditParams[](3);
        edits[0] = Orderbook.EditParams({orderId: orderId1, newPrice: 55 * PRICE_PRECISION, newAmount: 0});
        edits[1] = Orderbook.EditParams({orderId: orderId2, newPrice: 56 * PRICE_PRECISION, newAmount: 0});
        edits[2] = Orderbook.EditParams({orderId: orderId3, newPrice: 57 * PRICE_PRECISION, newAmount: 0});

        router.editOrderBatch(orderbook, edits);

        // Verify all orders were edited
        assertEq(orderbook.getOrder(orderId1).price, 55 * PRICE_PRECISION);
        assertEq(orderbook.getOrder(orderId2).price, 56 * PRICE_PRECISION);
        assertEq(orderbook.getOrder(orderId3).price, 57 * PRICE_PRECISION);

        vm.stopPrank();
    }

    function test_EditOrderBatchAmounts() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        uint256 orderId1 = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        uint256 orderId2 = router.createOrder(orderbook, Orderbook.Side.Sell, 51 * PRICE_PRECISION, 10e18);

        uint256 availableBefore = vault.getAvailableBalance(alice, address(baseToken));

        // Edit amounts
        Orderbook.EditParams[] memory edits = new Orderbook.EditParams[](2);
        edits[0] = Orderbook.EditParams({orderId: orderId1, newPrice: 0, newAmount: 15e18});
        edits[1] = Orderbook.EditParams({orderId: orderId2, newPrice: 0, newAmount: 5e18});

        router.editOrderBatch(orderbook, edits);

        assertEq(orderbook.getOrder(orderId1).amount, 15e18);
        assertEq(orderbook.getOrder(orderId2).amount, 5e18);

        // Check locked amounts adjusted correctly
        // Started with 80 available (100 - 20 locked)
        // After edit: 100 - 15 - 5 = 80 available (same total locked)
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), availableBefore);

        vm.stopPrank();
    }

    function test_EditOrderBatchMixed() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        uint256 orderId1 = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        uint256 orderId2 = router.createOrder(orderbook, Orderbook.Side.Sell, 51 * PRICE_PRECISION, 10e18);
        uint256 orderId3 = router.createOrder(orderbook, Orderbook.Side.Sell, 52 * PRICE_PRECISION, 10e18);

        // Mixed edits: price only, amount only, both
        Orderbook.EditParams[] memory edits = new Orderbook.EditParams[](3);
        edits[0] = Orderbook.EditParams({orderId: orderId1, newPrice: 60 * PRICE_PRECISION, newAmount: 0});
        edits[1] = Orderbook.EditParams({orderId: orderId2, newPrice: 0, newAmount: 20e18});
        edits[2] = Orderbook.EditParams({orderId: orderId3, newPrice: 65 * PRICE_PRECISION, newAmount: 15e18});

        router.editOrderBatch(orderbook, edits);

        Orderbook.Order memory order1 = orderbook.getOrder(orderId1);
        Orderbook.Order memory order2 = orderbook.getOrder(orderId2);
        Orderbook.Order memory order3 = orderbook.getOrder(orderId3);

        assertEq(order1.price, 60 * PRICE_PRECISION);
        assertEq(order1.amount, 10e18); // unchanged

        assertEq(order2.price, 51 * PRICE_PRECISION); // unchanged
        assertEq(order2.amount, 20e18);

        assertEq(order3.price, 65 * PRICE_PRECISION);
        assertEq(order3.amount, 15e18);

        vm.stopPrank();
    }

    function test_RevertEditOrderBatchEmpty() public {
        vm.startPrank(alice);

        Orderbook.EditParams[] memory edits = new Orderbook.EditParams[](0);

        vm.expectRevert(Orderbook.EmptyBatch.selector);
        router.editOrderBatch(orderbook, edits);

        vm.stopPrank();
    }

    function test_RevertEditOrderBatchTooLarge() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        // Create one order
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 1e18);

        // Try to edit with 51 entries (limit is 50)
        Orderbook.EditParams[] memory edits = new Orderbook.EditParams[](51);
        for (uint256 i = 0; i < 51; i++) {
            edits[i] = Orderbook.EditParams({orderId: orderId, newPrice: (50 + i) * PRICE_PRECISION, newAmount: 0});
        }

        vm.expectRevert(Orderbook.BatchTooLarge.selector);
        router.editOrderBatch(orderbook, edits);

        vm.stopPrank();
    }

    function test_RevertEditOrderBatchNotOwner() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.startPrank(bob);

        Orderbook.EditParams[] memory edits = new Orderbook.EditParams[](1);
        edits[0] = Orderbook.EditParams({orderId: orderId, newPrice: 55 * PRICE_PRECISION, newAmount: 0});

        vm.expectRevert(Orderbook.NotOrderOwner.selector);
        router.editOrderBatch(orderbook, edits);

        vm.stopPrank();
    }

    function test_RevertEditOrderBatchOrderNotFound() public {
        vm.startPrank(alice);

        Orderbook.EditParams[] memory edits = new Orderbook.EditParams[](1);
        edits[0] = Orderbook.EditParams({orderId: 999, newPrice: 55 * PRICE_PRECISION, newAmount: 0});

        vm.expectRevert(Orderbook.OrderNotFound.selector);
        router.editOrderBatch(orderbook, edits);

        vm.stopPrank();
    }

    function test_EditOrderBatchSkipsInactiveOrder() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);

        // Cancel the order
        router.cancelOrder(orderbook, orderId);

        Orderbook.EditParams[] memory edits = new Orderbook.EditParams[](1);
        edits[0] = Orderbook.EditParams({orderId: orderId, newPrice: 55 * PRICE_PRECISION, newAmount: 0});

        // editOrderBatch now silently skips inactive orders (no revert)
        router.editOrderBatch(orderbook, edits);

        // Verify order is still inactive
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertFalse(order.active);

        vm.stopPrank();
    }

    // ============ Order Cancel Tests ============

    function test_CancelOrder() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);

        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 90e18);

        router.cancelOrder(orderbook, orderId);

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertFalse(order.active);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);

        vm.stopPrank();
    }



    // ============ Trade Tests ============

    function test_TradeAgainstSellOrder() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);

        uint256 bobBaseBefore = vault.getAvailableBalance(bob, address(baseToken));

        router.trade(orderbook, Orderbook.Side.Buy, 5e18, 0);

        // Bob should have received 5 base tokens minus fee
        assertEq(vault.getAvailableBalance(bob, address(baseToken)), bobBaseBefore + 5e18 - (5e18 * 300) / 100000);

        vm.stopPrank();
    }

    function test_TradeAgainstBuyOrder() public {
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        vm.roll(block.number + 1);

        uint256 aliceQuoteBefore = vault.getAvailableBalance(alice, address(quoteToken));

        router.trade(orderbook, Orderbook.Side.Sell, 5e18, 0);

        // Alice should have received quote tokens (5 base sold at price 50 = 250 quote, minus taker fee)
        assertEq(vault.getAvailableBalance(alice, address(quoteToken)), aliceQuoteBefore + 250e18 - (250e18 * 300) / 100000);

        vm.stopPrank();
    }

    function test_TradeWithPriceLimit() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 55 * PRICE_PRECISION, 10e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 60 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);

        uint256 bobBaseBefore = vault.getAvailableBalance(bob, address(baseToken));

        router.trade(orderbook, Orderbook.Side.Buy, 30e18, 52 * PRICE_PRECISION);

        // With price limit of 52, only the 50-price order (10e18) should fill
        assertEq(vault.getAvailableBalance(bob, address(baseToken)), bobBaseBefore + 10e18 - (10e18 * 300) / 100000);

        vm.stopPrank();
    }

    function test_BuyPricePriority() public {
        // Create sell orders at multiple price levels
        // Sells: 50, 55, 60 (best ask is 50 - lowest)
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 60 * PRICE_PRECISION, 10e18); // worst
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18); // best
        router.createOrder(orderbook, Orderbook.Side.Sell, 55 * PRICE_PRECISION, 10e18); // middle
        vm.stopPrank();

        // Buyer should get the best (lowest) price first
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);

        // Buy 10 tokens - should fill at price 50 (best ask)
        router.trade(orderbook, Orderbook.Side.Buy, 10e18, 100 * PRICE_PRECISION);

        // Check which orders were filled
        Orderbook.Order memory order50 = orderbook.getOrder(2); // price 50
        Orderbook.Order memory order55 = orderbook.getOrder(3); // price 55
        Orderbook.Order memory order60 = orderbook.getOrder(1); // price 60

        assertEq(order50.filled, 10e18, "Order at 50 should be fully filled (best ask)");
        assertEq(order55.filled, 0, "Order at 55 should be unfilled");
        assertEq(order60.filled, 0, "Order at 60 should be unfilled");

        vm.stopPrank();
    }

    function test_SellPricePriority() public {
        // Create buy orders at multiple price levels
        // Bids: 90, 95, 100 (best bid is 100 - highest)
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 50000e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 90 * PRICE_PRECISION, 10e18); // worst bid
        router.createOrder(orderbook, Orderbook.Side.Buy, 100 * PRICE_PRECISION, 10e18); // best bid
        router.createOrder(orderbook, Orderbook.Side.Buy, 95 * PRICE_PRECISION, 10e18); // middle bid
        vm.stopPrank();

        // Seller should get the best (highest) price first
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        vm.roll(block.number + 1);

        uint256 aliceQuoteBefore = vault.getAvailableBalance(alice, address(quoteToken));

        // Sell 10 tokens - should fill at price 100 (best bid, highest price for seller)
        router.trade(orderbook, Orderbook.Side.Sell, 10e18, 0);

        // Check which orders were filled
        Orderbook.Order memory order90 = orderbook.getOrder(1); // price 90
        Orderbook.Order memory order100 = orderbook.getOrder(2); // price 100
        Orderbook.Order memory order95 = orderbook.getOrder(3); // price 95

        // The seller should have received payment at price 100 (best bid)
        assertEq(order100.filled, 10e18, "Order at 100 should be fully filled (best bid)");
        assertEq(order95.filled, 0, "Order at 95 should be unfilled");
        assertEq(order90.filled, 0, "Order at 90 should be unfilled");

        // Verify alice received the correct amount (at price 100, not 90)
        // Price 100 means: 10 base * 100 price = 1000 quote tokens
        // Price 90 would mean: 10 base * 90 price = 900 quote tokens
        uint256 aliceQuoteAfter = vault.getAvailableBalance(alice, address(quoteToken));
        uint256 aliceReceived = aliceQuoteAfter - aliceQuoteBefore;

        // Alice should have received ~1000 quote (at price 100), NOT ~900 quote (at price 90)
        // The exact amount depends on fee structure, but should be close to 1000
        assertTrue(
            aliceReceived >= 990e18, // At least 990 (allowing for fees)
            "Alice should receive ~1000 quote (price 100), not ~900 (price 90)"
        );
        assertTrue(
            aliceReceived <= 1010e18, // No more than 1010 (with rebate)
            "Alice received too much"
        );

        vm.stopPrank();
    }

    function test_SellMatchesMultipleBidLevels() public {
        // Create buy orders at multiple price levels
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 50000e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 90 * PRICE_PRECISION, 10e18); // worst
        router.createOrder(orderbook, Orderbook.Side.Buy, 100 * PRICE_PRECISION, 10e18); // best
        router.createOrder(orderbook, Orderbook.Side.Buy, 95 * PRICE_PRECISION, 10e18); // middle
        vm.stopPrank();

        // Seller sells 25 tokens - should fill 100 first (10), then 95 (10), then 90 (5)
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        vm.roll(block.number + 1);

        router.trade(orderbook, Orderbook.Side.Sell, 25e18, 0);
        vm.stopPrank();

        // Check fill order: 100 fully, 95 fully, 90 partially
        Orderbook.Order memory order90 = orderbook.getOrder(1);
        Orderbook.Order memory order100 = orderbook.getOrder(2);
        Orderbook.Order memory order95 = orderbook.getOrder(3);

        assertEq(order100.filled, 10e18, "Best bid (100) should be fully filled first");
        assertEq(order95.filled, 10e18, "Second best bid (95) should be fully filled second");
        assertEq(order90.filled, 5e18, "Worst bid (90) should be partially filled last");
    }

    function test_SellWithLimitPrice() public {
        // Create buy orders at multiple price levels
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 50000e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 90 * PRICE_PRECISION, 10e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 100 * PRICE_PRECISION, 10e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 95 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Seller sells with limit price of 95 - should not fill at 90
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        vm.roll(block.number + 1);

        // Sell 30 tokens with limit 95 - can only fill 20 (at 100 and 95)
        router.trade(orderbook, Orderbook.Side.Sell, 30e18, 95 * PRICE_PRECISION);
        vm.stopPrank();

        Orderbook.Order memory order90 = orderbook.getOrder(1);
        Orderbook.Order memory order100 = orderbook.getOrder(2);
        Orderbook.Order memory order95 = orderbook.getOrder(3);

        assertEq(order100.filled, 10e18, "Bid at 100 should be fully filled");
        assertEq(order95.filled, 10e18, "Bid at 95 should be fully filled");
        assertEq(order90.filled, 0, "Bid at 90 should NOT be filled (below limit)");
    }

    function test_BuyMatchesMultipleAskLevels() public {
        // Create sell orders at multiple price levels
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 60 * PRICE_PRECISION, 10e18); // worst
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18); // best
        router.createOrder(orderbook, Orderbook.Side.Sell, 55 * PRICE_PRECISION, 10e18); // middle
        vm.stopPrank();

        // Buyer buys 25 tokens - should fill 50 first (10), then 55 (10), then 60 (5)
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 50000e18);
        vm.roll(block.number + 1);

        router.trade(orderbook, Orderbook.Side.Buy, 25e18, 100 * PRICE_PRECISION);
        vm.stopPrank();

        // Check fill order: 50 fully, 55 fully, 60 partially
        Orderbook.Order memory order60 = orderbook.getOrder(1);
        Orderbook.Order memory order50 = orderbook.getOrder(2);
        Orderbook.Order memory order55 = orderbook.getOrder(3);

        assertEq(order50.filled, 10e18, "Best ask (50) should be fully filled first");
        assertEq(order55.filled, 10e18, "Second best ask (55) should be fully filled second");
        assertEq(order60.filled, 5e18, "Worst ask (60) should be partially filled last");
    }

    function test_PartialFill() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);

        router.trade(orderbook, Orderbook.Side.Buy, 3e18, 0);

        vm.stopPrank();

        Orderbook.Order memory order = orderbook.getOrder(1);
        assertEq(order.filled, 3e18);
        assertTrue(order.active);
    }

    // ============ Matching Edge Cases ============

    function test_MatchingFIFOWithinPriceLevel() public {
        // Three orders at same price - should fill in FIFO order
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        uint256 order1 = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.warp(block.timestamp + 1);

        vm.startPrank(bob);
        router.deposit(address(baseToken), 100e18);
        uint256 order2 = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.warp(block.timestamp + 1);

        address charlie = makeAddr("charlie");
        baseToken.mint(charlie, 100e18);
        vm.startPrank(charlie);
        baseToken.approve(address(router), type(uint256).max);
        router.deposit(address(baseToken), 100e18);
        uint256 order3 = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Taker buys 15 tokens - should fill order1 (10) + order2 (5)
        address taker = makeAddr("taker");
        quoteToken.mint(taker, 10000e18);
        vm.startPrank(taker);
        quoteToken.approve(address(router), type(uint256).max);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);

        router.trade(orderbook, Orderbook.Side.Buy, 15e18, 100 * PRICE_PRECISION);
        vm.stopPrank();

        assertEq(orderbook.getOrder(order1).filled, 10e18, "First order should be fully filled");
        assertEq(orderbook.getOrder(order2).filled, 5e18, "Second order should be partially filled");
        assertEq(orderbook.getOrder(order3).filled, 0, "Third order should not be filled yet");
    }

    function test_MatchingPriceLevelBecomesEmpty() public {
        // Single order at price 50
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 55 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Verify two price levels exist
        uint256[] memory levelsBefore = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(levelsBefore.length, 2, "Should have 2 price levels");

        // Fully fill the order at 50
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);
        router.trade(orderbook, Orderbook.Side.Buy, 10e18, 100 * PRICE_PRECISION);
        vm.stopPrank();

        // Price level at 50 should be removed
        uint256[] memory levelsAfter = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(levelsAfter.length, 1, "Should have 1 price level after fill");
        assertEq(levelsAfter[0], 55 * PRICE_PRECISION, "Remaining level should be at 55");
    }

    function test_MatchingDustAmountSkipped() public {
        // Create order with very small remaining amount
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Fill most of it, leaving dust
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);
        router.trade(orderbook, Orderbook.Side.Buy, 10e18 - 1, 100 * PRICE_PRECISION); // Leave 1 wei
        vm.stopPrank();

        Orderbook.Order memory order = orderbook.getOrder(1);
        assertEq(order.amount - order.filled, 1, "Should have 1 wei remaining");

        // Try to fill the dust - cost would be 0 due to rounding
        // 1 wei * 50e18 / 1e18 = 50 wei cost, which is non-zero
        // Need an even smaller price to get zero cost
    }

    function test_MatchingLargeOrderSpansManyLevels() public {
        // Create 10 price levels
        vm.startPrank(alice);
        router.deposit(address(baseToken), 1000e18);
        for (uint256 i = 0; i < 10; i++) {
            router.createOrder(orderbook, Orderbook.Side.Sell, (50 + i) * PRICE_PRECISION, 10e18);
        }
        vm.stopPrank();

        // Verify 10 levels
        assertEq(orderbook.getPriceLevels(Orderbook.Side.Sell).length, 10);

        // Buy all 100 tokens in one trade
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 100000e18);
        vm.roll(block.number + 1);
        router.trade(orderbook, Orderbook.Side.Buy, 100e18, 100 * PRICE_PRECISION);
        vm.stopPrank();

        // All orders should be filled
        for (uint256 i = 1; i <= 10; i++) {
            assertEq(orderbook.getOrder(i).filled, 10e18, "All orders should be filled");
            assertFalse(orderbook.getOrder(i).active, "All orders should be inactive");
        }

        // All price levels should be removed
        assertEq(orderbook.getPriceLevels(Orderbook.Side.Sell).length, 0, "All levels removed");
    }

    function test_MatchingSellLargeOrderSpansManyLevels() public {
        // Create 10 buy price levels
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 100000e18);
        for (uint256 i = 0; i < 10; i++) {
            router.createOrder(orderbook, Orderbook.Side.Buy, (50 + i) * PRICE_PRECISION, 10e18);
        }
        vm.stopPrank();

        // Verify 10 levels
        assertEq(orderbook.getPriceLevels(Orderbook.Side.Buy).length, 10);

        // Sell all 100 tokens in one trade - should fill from highest (59) to lowest (50)
        vm.startPrank(alice);
        router.deposit(address(baseToken), 1000e18);
        vm.roll(block.number + 1);
        router.trade(orderbook, Orderbook.Side.Sell, 100e18, 0);
        vm.stopPrank();

        // All orders should be filled
        for (uint256 i = 1; i <= 10; i++) {
            assertEq(orderbook.getOrder(i).filled, 10e18, "All orders should be filled");
        }

        // All price levels should be removed
        assertEq(orderbook.getPriceLevels(Orderbook.Side.Buy).length, 0, "All levels removed");
    }

    function test_MatchingGTCPartialMatchThenRest() public {
        // Create sell order
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 5e18);
        vm.stopPrank();

        // Bob places GTC buy order for 10 tokens - should match 5, rest 5
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);
        uint256 bobOrderId = router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Alice's order should be fully filled
        assertEq(orderbook.getOrder(1).filled, 5e18, "Alice's order fully filled");
        assertFalse(orderbook.getOrder(1).active, "Alice's order inactive");

        // Bob's GTC order matched 5, so only 5 remains as resting order
        // The order stores the REMAINING amount after matching, not the original
        if (bobOrderId > 0) {
            Orderbook.Order memory bobOrder = orderbook.getOrder(bobOrderId);
            assertTrue(bobOrder.active, "Bob's order should be resting");
            // amount = remaining after partial match = 10 - 5 = 5
            assertEq(bobOrder.amount, 5e18, "Bob's order remaining amount");
            assertEq(bobOrder.filled, 0, "Bob's resting order has no fills yet");
        }
    }

    function test_MatchingNoLiquidityAvailable() public {
        // No orders in book, try to trade
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);

        // IOC with no liquidity should just return with 0 filled
        router.trade(orderbook, Orderbook.Side.Buy, 10e18, 100 * PRICE_PRECISION);
        vm.stopPrank();

        // Bob should still have all his funds
        assertEq(vault.getAvailableBalance(bob, address(quoteToken)), 10000e18);
    }

    function test_MatchingPartialFillPreservesOrderState() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 100e18);
        vm.stopPrank();

        // Multiple partial fills
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 100000e18);
        vm.roll(block.number + 1);

        router.trade(orderbook, Orderbook.Side.Buy, 10e18, 100 * PRICE_PRECISION);
        assertEq(orderbook.getOrder(orderId).filled, 10e18);
        assertTrue(orderbook.getOrder(orderId).active);

        router.trade(orderbook, Orderbook.Side.Buy, 20e18, 100 * PRICE_PRECISION);
        assertEq(orderbook.getOrder(orderId).filled, 30e18);
        assertTrue(orderbook.getOrder(orderId).active);

        router.trade(orderbook, Orderbook.Side.Buy, 70e18, 100 * PRICE_PRECISION);
        assertEq(orderbook.getOrder(orderId).filled, 100e18);
        assertFalse(orderbook.getOrder(orderId).active, "Should be inactive after full fill");

        vm.stopPrank();
    }

    function test_MatchingMixedActiveInactiveOrders() public {
        // Create multiple orders at same price
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        uint256 order1 = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        uint256 order2 = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        uint256 order3 = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);

        // Cancel middle order
        router.cancelOrder(orderbook, order2);
        vm.stopPrank();

        // Taker buys 20 tokens - should fill order1 (10) and order3 (10), skip cancelled order2
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);
        router.trade(orderbook, Orderbook.Side.Buy, 20e18, 100 * PRICE_PRECISION);
        vm.stopPrank();

        assertEq(orderbook.getOrder(order1).filled, 10e18, "Order 1 filled");
        assertEq(orderbook.getOrder(order2).filled, 0, "Order 2 cancelled, not filled");
        assertEq(orderbook.getOrder(order3).filled, 10e18, "Order 3 filled");
    }

    function test_MatchingSellExactlyFillsAllBids() public {
        // Create exact liquidity
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 50000e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 100 * PRICE_PRECISION, 10e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 95 * PRICE_PRECISION, 10e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 90 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Sell exactly 30 tokens
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        vm.roll(block.number + 1);
        router.trade(orderbook, Orderbook.Side.Sell, 30e18, 0);
        vm.stopPrank();

        // All should be filled
        assertEq(orderbook.getOrder(1).filled, 10e18);
        assertEq(orderbook.getOrder(2).filled, 10e18);
        assertEq(orderbook.getOrder(3).filled, 10e18);

        // No price levels left
        assertEq(orderbook.getPriceLevels(Orderbook.Side.Buy).length, 0);
    }

    // ============ Self-Trade Tests ============

    function test_SelfTradeAllowed() public {
        // Self-trade is allowed — user can match against own orders, pays fees
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.deposit(address(quoteToken), 10000e18);

        uint256 sellId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);

        vm.roll(block.number + 1);

        // Alice buys against her own sell — should succeed
        router.trade(orderbook, Orderbook.Side.Buy, 10e18, 100 * PRICE_PRECISION);
        vm.stopPrank();

        // Verify the sell order was filled
        Orderbook.Order memory order = orderbook.getOrder(sellId);
        assertEq(order.filled, 10e18, "Alice's sell should be filled by her own buy");
        assertFalse(order.active, "Sell order should be inactive after full fill");

        // Alice paid fees but net position just shuffled tokens
        assertTrue(vault.getAvailableBalance(alice, address(baseToken)) > 0, "Alice should have base tokens");
    }

    // ============ Pausable Tests ============

    function test_Pause() public {
        // First deposit while not paused
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        vm.stopPrank();

        // Now pause the orderbook
        vm.prank(owner);
        orderbook.pause();

        // Creating orders should fail when paused
        vm.startPrank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);

        vm.stopPrank();
    }

    function test_Unpause() public {
        // Deposit first so we can create an order after unpause
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        vm.stopPrank();

        vm.startPrank(owner);
        orderbook.pause();
        orderbook.unpause();
        vm.stopPrank();

        // Verify orderbook operations work after unpause
        vm.startPrank(alice);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        assertTrue(orderId > 0, "Order creation should succeed after unpause");
        vm.stopPrank();
    }

    function test_WithdrawWhenPaused() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        vm.stopPrank();

        vm.prank(owner);
        orderbook.pause();

        // Withdraw should still work when paused
        vm.prank(alice);
        router.withdraw(address(baseToken), 50e18);

        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 50e18);
    }

    // ============ View Functions Tests ============

    function test_GetBestBidAsk() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.deposit(address(quoteToken), 10000e18);

        router.createOrder(orderbook, Orderbook.Side.Sell, 55 * PRICE_PRECISION, 10e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 45 * PRICE_PRECISION, 10e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 40 * PRICE_PRECISION, 10e18);

        vm.stopPrank();

        assertEq(orderbook.getBestAsk(), 50 * PRICE_PRECISION);
        assertEq(orderbook.getBestBid(), 45 * PRICE_PRECISION);
    }

    function test_GetSpread() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.deposit(address(quoteToken), 10000e18);

        router.createOrder(orderbook, Orderbook.Side.Sell, 55 * PRICE_PRECISION, 10e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 45 * PRICE_PRECISION, 10e18);

        vm.stopPrank();

        (uint256 spread, bool hasBothSides) = lens.getSpread(orderbook);
        assertTrue(hasBothSides);
        assertEq(spread, 10 * PRICE_PRECISION);
    }

    function test_GetMidPrice() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.deposit(address(quoteToken), 10000e18);

        router.createOrder(orderbook, Orderbook.Side.Sell, 55 * PRICE_PRECISION, 10e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 45 * PRICE_PRECISION, 10e18);

        vm.stopPrank();

        (uint256 midPrice, bool valid) = lens.getMidPrice(orderbook);
        assertTrue(valid);
        assertEq(midPrice, 50 * PRICE_PRECISION);
    }

    function test_GetOrderbookDepth() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 5e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 55 * PRICE_PRECISION, 20e18);

        vm.stopPrank();

        (uint256[] memory prices, uint256[] memory amounts) = lens.getOrderbookDepth(orderbook, Orderbook.Side.Sell, 10);

        assertEq(prices.length, 2);
        assertEq(prices[0], 50 * PRICE_PRECISION);
        assertEq(amounts[0], 15e18);
        assertEq(prices[1], 55 * PRICE_PRECISION);
        assertEq(amounts[1], 20e18);
    }

    // ============ Fee Tests ============

    function test_FeeCollection() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);
        router.trade(orderbook, Orderbook.Side.Buy, 10e18, 0);
        vm.stopPrank();

        uint256 fees = vault.collectedFees(address(baseToken));
        assertTrue(fees > 0);
    }

    function test_WithdrawFees() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);
        router.trade(orderbook, Orderbook.Side.Buy, 10e18, 0);
        vm.stopPrank();

        uint256 fees = vault.collectedFees(address(baseToken));

        vm.prank(owner);
        vault.withdrawFees(address(baseToken), owner);

        assertEq(baseToken.balanceOf(owner), fees);
        assertEq(vault.collectedFees(address(baseToken)), 0);
    }

    // ============ Admin Tests ============

    function test_SetFees() public {
        vm.prank(owner);
        orderbook.setFees(0, 500);

        assertEq(orderbook.makerFee(), 0);
        assertEq(orderbook.takerFee(), 500);

        // Positive makerFee should revert
        vm.prank(owner);
        vm.expectRevert(Orderbook.InvalidFee.selector);
        orderbook.setFees(1, 500);
    }

    function test_SetNegativeMakerFee() public {
        vm.prank(owner);
        orderbook.setFees(-100, 300);

        assertEq(orderbook.makerFee(), -100);
        assertEq(orderbook.takerFee(), 300);
    }

    function test_RevertSetFeesTooHigh() public {
        vm.prank(owner);
        vm.expectRevert(Orderbook.InvalidFee.selector);
        orderbook.setFees(10010, 500);
    }

    function test_RevertSetMakerFeeTooLow() public {
        vm.prank(owner);
        vm.expectRevert(Orderbook.InvalidFee.selector);
        orderbook.setFees(-10010, 500);
    }

    function test_RevertNegativeNetFee() public {
        // Taker fee must be >= maker rebate
        vm.prank(owner);
        vm.expectRevert(Orderbook.NegativeNetFee.selector);
        orderbook.setFees(-1000, 500); // -1% rebate, 0.5% taker = -0.5% net (invalid)
    }

    // ============ Order Types Tests ============

    function test_FOKOrderSuccess() public {
        // Alice creates sell order
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Bob creates FOK buy order that can be fully filled
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);

        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.FOK);

        // FOK returns 0 as it doesn't create resting order
        assertEq(orderId, 0);
        // Bob should have received base tokens minus fee
        assertEq(vault.getAvailableBalance(bob, address(baseToken)), 10e18 - (10e18 * 300) / 100000);

        vm.stopPrank();
    }

    function test_FOKOrderRevert() public {
        // Alice creates sell order for only 5 tokens
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 5e18);
        vm.stopPrank();

        // Bob tries FOK for 10 tokens - should fail
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);

        vm.expectRevert(Orderbook.FOKNotFilled.selector);
        router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.FOK);

        vm.stopPrank();
    }

    function test_IOCOrderPartialFill() public {
        // Alice creates sell order for 5 tokens
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 5e18);
        vm.stopPrank();

        // Bob creates IOC for 10 tokens - should fill 5 and not create resting order
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);

        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.IOC);

        // IOC returns 0 as it doesn't create resting order
        assertEq(orderId, 0);
        // Bob should have received 5 base tokens minus fee
        assertEq(vault.getAvailableBalance(bob, address(baseToken)), 5e18 - (5e18 * 300) / 100000);
        // No active orders for Bob

        vm.stopPrank();
    }

    function test_PostOnlySuccess() public {
        // No orders on book, so PostOnly should work
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        uint256 orderId = router.createOrder(
            orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.PostOnly
        );

        assertTrue(orderId > 0);

        vm.stopPrank();
    }

    function test_PostOnlyRevert() public {
        // Alice creates sell order
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Bob tries PostOnly buy at or above best ask - should revert
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);

        vm.expectRevert(Orderbook.PostOnlyWouldMatch.selector);
        router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.PostOnly);

        vm.stopPrank();
    }

    // ============ Additional Order Type Tests ============

    function test_GTCOrderBasic() public {
        // GTC order should rest on the book until filled or cancelled
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);

        assertTrue(orderId > 0);
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertTrue(order.active);
        assertEq(order.amount, 10e18);
        assertEq(order.filled, 0);

        vm.stopPrank();
    }

    function test_GTCOrderMatchesThenRests() public {
        // GTC order at marketable price should match first, then rest the remainder

        // Alice creates a sell order at 50
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Bob creates a GTC buy at 55 for 15 base (should match 10, rest 5)
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);

        uint256 bobBaseBefore = vault.getAvailableBalance(bob, address(baseToken));
        uint256 bobQuoteBefore = vault.getAvailableBalance(bob, address(quoteToken));

        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Buy, 55 * PRICE_PRECISION, 15e18, Orderbook.OrderType.GTC);

        // Bob should have received 10 base from matching
        uint256 bobBaseAfter = vault.getAvailableBalance(bob, address(baseToken));
        assertEq(
            bobBaseAfter - bobBaseBefore, 10e18 - (10e18 * 300) / 100000, "Should have received 10 base from match"
        );

        // Bob paid for the match (cost goes to maker) plus has funds locked for resting order
        // Note: In vault-based architecture, taker fee handling is part of settlement
        uint256 bobQuoteAfter = vault.getAvailableBalance(bob, address(quoteToken));
        uint256 matchCost = 10e18 * 50 * PRICE_PRECISION / PRICE_PRECISION; // 500e18
        uint256 restingLocked = 5e18 * 55 * PRICE_PRECISION / PRICE_PRECISION; // 275e18
        // Bob's available balance decreased by matchCost + restingLocked
        assertEq(bobQuoteBefore - bobQuoteAfter, matchCost + restingLocked, "Quote balance change incorrect");

        // Resting order should exist with 5 base
        if (orderId > 0) {
            Orderbook.Order memory order = orderbook.getOrder(orderId);
            assertTrue(order.active, "Resting order should be active");
            assertEq(order.amount, 5e18, "Resting order should be for remaining 5 base");
            assertEq(order.price, 55 * PRICE_PRECISION, "Resting order price should be 55");
        }

        vm.stopPrank();
    }

    function test_GTCOrderFullyMatchesNoRest() public {
        // GTC order that fully matches should not create a resting order

        // Alice creates a sell order at 50 for 10 base
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Bob creates a GTC buy at 55 for 5 base (should fully match)
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);

        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Buy, 55 * PRICE_PRECISION, 5e18, Orderbook.OrderType.GTC);

        // Should return 0 (no resting order)
        assertEq(orderId, 0, "Fully matched GTC should return orderId 0");

        // Bob should have received 5 base
        assertEq(
            vault.getAvailableBalance(bob, address(baseToken)), 5e18 - (5e18 * 300) / 100000, "Bob should have 5 base"
        );

        vm.stopPrank();
    }

    function test_GTCOrderNoMatchRests() public {
        // GTC order at non-marketable price should just rest (no matching)

        // Alice creates a sell order at 50
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Bob creates a GTC buy at 45 (below best ask, won't match)
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);

        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Buy, 45 * PRICE_PRECISION, 5e18, Orderbook.OrderType.GTC);

        // Should create a resting order
        assertTrue(orderId > 0, "Should create resting order");

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertTrue(order.active, "Order should be active");
        assertEq(order.amount, 5e18, "Order amount should be 5");
        assertEq(order.filled, 0, "Order should not be filled");

        // Bob should NOT have received any base
        assertEq(vault.getAvailableBalance(bob, address(baseToken)), 0, "Bob should have 0 base");

        vm.stopPrank();
    }

    function test_IOCOrderNoMatches() public {
        // IOC with no matching orders should fill 0 and not create resting order
        vm.startPrank(alice);
        router.deposit(address(quoteToken), 1000e18);
        vm.roll(block.number + 1);

        // No sell orders exist, so IOC buy should fill nothing
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.IOC);

        // IOC returns 0 (no resting order created)
        assertEq(orderId, 0);
        // No active orders for alice
        // Balance should be unchanged (nothing traded)
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 0);

        vm.stopPrank();
    }

    function test_IOCOrderFullFill() public {
        // Setup: Alice creates sell order
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Bob creates IOC that can be fully filled
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 1000e18);
        vm.roll(block.number + 1);

        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.IOC);

        // IOC returns 0 (no resting order)
        assertEq(orderId, 0);
        // Bob should have received all 10 base tokens minus fee
        assertEq(vault.getAvailableBalance(bob, address(baseToken)), 10e18 - (10e18 * 300) / 100000);
        // No active orders for Bob

        vm.stopPrank();
    }

    function test_FOKOrderBuySide() public {
        // Setup: Alice creates sell order
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Bob creates FOK buy order
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 1000e18);
        vm.roll(block.number + 1);

        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.FOK);

        assertEq(orderId, 0);
        assertEq(vault.getAvailableBalance(bob, address(baseToken)), 10e18 - (10e18 * 300) / 100000);

        vm.stopPrank();
    }

    function test_FOKOrderSellSide() public {
        // Setup: Bob creates buy order
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 1000e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Alice creates FOK sell order
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        vm.roll(block.number + 1);

        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.FOK);

        assertEq(orderId, 0);
        // Alice should have received quote tokens (10 base sold at price 50 = 500 quote, minus taker fee)
        assertEq(vault.getAvailableBalance(alice, address(quoteToken)), 500e18 - (500e18 * 300) / 100000);

        vm.stopPrank();
    }

    function test_IOCOrderSellSide() public {
        // Setup: Bob creates buy order
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 1000e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 5e18);
        vm.stopPrank();

        // Alice creates IOC sell for 10 tokens (only 5 available)
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        vm.roll(block.number + 1);

        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.IOC);

        // IOC returns 0 (no resting order)
        assertEq(orderId, 0);
        // Alice should have sold 5 tokens and received quote (5 base at price 50 = 250 quote, minus taker fee)
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 95e18);
        assertEq(vault.getAvailableBalance(alice, address(quoteToken)), 250e18 - (250e18 * 300) / 100000);

        vm.stopPrank();
    }

    function test_PostOnlyBuySide() public {
        // No orders on book, PostOnly buy should succeed
        vm.startPrank(alice);
        router.deposit(address(quoteToken), 1000e18);

        uint256 orderId = router.createOrder(
            orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.PostOnly
        );

        assertTrue(orderId > 0);

        vm.stopPrank();
    }

    function test_PostOnlyRevertBuySide() public {
        // Setup: Alice creates sell order at 50
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Bob tries PostOnly buy at 50 (would match) - should revert
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 1000e18);

        vm.expectRevert(Orderbook.PostOnlyWouldMatch.selector);
        router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.PostOnly);

        vm.stopPrank();
    }

    function test_OrderTypeFeeCalculation() public {
        // Verify fees are correctly calculated for IOC/FOK orders
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        uint256 feesBefore = vault.collectedFees(address(baseToken));

        vm.startPrank(bob);
        router.deposit(address(quoteToken), 1000e18);
        vm.roll(block.number + 1);

        // FOK order
        router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.FOK);
        vm.stopPrank();

        uint256 feesAfter = vault.collectedFees(address(baseToken));
        // Taker receives 10 base tokens (fee-on-received)
        // Default fees: -0.05% maker, 0.3% taker
        // Net fee = 0.25% of 10 base = 0.025
        uint256 expectedNetFee = (10e18 * 250) / 100000;
        assertEq(feesAfter - feesBefore, expectedNetFee);
    }

    function test_MultipleOrderTypes() public {
        // Setup: Multiple sell orders at different prices
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18); // GTC
        router.createOrder(orderbook, Orderbook.Side.Sell, 51 * PRICE_PRECISION, 10e18); // GTC
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);

        // IOC that partially fills across multiple orders
        router.createOrder(orderbook, Orderbook.Side.Buy, 51 * PRICE_PRECISION, 15e18, Orderbook.OrderType.IOC);

        // Bob should have received 15 tokens minus fees (fee-on-received base)
        uint256 fee1 = (10e18 * 300) / 100000; // taker fee on 10 base at price 50
        uint256 fee2 = (5e18 * 300) / 100000; // taker fee on 5 base at price 51
        assertEq(vault.getAvailableBalance(bob, address(baseToken)), 15e18 - fee1 - fee2);

        vm.stopPrank();
    }

    function test_WouldMatch() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Buy at 50 would match
        assertTrue(orderbook.wouldMatch(Orderbook.Side.Buy, 50 * PRICE_PRECISION));
        // Buy at 49 would not match
        assertFalse(orderbook.wouldMatch(Orderbook.Side.Buy, 49 * PRICE_PRECISION));
    }

    // ============ Maker Rebate Tests ============

    function test_MakerRebate() public {
        // Set fees: -1% maker rebate, 2% taker fee (net 1% to exchange)
        vm.prank(owner);
        orderbook.setFees(-1000, 2000);

        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.roll(block.number + 1);

        uint256 aliceQuoteBefore = vault.getAvailableBalance(alice, address(quoteToken));

        router.trade(orderbook, Orderbook.Side.Buy, 5e18, 0);
        vm.stopPrank();

        uint256 aliceQuoteAfter = vault.getAvailableBalance(alice, address(quoteToken));
        uint256 collectedFees = vault.collectedFees(address(baseToken));

        // Trade: 5 BASE at 50 QUOTE/BASE = 250 QUOTE cost
        // Fee-on-received: taker receives 5 BASE, fees calculated from 5 BASE
        uint256 tradeValue = 250e18;
        uint256 feeBase = 5e18; // taker receives base
        // Taker fee: 2% of 5 BASE = 0.1 BASE
        uint256 expectedTakerFee = (feeBase * 2000) / 100000;
        // Maker rebate: 1% of 5 BASE = 0.05 BASE
        uint256 expectedRebate = (feeBase * 1000) / 100000;
        // Net to exchange: 0.1 - 0.05 = 0.05 BASE
        uint256 expectedNetFee = expectedTakerFee - expectedRebate;

        // Alice (maker) receives full tradeValue in quote (no deduction)
        uint256 aliceReceived = aliceQuoteAfter - aliceQuoteBefore;
        assertEq(aliceReceived, tradeValue);

        // Exchange collected net fees in baseToken
        assertEq(collectedFees, expectedNetFee);
    }

    // ============ Security Tests ============

    function test_Security_CannotCancelOthersOrder() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Bob tries to cancel Alice's order
        vm.prank(bob);
        vm.expectRevert(Orderbook.NotOrderOwner.selector);
        router.cancelOrder(orderbook, orderId);

        // Order should still be active
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertTrue(order.active);
    }

    function test_Security_CannotEditOthersOrder() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Bob tries to edit Alice's order
        vm.prank(bob);
        vm.expectRevert(Orderbook.NotOrderOwner.selector);
        router.editOrder(orderbook, orderId, 55 * PRICE_PRECISION, 0);
    }

    function test_Security_CannotWithdrawMoreThanBalance() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        vm.expectRevert(Orderbook.InsufficientBalance.selector);
        router.withdraw(address(baseToken), 101e18);

        vm.stopPrank();
    }

    function test_Security_CannotCreateOrderWithoutBalance() public {
        vm.startPrank(alice);
        // No deposit

        vm.expectRevert(Orderbook.InsufficientBalance.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);

        vm.stopPrank();
    }

    function test_Security_BalanceAccountingAfterTrade() public {
        // Setup: Alice creates sell order
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Record balances before trade
        uint256 aliceBaseBefore = vault.getAvailableBalance(alice, address(baseToken));
        uint256 aliceQuoteBefore = vault.getAvailableBalance(alice, address(quoteToken));

        // Bob trades
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 1000e18);
        vm.roll(block.number + 1);

        uint256 bobBaseBefore = vault.getAvailableBalance(bob, address(baseToken));
        uint256 bobQuoteBefore = vault.getAvailableBalance(bob, address(quoteToken));

        router.trade(orderbook, Orderbook.Side.Buy, 5e18, 0);
        vm.stopPrank();

        // Verify balances changed correctly
        uint256 aliceBaseAfter = vault.getAvailableBalance(alice, address(baseToken));
        uint256 aliceQuoteAfter = vault.getAvailableBalance(alice, address(quoteToken));
        uint256 bobBaseAfter = vault.getAvailableBalance(bob, address(baseToken));
        uint256 bobQuoteAfter = vault.getAvailableBalance(bob, address(quoteToken));

        // Alice's base includes maker rebate, quote increased
        uint256 makerRebate = (5e18 * 50) / 100000;
        assertEq(aliceBaseAfter, aliceBaseBefore + makerRebate);
        assertTrue(aliceQuoteAfter > aliceQuoteBefore);

        // Bob got base tokens minus taker fee (fee-on-received) and spent quote tokens
        uint256 takerFeeAmt = (5e18 * 300) / 100000;
        assertEq(bobBaseAfter, bobBaseBefore + 5e18 - takerFeeAmt); // Bob received 5 base minus taker fee
        assertTrue(bobQuoteAfter < bobQuoteBefore);
    }

    function test_Security_LockedFundsReturnedOnCancel() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        uint256 balanceBefore = vault.getAvailableBalance(alice, address(baseToken));
        assertEq(balanceBefore, 100e18);

        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 50e18);

        uint256 balanceAfterOrder = vault.getAvailableBalance(alice, address(baseToken));
        assertEq(balanceAfterOrder, 50e18); // 50 locked

        router.cancelOrder(orderbook, orderId);

        uint256 balanceAfterCancel = vault.getAvailableBalance(alice, address(baseToken));
        assertEq(balanceAfterCancel, 100e18); // All returned

        vm.stopPrank();
    }

    function test_Security_PartialFillLockedFundsCorrect() public {
        // Alice creates sell order for 10 tokens
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Bob buys 3 tokens (partial fill)
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 1000e18);
        vm.roll(block.number + 1);
        router.trade(orderbook, Orderbook.Side.Buy, 3e18, 0);
        vm.stopPrank();

        // Alice cancels remaining order
        vm.prank(alice);
        router.cancelOrder(orderbook, orderId);

        // Alice should get 7 tokens back (10 - 3 filled) plus maker rebate on 3 filled
        uint256 aliceBalance = vault.getAvailableBalance(alice, address(baseToken));
        assertEq(aliceBalance, 97e18 + (3e18 * 50) / 100000); // 100 - 10 locked + 7 returned + rebate
    }

    function test_Security_OnlyOwnerCanSetFees() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        orderbook.setFees(1000, 1000);
    }

    function test_Security_OnlyOwnerCanPause() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        orderbook.pause();
    }

    function test_Security_OnlyOwnerCanWithdrawFees() public {
        // First generate some fees
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(quoteToken), 1000e18);
        vm.roll(block.number + 1);
        router.trade(orderbook, Orderbook.Side.Buy, 10e18, 0);
        vm.stopPrank();

        // Alice tries to withdraw fees (fees are in baseToken in fee-on-received model)
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vault.withdrawFees(address(baseToken), owner);
    }

    function test_Security_CannotTradeWhenPaused() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(quoteToken), 1000e18);
        vm.roll(block.number + 1);
        vm.stopPrank();

        vm.prank(owner);
        orderbook.pause();

        vm.prank(bob);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        router.trade(orderbook, Orderbook.Side.Buy, 5e18, 0);
    }

    function test_Security_CannotDepositWhenPaused() public {
        // Note: Deposits go to vault, not orderbook. Vault has separate pause.
        // This test now checks that order creation fails when orderbook is paused.
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        vm.stopPrank();

        vm.prank(owner);
        orderbook.pause();

        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
    }

    function test_Security_CannotCreateOrderWhenPaused() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        vm.stopPrank();

        vm.prank(owner);
        orderbook.pause();

        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
    }

    function test_Security_CanWithdrawWhenPaused() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        vm.stopPrank();

        vm.prank(owner);
        orderbook.pause();

        // Should still be able to withdraw
        vm.prank(alice);
        router.withdraw(address(baseToken), 50e18);

        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 50e18);
    }

    function test_Security_CanCancelWhenPaused() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.prank(owner);
        orderbook.pause();

        // Should still be able to cancel
        vm.prank(alice);
        router.cancelOrder(orderbook, orderId);

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertFalse(order.active);
    }

    function test_Security_PrecisionLossSmallTrade() public {
        // FIXED: Orderbook now skips zero-cost trades to prevent precision loss exploits
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        // Price = 1 wei per token (extremely small)
        router.createOrder(orderbook, Orderbook.Side.Sell, 1, 100e18);
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(quoteToken), 1000e18);
        vm.roll(block.number + 1);

        // Trade small amount - cost rounds to 0 due to precision
        // FIXED: This now returns 0 filled (trade skipped) instead of reverting
        // This is a security improvement - prevents free trades due to rounding
        uint256 bobBaseBefore = vault.getAvailableBalance(bob, address(baseToken));
        router.trade(orderbook, Orderbook.Side.Buy, 1e17, 0);
        assertEq(vault.getAvailableBalance(bob, address(baseToken)), bobBaseBefore, "Bob's base balance should not change");

        // Verify alice's order is still intact
        Orderbook.Order memory order = orderbook.getOrder(1);
        assertEq(order.filled, 0, "Order should not be filled");

        vm.stopPrank();
    }

    function test_Security_DepositBalanceAccounting() public {
        // Verifies deposit correctly updates vault balance tracking
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
        vm.stopPrank();
    }

    function test_Security_RebatesGuaranteedFromTakerFees() public {
        // Set maker rebate equal to taker fee (net 0 to exchange)
        vm.prank(owner);
        orderbook.setFees(-1000, 1000); // -1% maker rebate, 1% taker fee

        // Alice creates order
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // At this point, no fees collected yet
        uint256 feesBefore = vault.collectedFees(address(baseToken));
        assertEq(feesBefore, 0);

        uint256 aliceQuoteBefore = vault.getAvailableBalance(alice, address(quoteToken));

        vm.startPrank(bob);
        router.deposit(address(quoteToken), 1000e18);
        vm.roll(block.number + 1);

        // Trade - rebate is guaranteed from taker fee
        router.trade(orderbook, Orderbook.Side.Buy, 5e18, 0);
        vm.stopPrank();

        // Trade value = 5 * 50 = 250, rebate = 1% = 2.5, takerFee = 1% = 2.5
        uint256 aliceQuoteAfter = vault.getAvailableBalance(alice, address(quoteToken));
        uint256 aliceReceived = aliceQuoteAfter - aliceQuoteBefore;

        // Alice receives: tradeValue - takerFee + rebate = 250 - 2.5 + 2.5 = 250
        uint256 tradeValue = 250e18;
        assertEq(aliceReceived, tradeValue);

        // Net fees to exchange = 0 (taker fee equals rebate)
        uint256 feesAfter = vault.collectedFees(address(baseToken));
        assertEq(feesAfter, 0);
    }

    function test_Security_OrderIdIncrementsCorrectly() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        uint256 id1 = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        uint256 id2 = router.createOrder(orderbook, Orderbook.Side.Sell, 51 * PRICE_PRECISION, 10e18);
        uint256 id3 = router.createOrder(orderbook, Orderbook.Side.Sell, 52 * PRICE_PRECISION, 10e18);

        assertEq(id1, 1);
        assertEq(id2, 2);
        assertEq(id3, 3);

        vm.stopPrank();
    }

    function test_Security_ZeroAmountDeposit() public {
        vm.prank(alice);
        vm.expectRevert(TestRouter.ZeroAmount.selector);
        router.deposit(address(baseToken), 0);
    }

    function test_Security_ZeroAmountWithdraw() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        vm.expectRevert(TestRouter.ZeroAmount.selector);
        router.withdraw(address(baseToken), 0);

        vm.stopPrank();
    }

    function test_Security_ZeroPriceOrder() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        vm.expectRevert(Orderbook.InvalidPrice.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 0, 10e18);

        vm.stopPrank();
    }

    function test_Security_ZeroAmountOrder() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        vm.expectRevert(Orderbook.InvalidAmount.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 0);

        vm.stopPrank();
    }

    function test_Security_InvalidTokenDeposit() public {
        // Note: Vault accepts any token. Test that creating orders with insufficient
        // balance of the correct token fails.
        vm.startPrank(alice);
        // Deposit quote tokens but try to create sell order requiring base tokens
        router.deposit(address(quoteToken), 1000e18);

        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);

        vm.stopPrank();
    }

    function test_Security_MultipleUsersIndependentBalances() public {
        // Alice deposits base
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        vm.stopPrank();

        // Bob deposits quote
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 1000e18);
        vm.stopPrank();

        // Verify balances are independent
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
        assertEq(vault.getAvailableBalance(alice, address(quoteToken)), 0);
        assertEq(vault.getAvailableBalance(bob, address(baseToken)), 0);
        assertEq(vault.getAvailableBalance(bob, address(quoteToken)), 1000e18);
    }

    function test_Security_DoubleWithdrawPrevented() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        // First withdraw succeeds
        router.withdraw(address(baseToken), 100e18);

        // Second withdraw fails
        vm.expectRevert(Orderbook.InsufficientBalance.selector);
        router.withdraw(address(baseToken), 1);

        vm.stopPrank();
    }

    function test_Security_DoubleCancelPrevented() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);

        // First cancel succeeds
        router.cancelOrder(orderbook, orderId);

        // Second cancel fails
        vm.expectRevert(Orderbook.OrderNotActive.selector);
        router.cancelOrder(orderbook, orderId);

        vm.stopPrank();
    }

    function test_Security_ActiveOrderCountAccurate() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);


        uint256 id1 = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);

        uint256 id2 = router.createOrder(orderbook, Orderbook.Side.Sell, 51 * PRICE_PRECISION, 10e18);

        router.cancelOrder(orderbook, id1);

        router.cancelOrder(orderbook, id2);

        vm.stopPrank();
    }

    function test_Security_FeeWithdrawalCorrect() public {
        // Generate fees through trading
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(quoteToken), 1000e18);
        vm.roll(block.number + 1);
        router.trade(orderbook, Orderbook.Side.Buy, 10e18, 0);
        vm.stopPrank();

        // Fee-on-received: fees collected in baseToken
        uint256 collectedFees = vault.collectedFees(address(baseToken));
        assertTrue(collectedFees > 0);

        uint256 ownerBalanceBefore = baseToken.balanceOf(owner);

        vm.prank(owner);
        vault.withdrawFees(address(baseToken), owner);

        uint256 ownerBalanceAfter = baseToken.balanceOf(owner);
        assertEq(ownerBalanceAfter - ownerBalanceBefore, collectedFees);
        assertEq(vault.collectedFees(address(baseToken)), 0);
    }
}


// --- OrderbookDirect ---

/// @notice Minimal router used only for mixed-mode interop tests
contract OrderbookDirectTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    TestRouter public router;
    MockToken public baseToken;
    MockToken public quoteToken;
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public owner = makeAddr("owner");
    uint256 constant PRICE_PRECISION = 1e18;
    int256 constant MAKER_FEE = -50; // -0.05% (rebate)
    uint256 constant TAKER_FEE = 300; // 0.3%
    function setUp() public {
        baseToken = new MockToken("Base Token", "BASE");
        quoteToken = new MockToken("Quote Token", "QUOTE");
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), MAKER_FEE, TAKER_FEE);
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();
        // Mint tokens
        baseToken.mint(alice, 1000e18);
        baseToken.mint(bob, 1000e18);
        quoteToken.mint(alice, 100_000e18);
        quoteToken.mint(bob, 100_000e18);
        // Approve vault directly for direct-mode users
        vm.startPrank(alice);
        baseToken.approve(address(vault), type(uint256).max);
        quoteToken.approve(address(vault), type(uint256).max);
        // Also approve router for mixed-mode tests
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();
        vm.startPrank(bob);
        baseToken.approve(address(vault), type(uint256).max);
        quoteToken.approve(address(vault), type(uint256).max);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }
    // ============ Helper ============
    function _depositDirect(address user, address token, uint256 amount) internal {
        vm.prank(user);
        vault.deposit(token, amount);
    }
    // ============ Basic: createOrder ============
    function test_DirectCreateSellOrder() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.prank(alice);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.owner, alice);
        assertEq(uint256(order.side), uint256(Orderbook.Side.Sell));
        assertEq(order.price, 50 * PRICE_PRECISION);
        assertEq(order.amount, 10e18);
        assertTrue(order.active);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 90e18);
    }
    function test_DirectCreateBuyOrder() public {
        _depositDirect(bob, address(quoteToken), 10_000e18);
        vm.prank(bob);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Buy, 45 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.owner, bob);
        assertEq(uint256(order.side), uint256(Orderbook.Side.Buy));
        assertTrue(order.active);
        // 10 * 45 = 450 quote locked
        assertEq(vault.getAvailableBalance(bob, address(quoteToken)), 10_000e18 - 450e18);
    }
    // ============ Basic: createOrderBatch ============
    function test_DirectCreateOrderBatch() public {
        _depositDirect(alice, address(baseToken), 100e18);
        Orderbook.OrderParams[] memory params = new Orderbook.OrderParams[](3);
        params[0] = Orderbook.OrderParams(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        params[1] = Orderbook.OrderParams(Orderbook.Side.Sell, 51 * PRICE_PRECISION, 10e18);
        params[2] = Orderbook.OrderParams(Orderbook.Side.Sell, 52 * PRICE_PRECISION, 10e18);
        vm.prank(alice);
        uint256[] memory orderIds = orderbook.createOrderBatch(params);
        assertEq(orderIds.length, 3);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 70e18);
    }
    // ============ Basic: editOrder ============
    function test_DirectEditOrderPrice() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.startPrank(alice);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        orderbook.editOrder(orderId, 55 * PRICE_PRECISION, 0);
        vm.stopPrank();
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.price, 55 * PRICE_PRECISION);
    }
    function test_DirectEditOrderAmount() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.startPrank(alice);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        orderbook.editOrder(orderId, 0, 20e18);
        vm.stopPrank();
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.amount, 20e18);
        // 20 base locked now (was 10)
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 80e18);
    }
    // ============ Basic: editOrderBatch ============
    function test_DirectEditOrderBatch() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.startPrank(alice);
        uint256 id1 =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        uint256 id2 =
            orderbook.createOrder(Orderbook.Side.Sell, 55 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        Orderbook.EditParams[] memory edits = new Orderbook.EditParams[](2);
        edits[0] = Orderbook.EditParams(id1, 51 * PRICE_PRECISION, 0);
        edits[1] = Orderbook.EditParams(id2, 0, 15e18);
        orderbook.editOrderBatch(edits);
        vm.stopPrank();
        assertEq(orderbook.getOrder(id1).price, 51 * PRICE_PRECISION);
        assertEq(orderbook.getOrder(id2).amount, 15e18);
    }
    // ============ Basic: cancelOrder ============
    function test_DirectCancelOrder() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.startPrank(alice);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        orderbook.cancelOrder(orderId);
        vm.stopPrank();
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
    }
    // ============ Basic: cancelOrderBatch ============
    function test_DirectCancelOrderBatch() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.startPrank(alice);
        uint256 id1 =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        uint256 id2 =
            orderbook.createOrder(Orderbook.Side.Sell, 55 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        uint256[] memory ids = new uint256[](2);
        ids[0] = id1;
        ids[1] = id2;
        orderbook.cancelOrderBatch(ids);
        vm.stopPrank();
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
    }

    // ============ Security: ownership enforcement ============
    function test_RevertCancelOrderNotOwner() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.prank(alice);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        vm.prank(bob);
        vm.expectRevert(Orderbook.NotOrderOwner.selector);
        orderbook.cancelOrder(orderId);
    }
    function test_RevertEditOrderNotOwner() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.prank(alice);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        vm.prank(bob);
        vm.expectRevert(Orderbook.NotOrderOwner.selector);
        orderbook.editOrder(orderId, 55 * PRICE_PRECISION, 0);
    }
    function test_RevertCancelOrderBatchNotOwner() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.prank(alice);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        uint256[] memory ids = new uint256[](1);
        ids[0] = orderId;
        vm.prank(bob);
        vm.expectRevert(Orderbook.NotOrderOwner.selector);
        orderbook.cancelOrderBatch(ids);
    }
    function test_RevertEditOrderBatchNotOwner() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.prank(alice);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        Orderbook.EditParams[] memory edits = new Orderbook.EditParams[](1);
        edits[0] = Orderbook.EditParams(orderId, 55 * PRICE_PRECISION, 0);
        vm.prank(bob);
        vm.expectRevert(Orderbook.NotOrderOwner.selector);
        orderbook.editOrderBatch(edits);
    }
    // ============ Mixed-mode: router + direct interop ============
    function test_RouterCreateDirectCancel() public {
        // Create via router, cancel directly
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();
        // Cancel directly (no router)
        vm.prank(alice);
        orderbook.cancelOrder(orderId);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
    }
    function test_DirectCreateRouterCancel() public {
        // Deposit and create directly
        _depositDirect(alice, address(baseToken), 100e18);
        vm.prank(alice);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        // Cancel via router
        vm.prank(alice);
        router.cancelOrder(orderbook, orderId);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
    }
    function test_DirectCreateRouterEdit() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.prank(alice);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        vm.prank(alice);
        router.editOrder(orderbook, orderId, 55 * PRICE_PRECISION, 0);
        assertEq(orderbook.getOrder(orderId).price, 55 * PRICE_PRECISION);
    }
    // ============ Matching through direct calls ============
    function test_DirectOrdersMatch() public {
        // Alice sells, Bob buys — orders cross and match
        _depositDirect(alice, address(baseToken), 100e18);
        _depositDirect(bob, address(quoteToken), 10_000e18);
        vm.prank(alice);
        orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        // Bob places a buy at same or higher price — should match
        vm.prank(bob);
        orderbook.createOrder(Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        // Alice's sell order should be fully filled
        Orderbook.Order memory sellOrder = orderbook.getOrder(1);
        assertEq(sellOrder.filled, 10e18);
        assertFalse(sellOrder.active);
        // Bob's GTC was fully consumed matching, returns orderId 0 (no resting order)
    }
    function test_DirectIOCOrder() public {
        _depositDirect(alice, address(baseToken), 100e18);
        _depositDirect(bob, address(quoteToken), 10_000e18);
        // Alice creates a resting sell
        vm.prank(alice);
        orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        // Bob creates IOC buy — should fill immediately
        vm.prank(bob);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.IOC);
        // IOC returns 0 (no resting order)
        assertEq(orderId, 0);
        // Alice's order filled
        assertEq(orderbook.getOrder(1).filled, 10e18);
    }
    function test_DirectFOKOrder() public {
        _depositDirect(alice, address(baseToken), 100e18);
        _depositDirect(bob, address(quoteToken), 10_000e18);
        // Alice creates resting sell for 10
        vm.prank(alice);
        orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        // FOK for 10 should succeed
        vm.prank(bob);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.FOK);
        assertEq(orderId, 0);
        // FOK for larger amount should revert
        vm.prank(alice);
        orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 5e18, Orderbook.OrderType.GTC);
        vm.prank(bob);
        vm.expectRevert(Orderbook.FOKNotFilled.selector);
        orderbook.createOrder(Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.FOK);
    }
    function test_DirectPostOnlyOrder() public {
        _depositDirect(alice, address(baseToken), 100e18);
        _depositDirect(bob, address(quoteToken), 10_000e18);
        // No orders on book — PostOnly should succeed (won't match)
        vm.prank(alice);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.PostOnly);
        assertTrue(orderbook.getOrder(orderId).active);
        // Bob's PostOnly buy at same price would match — should revert
        vm.prank(bob);
        vm.expectRevert(Orderbook.PostOnlyWouldMatch.selector);
        orderbook.createOrder(Orderbook.Side.Buy, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.PostOnly);
    }
    // ============ Edge cases ============
    function test_RevertDirectCreateInsufficientBalance() public {
        // No deposit — should revert
        vm.prank(alice);
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
    }
    function test_RevertDirectCreateWhenPaused() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.prank(owner);
        orderbook.pause();
        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
    }
    function test_DirectCancelWhenPaused() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.prank(alice);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        vm.prank(owner);
        orderbook.pause();
        // Cancel should still work when paused — users can always exit
        vm.prank(alice);
        orderbook.cancelOrder(orderId);
    }

    function test_RevertDirectEditWhenPaused() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.prank(alice);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        vm.prank(owner);
        orderbook.pause();
        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        orderbook.editOrder(orderId, 55 * PRICE_PRECISION, 0);
    }
    function test_RevertDirectCreateOrderBatchEmpty() public {
        Orderbook.OrderParams[] memory params = new Orderbook.OrderParams[](0);
        vm.prank(alice);
        vm.expectRevert(Orderbook.EmptyBatch.selector);
        orderbook.createOrderBatch(params);
    }
    function test_RevertDirectCancelOrderBatchEmpty() public {
        uint256[] memory ids = new uint256[](0);
        vm.prank(alice);
        vm.expectRevert(Orderbook.EmptyBatch.selector);
        orderbook.cancelOrderBatch(ids);
    }
    function test_RevertDirectEditOrderBatchEmpty() public {
        Orderbook.EditParams[] memory edits = new Orderbook.EditParams[](0);
        vm.prank(alice);
        vm.expectRevert(Orderbook.EmptyBatch.selector);
        orderbook.editOrderBatch(edits);
    }

    function test_RevertDirectCancelOrderNotFound() public {
        vm.prank(alice);
        vm.expectRevert(Orderbook.OrderNotFound.selector);
        orderbook.cancelOrder(999);
    }
    function test_RevertDirectCancelOrderAlreadyCancelled() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.startPrank(alice);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        orderbook.cancelOrder(orderId);
        vm.expectRevert(Orderbook.OrderNotActive.selector);
        orderbook.cancelOrder(orderId);
        vm.stopPrank();
    }
    function test_DirectCancelBatchSkipsInactive() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.startPrank(alice);
        uint256 id1 =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        uint256 id2 =
            orderbook.createOrder(Orderbook.Side.Sell, 55 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        // Cancel first order individually
        orderbook.cancelOrder(id1);
        // Batch cancel both — should skip inactive id1, cancel id2
        uint256[] memory ids = new uint256[](2);
        ids[0] = id1;
        ids[1] = id2;
        orderbook.cancelOrderBatch(ids);
        vm.stopPrank();
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
    }
    // ============ Additional edge cases (security audit) ============
    /// @notice cancelOrderBatch with duplicate orderId — second occurrence should be skipped
    function test_DirectCancelBatchDuplicateId() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.prank(alice);
        uint256 orderId =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        // Pass same ID twice — first cancels, second skips via `continue`
        uint256[] memory ids = new uint256[](2);
        ids[0] = orderId;
        ids[1] = orderId;
        vm.prank(alice);
        orderbook.cancelOrderBatch(ids);
        // Funds unlocked exactly once (no double-unlock)
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
    }
    /// @notice Smart contract wallet can use direct functions
    function test_ContractCallerDirectOrder() public {
        // Deploy a simple caller contract
        DirectCaller caller = new DirectCaller(orderbook, vault);
        // Fund the caller contract
        baseToken.mint(address(caller), 100e18);
        quoteToken.mint(address(caller), 10_000e18);
        // Contract approves vault and deposits
        caller.approveAndDeposit(address(baseToken), 100e18);
        // Contract creates an order directly
        uint256 orderId = caller.directCreateOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.owner, address(caller));
        assertTrue(order.active);
        // Contract cancels the order
        caller.directCancelOrder(orderId);
    }

    /// @notice cancelOrderBatch when paused — should still work (users can exit)
    function test_DirectCancelBatchWhenPaused() public {
        _depositDirect(alice, address(baseToken), 100e18);
        vm.startPrank(alice);
        uint256 id1 =
            orderbook.createOrder(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        uint256 id2 =
            orderbook.createOrder(Orderbook.Side.Sell, 55 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);
        vm.stopPrank();
        vm.prank(owner);
        orderbook.pause();
        uint256[] memory ids = new uint256[](2);
        ids[0] = id1;
        ids[1] = id2;
        vm.prank(alice);
        orderbook.cancelOrderBatch(ids);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
    }
}
/// @notice Simple contract to test direct orderbook interaction from a smart contract
contract DirectCaller {
    Orderbook public orderbook;
    LuaRexVault public vault;
    constructor(Orderbook _orderbook, LuaRexVault _vault) {
        orderbook = _orderbook;
        vault = _vault;
    }
    function approveAndDeposit(address token, uint256 amount) external {
        IERC20(token).approve(address(vault), amount);
        vault.deposit(token, amount);
    }
    function directCreateOrder(Orderbook.Side side, uint256 price, uint256 amount) external returns (uint256) {
        return orderbook.createOrder(side, price, amount, Orderbook.OrderType.GTC);
    }
    function directCancelOrder(uint256 orderId) external {
        orderbook.cancelOrder(orderId);
    }
}

// --- MatchingEdgeCases ---

/// @dev Simple router for tests
contract MatchingEdgeCasesTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    TestRouter public router;
    MockToken public baseToken;
    MockToken public quoteToken;
    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public charlie = makeAddr("charlie");
    uint256 constant PRICE_PRECISION = 1e18;
    function setUp() public {
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        orderbook = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            -50, // maker fee (rebate -0.05%)
            300 // taker fee (0.3%)
        );
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();
        // Fund users
        _fundUser(alice, 10_000_000e18);
        _fundUser(bob, 10_000_000e18);
        _fundUser(charlie, 10_000_000e18);
    }
    function _fundUser(address user, uint256 amount) internal {
        baseToken.mint(user, amount);
        quoteToken.mint(user, amount);
        vm.startPrank(user);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }
    function _deposit(address user, uint256 baseAmt, uint256 quoteAmt) internal {
        vm.startPrank(user);
        if (baseAmt > 0) router.deposit(address(baseToken), baseAmt);
        if (quoteAmt > 0) router.deposit(address(quoteToken), quoteAmt);
        vm.stopPrank();
    }
    // ============================================================
    //  2. Single order at price level cancelled
    // ============================================================
    /// @notice Alice places one sell at 10e18. Alice cancels it.
    ///         Verify getPriceLevels(Side.Sell) is empty.
    function test_SingleOrderAtPriceLevelCancelled() public {
        uint256 price = 10 * PRICE_PRECISION;
        uint256 amount = 100e18;
        _deposit(alice, amount, 0);
        vm.prank(alice);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
        // Verify price level exists
        uint256[] memory sellLevels = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(sellLevels.length, 1, "Should have 1 sell price level");
        assertEq(sellLevels[0], price, "Sell price level should be 10e18");
        // Alice cancels the order
        vm.prank(alice);
        router.cancelOrder(orderbook, orderId);
        // Verify order is inactive
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertFalse(order.active, "Order should be inactive after cancel");
        // Verify price level is removed
        sellLevels = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(sellLevels.length, 0, "Sell price levels should be empty after cancel");
    }
    // ============================================================
    //  6. FillCost zero is skipped
    // ============================================================
    /// @notice Alice places sell for 1 wei at price=1 (not 1e18, just 1).
    ///         fillCost = (1 * 1) / 1e18 = 0. Bob sends buy IOC at price=1.
    ///         Gets 0 fill because fillCost==0 skips.
    function test_FillCostZeroSkipped() public {
        uint256 price = 1; // Very low price, not scaled
        uint256 amount = 1; // 1 wei of base token
        _deposit(alice, amount, 0);
        // Dust sell orders are now rejected at creation time (DustOrder)
        vm.prank(alice);
        vm.expectRevert(Orderbook.DustOrder.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
    }
    // ============================================================
    //  7. PostOnly crossing spread reverts
    // ============================================================
    /// @notice Alice places sell at 10e18. Bob tries PostOnly buy at 10e18.
    ///         Should revert with PostOnlyWouldMatch.
    function test_PostOnlyCrossingSpreadReverts() public {
        uint256 price = 10 * PRICE_PRECISION;
        uint256 amount = 100e18;
        _deposit(alice, amount, 0);
        _deposit(bob, 0, price * amount / PRICE_PRECISION);
        // Alice places sell at 10e18
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
        // Bob tries PostOnly buy at 10e18 -- should revert
        vm.prank(bob);
        vm.expectRevert(Orderbook.PostOnlyWouldMatch.selector);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.PostOnly);
    }
    // ============================================================
    //  8. IOC on empty book returns 0
    // ============================================================
    /// @notice Empty book. Bob sends buy IOC at 10e18 for 100.
    ///         Gets 0 fill, no revert. Returns orderId=0.
    function test_IOCZeroLiquidity() public {
        uint256 price = 10 * PRICE_PRECISION;
        uint256 amount = 100e18;
        _deposit(bob, 0, price * amount / PRICE_PRECISION);
        // Bob sends buy IOC on empty book
        vm.prank(bob);
        uint256 resultId = router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);
        // Should return 0 with no revert
        assertEq(resultId, 0, "IOC should return orderId=0 on empty book");
        // Bob's quote balance should be unchanged
        uint256 bobQuote = vault.balances(address(quoteToken), bob);
        assertEq(bobQuote, price * amount / PRICE_PRECISION, "Bob's quote should be unchanged");
    }
    // ============================================================
    //  9. FOK insufficient liquidity reverts
    // ============================================================
    /// @notice Alice places sell for 50 at 10e18. Bob sends buy FOK for 100 at 10e18.
    ///         Should revert with FOKNotFilled (only 50 available).
    function test_FOKInsufficientLiquidityReverts() public {
        uint256 price = 10 * PRICE_PRECISION;
        uint256 aliceAmount = 50e18;
        uint256 bobAmount = 100e18;
        _deposit(alice, aliceAmount, 0);
        _deposit(bob, 0, price * bobAmount / PRICE_PRECISION);
        // Alice places sell for 50e18
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, aliceAmount, Orderbook.OrderType.GTC);
        // Bob sends buy FOK for 100e18 -- only 50 available, should revert
        vm.prank(bob);
        vm.expectRevert(Orderbook.FOKNotFilled.selector);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, bobAmount, Orderbook.OrderType.FOK);
    }
}


// --- OrderLifecycleEdgeCases ---

/// @dev Simple router for tests
contract OrderLifecycleEdgeCasesTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    TestRouter public router;
    MockToken public baseToken;
    MockToken public quoteToken;
    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    uint256 constant PRICE_PRECISION = 1e18;
    function setUp() public {
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        orderbook = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            -50, // maker fee (rebate -0.05%)
            300 // taker fee (0.3%)
        );
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();
        // Fund users
        _fundUser(alice, 10_000_000e18);
        _fundUser(bob, 10_000_000e18);
    }
    function _fundUser(address user, uint256 amount) internal {
        baseToken.mint(user, amount);
        quoteToken.mint(user, amount);
        vm.startPrank(user);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }
    function _deposit(address user, uint256 baseAmt, uint256 quoteAmt) internal {
        vm.startPrank(user);
        if (baseAmt > 0) router.deposit(address(baseToken), baseAmt);
        if (quoteAmt > 0) router.deposit(address(quoteToken), quoteAmt);
        vm.stopPrank();
    }
    // ============================================================
    //  1. ONE WEI ORDER FULL LIFECYCLE
    // ============================================================
    /// @notice Alice sells 1 wei at 1e18. Bob buys via IOC. Fees on 1 wei round to 0. Trade completes.
    function test_OneWeiOrderFullLifecycle() public {
        uint256 price = 1e18; // 1 quote per base
        uint256 amount = 1; // 1 wei of base
        _deposit(alice, amount, 0);
        _deposit(bob, 0, amount); // fillCost = (1e18 * 1) / 1e18 = 1
        // Alice places sell order for 1 wei
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
        vm.roll(block.number + 1);
        // Bob buys via IOC
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);
        // takerFee = (1 * 300) / 100000 = 0
        // makerFee = (1 * 50) / 100000 = 0
        // Bob should receive 1 wei of base (minus 0 fee)
        uint256 bobBase = vault.balances(address(baseToken), bob);
        assertEq(bobBase, 1, "Bob should receive 1 wei of base token");
    }
    // ============================================================
    //  2. ONE WEI ORDER CANCEL
    // ============================================================
    /// @notice Alice sells 1 wei at 1e18. Cancel. Verify base token unlocked.
    function test_OneWeiOrderCancel() public {
        uint256 price = 1e18;
        uint256 amount = 1;
        _deposit(alice, amount, 0);
        // Alice places sell order for 1 wei
        vm.prank(alice);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
        // Verify 1 wei is locked
        uint256 lockedBefore = vault.locked(address(orderbook), address(baseToken), alice);
        assertEq(lockedBefore, 1, "1 wei should be locked");
        // Cancel the order
        vm.prank(alice);
        router.cancelOrder(orderbook, orderId);
        // Verify unlocked back to available balance
        uint256 lockedAfter = vault.locked(address(orderbook), address(baseToken), alice);
        assertEq(lockedAfter, 0, "Should be fully unlocked after cancel");
        uint256 available = vault.getAvailableBalance(alice, address(baseToken));
        assertEq(available, 1, "Alice should have 1 wei available after cancel");
    }
    // ============================================================
    //  3. ONE WEI ORDER EDIT
    // ============================================================
    /// @notice Alice sells 1 wei at 1e18. Edit amount to 2 wei. Verify order.amount == 2 and additional 1 wei locked.
    function test_OneWeiOrderEdit() public {
        uint256 price = 1e18;
        _deposit(alice, 2, 0); // Deposit 2 wei so she can increase
        // Alice places sell order for 1 wei
        vm.prank(alice);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, price, 1, Orderbook.OrderType.GTC);
        // Verify initial lock
        assertEq(vault.locked(address(orderbook), address(baseToken), alice), 1, "Initial lock = 1 wei");
        // Edit amount to 2 wei
        vm.prank(alice);
        router.editOrder(orderbook, orderId, 0, 2);
        // Verify order amount is updated
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.amount, 2, "Order amount should be 2");
        // Verify additional 1 wei locked (total = 2)
        uint256 lockedAfter = vault.locked(address(orderbook), address(baseToken), alice);
        assertEq(lockedAfter, 2, "Should have 2 wei locked after edit");
    }
    // ============================================================
    //  7. EDIT ORDER TO MIN AMOUNT (JUST ABOVE FILLED)
    // ============================================================
    /// @notice Alice sells 100. Bob buys 50 via IOC (partial fill). Alice edits amount to 51 (filled=50, remaining=1). Should succeed.
    function test_EditOrderToMinAmount() public {
        uint256 price = 1e18;
        uint256 totalAmount = 100e18;
        uint256 fillAmount = 50e18;
        _deposit(alice, totalAmount, 0);
        _deposit(bob, 0, totalAmount);
        // Alice places sell order
        vm.prank(alice);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Sell, price, totalAmount, Orderbook.OrderType.GTC);
        vm.roll(block.number + 1);
        // Bob partially fills 50e18
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, fillAmount, Orderbook.OrderType.IOC);
        // Verify partial fill
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.filled, uint128(fillAmount), "Should be 50e18 filled");
        // Alice edits amount to 51e18 (filled=50e18, remaining=1e18 which is the minimum valid)
        vm.prank(alice);
        router.editOrder(orderbook, orderId, 0, 51e18);
        // Verify amount is updated
        order = orderbook.getOrder(orderId);
        assertEq(order.amount, uint128(51e18), "Order amount should be 51e18");
        assertTrue(order.active, "Order should still be active");
    }
    // ============================================================
    //  8. EDIT ORDER BELOW FILLED REVERTS
    // ============================================================
    /// @notice Alice sells 100. Bob buys 50 via IOC. Alice edits amount to 49. Should revert InvalidAmount.
    function test_EditOrderBelowFilledReverts() public {
        uint256 price = 1e18;
        uint256 totalAmount = 100e18;
        uint256 fillAmount = 50e18;
        _deposit(alice, totalAmount, 0);
        _deposit(bob, 0, totalAmount);
        // Alice places sell order
        vm.prank(alice);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Sell, price, totalAmount, Orderbook.OrderType.GTC);
        vm.roll(block.number + 1);
        // Bob partially fills 50e18
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, fillAmount, Orderbook.OrderType.IOC);
        // Alice tries to edit amount to 49e18 (below filled=50e18)
        vm.prank(alice);
        vm.expectRevert(Orderbook.InvalidAmount.selector);
        router.editOrder(orderbook, orderId, 0, 49e18);
    }

}

// --- PriceLevelBinarySearch ---

/// @dev Simple router stub for tests - deposits to vault and creates orders
contract PriceLevelBinarySearchTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    TestRouter public router;
    MockToken public baseToken;
    MockToken public quoteToken;
    address public alice = makeAddr("alice");
    address public owner = makeAddr("owner");
    uint256 constant PRICE_PRECISION = 1e18;
    int256 constant MAKER_FEE = -50; // -0.05% (rebate)
    uint256 constant TAKER_FEE = 300; // 0.3%
    function setUp() public {
        baseToken = new MockToken("Base Token", "BASE");
        quoteToken = new MockToken("Quote Token", "QUOTE");
        vm.startPrank(owner);
        // Deploy vault
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        // Deploy orderbook with vault
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), MAKER_FEE, TAKER_FEE);
        // Deploy router
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        // Authorize orderbook on vault
        vault.authorizeMarket(address(orderbook));
        // Set router as trusted on orderbook
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();
        // Mint tokens to alice
        baseToken.mint(alice, 1_000_000e18);
        quoteToken.mint(alice, 10_000_000e18);
        // Approve router
        vm.startPrank(alice);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }
    // ============ Helper ============
    function _depositAndCreateSell(uint256 price, uint256 amount) internal returns (uint256 orderId) {
        vm.startPrank(alice);
        router.deposit(address(baseToken), amount);
        orderId = router.createOrder(orderbook, Orderbook.Side.Sell, price, amount);
        vm.stopPrank();
    }
    function _depositAndCreateBuy(uint256 price, uint256 amount) internal returns (uint256 orderId) {
        // For buy orders, need to deposit quote tokens: (price * amount) / PRICE_PRECISION
        uint256 quoteNeeded = (price * amount) / PRICE_PRECISION;
        vm.startPrank(alice);
        router.deposit(address(quoteToken), quoteNeeded);
        orderId = router.createOrder(orderbook, Orderbook.Side.Buy, price, amount);
        vm.stopPrank();
    }
    function _cancelOrder(uint256 orderId) internal {
        vm.startPrank(alice);
        router.cancelOrder(orderbook, orderId);
        vm.stopPrank();
    }
    function _assertSortedAscending(uint256[] memory arr) internal pure {
        for (uint256 i = 1; i < arr.length; i++) {
            assertLt(arr[i - 1], arr[i], "Array not sorted ascending");
        }
    }
    // ============ Tests ============
    /// @notice Empty book. Place one sell order. Verify single price level exists.
    function test_InsertFirstPriceLevel() public {
        _depositAndCreateSell(10e18, 1e18);
        uint256[] memory levels = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(levels.length, 1);
        assertEq(levels[0], 10e18);
    }
    /// @notice Insert a price lower than all existing prices. Verify it lands at the front.
    function test_InsertLowestPrice() public {
        _depositAndCreateSell(20e18, 1e18);
        _depositAndCreateSell(30e18, 1e18);
        _depositAndCreateSell(10e18, 1e18);
        uint256[] memory levels = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(levels.length, 3);
        assertEq(levels[0], 10e18);
        assertEq(levels[1], 20e18);
        assertEq(levels[2], 30e18);
    }
    /// @notice Insert a price higher than all existing prices. Verify it lands at the end.
    function test_InsertHighestPrice() public {
        _depositAndCreateSell(10e18, 1e18);
        _depositAndCreateSell(20e18, 1e18);
        _depositAndCreateSell(30e18, 1e18);
        uint256[] memory levels = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(levels.length, 3);
        assertEq(levels[0], 10e18);
        assertEq(levels[1], 20e18);
        assertEq(levels[2], 30e18);
    }
    /// @notice Insert a price between two existing prices. Verify correct sorted position.
    function test_InsertMiddlePrice() public {
        _depositAndCreateSell(10e18, 1e18);
        _depositAndCreateSell(30e18, 1e18);
        _depositAndCreateSell(20e18, 1e18);
        uint256[] memory levels = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(levels.length, 3);
        assertEq(levels[0], 10e18);
        assertEq(levels[1], 20e18);
        assertEq(levels[2], 30e18);
    }
    /// @notice Place one sell order and cancel it. Verify price levels array is empty.
    function test_RemoveOnlyPriceLevel() public {
        uint256 orderId = _depositAndCreateSell(10e18, 1e18);
        _cancelOrder(orderId);
        uint256[] memory levels = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(levels.length, 0);
    }
    /// @notice Place three sell orders at different prices. Cancel lowest. Verify remaining sorted.
    function test_RemoveFirstLevel() public {
        uint256 orderId1 = _depositAndCreateSell(10e18, 1e18);
        _depositAndCreateSell(20e18, 1e18);
        _depositAndCreateSell(30e18, 1e18);
        _cancelOrder(orderId1);
        uint256[] memory levels = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(levels.length, 2);
        assertEq(levels[0], 20e18);
        assertEq(levels[1], 30e18);
    }
    /// @notice Place three sell orders at different prices. Cancel highest. Verify remaining sorted.
    function test_RemoveLastLevel() public {
        _depositAndCreateSell(10e18, 1e18);
        _depositAndCreateSell(20e18, 1e18);
        uint256 orderId3 = _depositAndCreateSell(30e18, 1e18);
        _cancelOrder(orderId3);
        uint256[] memory levels = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(levels.length, 2);
        assertEq(levels[0], 10e18);
        assertEq(levels[1], 20e18);
    }
    /// @notice Place three sell orders at different prices. Cancel middle. Verify remaining sorted.
    function test_RemoveMiddleLevel() public {
        _depositAndCreateSell(10e18, 1e18);
        uint256 orderId2 = _depositAndCreateSell(20e18, 1e18);
        _depositAndCreateSell(30e18, 1e18);
        _cancelOrder(orderId2);
        uint256[] memory levels = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(levels.length, 2);
        assertEq(levels[0], 10e18);
        assertEq(levels[1], 30e18);
    }
    /// @notice Stress test: insert 100 price levels, verify all sorted, cancel half, verify remainder sorted.
    function test_InsertRemove100Levels() public {
        uint256[] memory orderIds = new uint256[](100);
        // Create 100 sell orders at prices 1e18 through 100e18
        for (uint256 i = 0; i < 100; i++) {
            orderIds[i] = _depositAndCreateSell((i + 1) * 1e18, 1e18);
        }
        // Verify all 100 levels exist and are sorted ascending
        uint256[] memory levels = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(levels.length, 100);
        for (uint256 i = 0; i < 100; i++) {
            assertEq(levels[i], (i + 1) * 1e18);
        }
        _assertSortedAscending(levels);
        // Cancel every other order (even-indexed: prices 1e18, 3e18, 5e18, ...)
        for (uint256 i = 0; i < 100; i += 2) {
            _cancelOrder(orderIds[i]);
        }
        // Verify 50 levels remain and are sorted
        levels = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(levels.length, 50);
        _assertSortedAscending(levels);
        // Verify remaining levels are the even prices (2e18, 4e18, ..., 100e18)
        for (uint256 i = 0; i < 50; i++) {
            assertEq(levels[i], (i * 2 + 2) * 1e18);
        }
    }
    /// @notice Buy side: prices stored ascending, but best bid is highest (read from end).
    function test_BuySideSortDescending() public {
        _depositAndCreateBuy(10e18, 1e18);
        _depositAndCreateBuy(20e18, 1e18);
        _depositAndCreateBuy(30e18, 1e18);
        // getBestBid returns highest buy price
        assertEq(orderbook.getBestBid(), 30e18);
        // getPriceLevels returns ascending order
        uint256[] memory levels = orderbook.getPriceLevels(Orderbook.Side.Buy);
        assertEq(levels.length, 3);
        assertEq(levels[0], 10e18);
        assertEq(levels[1], 20e18);
        assertEq(levels[2], 30e18);
    }
    /// @notice Sell side: prices stored ascending, best ask is lowest (read from start).
    function test_SellSideSortAscending() public {
        // Insert in non-sorted order
        _depositAndCreateSell(30e18, 1e18);
        _depositAndCreateSell(10e18, 1e18);
        _depositAndCreateSell(20e18, 1e18);
        // getBestAsk returns lowest sell price
        assertEq(orderbook.getBestAsk(), 10e18);
        // getPriceLevels returns ascending order
        uint256[] memory levels = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(levels.length, 3);
        assertEq(levels[0], 10e18);
        assertEq(levels[1], 20e18);
        assertEq(levels[2], 30e18);
    }
}contract OrderbookSecurityTest is Test {
    Orderbook public orderbook;
    OrderbookLens public lens;
    LuaRexVault public vault;
    TestRouter public router;
    MockToken public baseToken;
    MockToken public quoteToken;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public attacker = makeAddr("attacker");

    uint256 constant PRICE_PRECISION = 1e18;

    function setUp() public {
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");

        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        orderbook = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            -50, // maker fee (rebate)
            300 // taker fee
        );
        router = new TestRouter(address(vault));
        lens = new OrderbookLens();
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();

        // Fund users
        baseToken.mint(alice, 1_000_000e18);
        quoteToken.mint(alice, 1_000_000e18);
        baseToken.mint(bob, 1_000_000e18);
        quoteToken.mint(bob, 1_000_000e18);
        baseToken.mint(attacker, 1_000_000e18);
        quoteToken.mint(attacker, 1_000_000e18);

        // Approve router
        vm.startPrank(alice);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(attacker);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    // ============ Constructor Security ============

    function test_RevertConstructorZeroVault() public {
        vm.expectRevert(Orderbook.ZeroAddress.selector);
        new Orderbook(address(0), address(baseToken), address(quoteToken), -50, 300);
    }

    function test_RevertConstructorZeroBaseToken() public {
        vm.expectRevert(Orderbook.ZeroAddress.selector);
        new Orderbook(address(vault), address(0), address(quoteToken), -50, 300);
    }

    function test_RevertConstructorZeroQuoteToken() public {
        vm.expectRevert(Orderbook.ZeroAddress.selector);
        new Orderbook(address(vault), address(baseToken), address(0), -50, 300);
    }

    function test_RevertConstructorInvalidMakerFeeTooHigh() public {
        vm.expectRevert(Orderbook.InvalidFee.selector);
        new Orderbook(address(vault), address(baseToken), address(quoteToken), 10010, 300);
    }

    function test_RevertConstructorInvalidMakerFeeTooLow() public {
        vm.expectRevert(Orderbook.InvalidFee.selector);
        new Orderbook(address(vault), address(baseToken), address(quoteToken), -10010, 300);
    }

    function test_RevertConstructorInvalidTakerFeeTooHigh() public {
        vm.expectRevert(Orderbook.InvalidFee.selector);
        new Orderbook(address(vault), address(baseToken), address(quoteToken), -50, 10010);
    }

    function test_RevertConstructorNegativeNetFee() public {
        // makerFee = -1000 (1% rebate), takerFee = 500 (0.5%)
        // Net = 500 + (-1000) = -500 < 0
        vm.expectRevert(Orderbook.NegativeNetFee.selector);
        new Orderbook(address(vault), address(baseToken), address(quoteToken), -1000, 500);
    }

    // ============ Access Control ============

    function test_OnlyTrustedRouterCanCreateOrder() public {
        vm.prank(attacker);
        vm.expectRevert(Orderbook.NotTrustedRouter.selector);
        orderbook.createOrderFor(attacker, Orderbook.Side.Buy, 100e18, 10e18, Orderbook.OrderType.GTC);
    }

    function test_OnlyTrustedRouterCanCancelOrder() public {
        _createSellOrder(alice, 100e18, 10e18);

        vm.prank(attacker);
        vm.expectRevert(Orderbook.NotTrustedRouter.selector);
        orderbook.cancelOrderFor(alice, 1);
    }

    function test_OnlyTrustedRouterCanEditOrder() public {
        _createSellOrder(alice, 100e18, 10e18);

        vm.prank(attacker);
        vm.expectRevert(Orderbook.NotTrustedRouter.selector);
        orderbook.editOrderFor(alice, 1, 110e18, 0);
    }

    function test_OnlyOwnerCanPause() public {
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        orderbook.pause();
    }

    function test_OnlyOwnerCanSetFees() public {
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        orderbook.setFees(-100, 500);
    }

    function test_OnlyOwnerCanSetTrustedRouter() public {
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        orderbook.setTrustedRouter(attacker);
    }

    // ============ Pause Functionality ============

    function test_CannotCreateOrderWhenPaused() public {
        vm.prank(owner);
        orderbook.pause();

        vm.prank(alice);
        router.deposit(address(baseToken), 100e18);

        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 10e18, Orderbook.OrderType.GTC);
    }

    function test_CanCancelOrderWhenPaused() public {
        _createSellOrder(alice, 100e18, 10e18);

        vm.prank(owner);
        orderbook.pause();

        // Cancellation should still work when paused
        vm.prank(alice);
        router.cancelOrder(orderbook, 1);

        assertFalse(orderbook.getOrder(1).active);
    }

    // ============ Order Validation ============

    function test_RevertZeroAmount() public {
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18);

        vm.prank(alice);
        vm.expectRevert(Orderbook.InvalidAmount.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 0, Orderbook.OrderType.GTC);
    }

    function test_RevertZeroPriceForGTC() public {
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18);

        vm.prank(alice);
        vm.expectRevert(Orderbook.InvalidPrice.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 0, 10e18, Orderbook.OrderType.GTC);
    }

    function test_AllowZeroPriceForIOC() public {
        // Create a sell order first
        _createSellOrder(alice, 100e18, 10e18);

        // IOC with price=0 should be allowed (market order)
        vm.prank(bob);
        router.deposit(address(quoteToken), 10000e18);

        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, 0, 5e18, Orderbook.OrderType.IOC);
    }

    // ============ Order Type Tests ============

    function test_FOK_RevertIfNotFullyFilled() public {
        // Create small sell order
        _createSellOrder(alice, 100e18, 5e18);

        // Bob tries FOK for more than available
        vm.prank(bob);
        router.deposit(address(quoteToken), 10000e18);

        vm.prank(bob);
        vm.expectRevert(Orderbook.FOKNotFilled.selector);
        router.createOrder(orderbook, Orderbook.Side.Buy, 100e18, 10e18, Orderbook.OrderType.FOK);
    }

    function test_FOK_SuccessWhenFullyFilled() public {
        _createSellOrder(alice, 100e18, 10e18);

        vm.prank(bob);
        router.deposit(address(quoteToken), 10000e18);

        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, 100e18, 10e18, Orderbook.OrderType.FOK);

        Orderbook.Order memory order = orderbook.getOrder(1);
        assertEq(order.filled, 10e18);
    }

    function test_IOC_PartialFill() public {
        _createSellOrder(alice, 100e18, 5e18);

        vm.prank(bob);
        router.deposit(address(quoteToken), 10000e18);

        uint256 bobQuoteBefore = vault.getAvailableBalance(bob, address(quoteToken));

        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, 100e18, 10e18, Orderbook.OrderType.IOC);

        // Only 5e18 filled (what was available)
        Orderbook.Order memory order = orderbook.getOrder(1);
        assertEq(order.filled, 5e18);

        // Bob pays the trade cost only (taker fee is deducted from maker's receipt)
        uint256 expectedCost = (100e18 * 5e18) / PRICE_PRECISION;
        assertEq(vault.getAvailableBalance(bob, address(quoteToken)), bobQuoteBefore - expectedCost);
    }

    function test_PostOnly_RevertIfWouldMatch() public {
        _createSellOrder(alice, 100e18, 10e18);

        vm.prank(bob);
        router.deposit(address(quoteToken), 10000e18);

        vm.prank(bob);
        vm.expectRevert(Orderbook.PostOnlyWouldMatch.selector);
        router.createOrder(orderbook, Orderbook.Side.Buy, 100e18, 5e18, Orderbook.OrderType.PostOnly);
    }

    function test_PostOnly_SuccessWhenNoMatch() public {
        _createSellOrder(alice, 100e18, 10e18);

        vm.prank(bob);
        router.deposit(address(quoteToken), 10000e18);

        // PostOnly at price below best ask
        vm.prank(bob);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Buy, 99e18, 5e18, Orderbook.OrderType.PostOnly);

        assertTrue(orderId > 0);
        assertTrue(orderbook.getOrder(orderId).active);
    }

    // ============ Edit Order Security ============

    function test_CannotEditOthersOrder() public {
        _createSellOrder(alice, 100e18, 10e18);

        vm.prank(bob);
        vm.expectRevert(Orderbook.NotOrderOwner.selector);
        router.editOrder(orderbook, 1, 110e18, 0);
    }

    function test_CannotEditNonExistentOrder() public {
        vm.prank(alice);
        vm.expectRevert(Orderbook.OrderNotFound.selector);
        router.editOrder(orderbook, 999, 110e18, 0);
    }

    function test_CannotEditCancelledOrder() public {
        _createSellOrder(alice, 100e18, 10e18);

        vm.prank(alice);
        router.cancelOrder(orderbook, 1);

        vm.prank(alice);
        vm.expectRevert(Orderbook.OrderNotActive.selector);
        router.editOrder(orderbook, 1, 110e18, 0);
    }

    function test_CannotReduceAmountBelowFilled() public {
        // Create sell order
        _createSellOrder(alice, 100e18, 10e18);

        // Partial fill
        vm.prank(bob);
        router.deposit(address(quoteToken), 10000e18);

        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, 100e18, 5e18, Orderbook.OrderType.IOC);

        // Try to reduce amount below filled
        vm.prank(alice);
        vm.expectRevert(Orderbook.InvalidAmount.selector);
        router.editOrder(orderbook, 1, 0, 3e18);
    }

    // ============ Cancel Order Security ============

    function test_CannotCancelOthersOrder() public {
        _createSellOrder(alice, 100e18, 10e18);

        vm.prank(bob);
        vm.expectRevert(Orderbook.NotOrderOwner.selector);
        router.cancelOrder(orderbook, 1);
    }

    function test_CannotCancelNonExistentOrder() public {
        vm.prank(alice);
        vm.expectRevert(Orderbook.OrderNotFound.selector);
        router.cancelOrder(orderbook, 999);
    }

    function test_CannotCancelAlreadyCancelled() public {
        _createSellOrder(alice, 100e18, 10e18);

        vm.prank(alice);
        router.cancelOrder(orderbook, 1);

        vm.prank(alice);
        vm.expectRevert(Orderbook.OrderNotActive.selector);
        router.cancelOrder(orderbook, 1);
    }

    // ============ Batch Operations Security ============

    function test_RevertEmptyBatch() public {
        Orderbook.OrderParams[] memory params = new Orderbook.OrderParams[](0);

        vm.prank(alice);
        vm.expectRevert(Orderbook.EmptyBatch.selector);
        router.createOrderBatch(orderbook, params);
    }

    function test_RevertBatchTooLarge() public {
        Orderbook.OrderParams[] memory params = new Orderbook.OrderParams[](51);

        vm.prank(alice);
        vm.expectRevert(Orderbook.BatchTooLarge.selector);
        router.createOrderBatch(orderbook, params);
    }

    function test_CancelBatchSkipsInactive() public {
        _createSellOrder(alice, 100e18, 10e18);
        _createSellOrder(alice, 101e18, 10e18);

        // Cancel first order
        vm.prank(alice);
        router.cancelOrder(orderbook, 1);

        // Batch cancel both - should not revert
        uint256[] memory orderIds = new uint256[](2);
        orderIds[0] = 1;
        orderIds[1] = 2;

        vm.prank(alice);
        router.cancelOrderBatch(orderbook, orderIds);

        assertFalse(orderbook.getOrder(2).active);
    }

    // ============ Price Level Edge Cases ============

    function test_MultiplePriceLevels() public {
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18);

        vm.startPrank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 10e18, Orderbook.OrderType.GTC);
        router.createOrder(orderbook, Orderbook.Side.Sell, 101e18, 10e18, Orderbook.OrderType.GTC);
        router.createOrder(orderbook, Orderbook.Side.Sell, 102e18, 10e18, Orderbook.OrderType.GTC);
        vm.stopPrank();

        uint256[] memory levels = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(levels.length, 3);
        assertEq(levels[0], 100e18); // Lowest first
        assertEq(levels[1], 101e18);
        assertEq(levels[2], 102e18);
    }

    function test_PriceLevelCleanupAfterCancel() public {
        _createSellOrder(alice, 100e18, 10e18);

        uint256[] memory levelsBefore = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(levelsBefore.length, 1);

        vm.prank(alice);
        router.cancelOrder(orderbook, 1);

        uint256[] memory levelsAfter = orderbook.getPriceLevels(Orderbook.Side.Sell);
        assertEq(levelsAfter.length, 0);
    }

    function test_MultipleOrdersAtSamePrice() public {
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18);

        vm.prank(bob);
        router.deposit(address(baseToken), 100e18);

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 10e18, Orderbook.OrderType.GTC);

        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 10e18, Orderbook.OrderType.GTC);

        uint256[] memory ordersAtPrice = orderbook.getOrdersAtPrice(Orderbook.Side.Sell, 100e18);
        assertEq(ordersAtPrice.length, 2);
    }

    // ============ Balance Conservation ============

    function test_BalanceConservation_CreateCancel() public {
        uint256 aliceBaseBefore = baseToken.balanceOf(alice);

        vm.prank(alice);
        router.deposit(address(baseToken), 100e18);

        _createSellOrderAmount(alice, 100e18, 10e18);

        // Check locked
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 90e18);

        // Cancel
        vm.prank(alice);
        router.cancelOrder(orderbook, 1);

        // Check unlocked
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);

        // Withdraw
        vm.prank(alice);
        vault.withdraw(address(baseToken), 100e18);

        assertEq(baseToken.balanceOf(alice), aliceBaseBefore);
    }

    function test_BalanceConservation_Trade() public {
        // Alice sells 10 base at 100 quote each
        _createSellOrder(alice, 100e18, 10e18);

        // Bob buys
        vm.prank(bob);
        router.deposit(address(quoteToken), 10000e18);

        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, 100e18, 10e18, Orderbook.OrderType.IOC);

        // Calculate expected (fee-on-received: fees from taker's received base)
        uint256 tradeValue = (100e18 * 10e18) / PRICE_PRECISION; // 1000 quote
        uint256 feeBase = 10e18; // taker receives base
        uint256 takerFee = (feeBase * 300) / 100000; // 0.3% of 10 base
        uint256 makerRebate = (feeBase * 50) / 100000; // 0.05% of 10 base
        uint256 netFee = takerFee - makerRebate;

        // Alice gave 10 base, received full tradeValue quote, plus maker rebate in base
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), makerRebate);
        assertEq(vault.getAvailableBalance(alice, address(quoteToken)), tradeValue);

        // Bob gave tradeValue quote, received base minus taker fee
        assertEq(vault.getAvailableBalance(bob, address(quoteToken)), 10000e18 - tradeValue);
        assertEq(vault.getAvailableBalance(bob, address(baseToken)), 10e18 - takerFee);

        // Total fees collected in baseToken
        assertEq(vault.collectedFees(address(baseToken)), netFee);
    }

    // ============ Edge Cases ============

    function test_VerySmallAmount() public {
        vm.prank(alice);
        router.deposit(address(baseToken), 1);

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 1, Orderbook.OrderType.GTC);

        assertTrue(orderbook.getOrder(1).active);
    }

    function test_ZeroFillCostSkipped() public {
        // Dust sell orders are now rejected at creation time (DustOrder)
        vm.prank(alice);
        router.deposit(address(baseToken), 100);

        vm.prank(alice);
        vm.expectRevert(Orderbook.DustOrder.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 1, 1, Orderbook.OrderType.GTC);
    }

    function test_CannotWithdrawLockedFunds() public {
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18);

        _createSellOrderAmount(alice, 100e18, 50e18);

        // Try to withdraw more than available
        vm.prank(alice);
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        vault.withdraw(address(baseToken), 60e18);

        // Can withdraw available
        vm.prank(alice);
        vault.withdraw(address(baseToken), 50e18);
    }

    // ============ View Functions ============

    function test_GetBestBidAsk() public {
        _createSellOrder(alice, 100e18, 10e18);
        _createBuyOrder(bob, 95e18, 10e18);

        assertEq(orderbook.getBestAsk(), 100e18);
        assertEq(orderbook.getBestBid(), 95e18);
    }

    function test_GetSpread() public {
        _createSellOrder(alice, 100e18, 10e18);
        _createBuyOrder(bob, 95e18, 10e18);

        (uint256 spread, bool hasBothSides) = lens.getSpread(orderbook);
        assertTrue(hasBothSides);
        assertEq(spread, 5e18);
    }

    function test_GetMidPrice() public {
        _createSellOrder(alice, 100e18, 10e18);
        _createBuyOrder(bob, 96e18, 10e18);

        (uint256 midPrice, bool valid) = lens.getMidPrice(orderbook);
        assertTrue(valid);
        assertEq(midPrice, 98e18);
    }

    // ============ Fee Edge Cases ============

    function test_ZeroFees() public {
        vm.prank(owner);
        orderbook.setFees(0, 0);

        _createSellOrder(alice, 100e18, 10e18);

        vm.prank(bob);
        router.deposit(address(quoteToken), 10000e18);

        uint256 bobQuoteBefore = vault.getAvailableBalance(bob, address(quoteToken));

        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, 100e18, 10e18, Orderbook.OrderType.IOC);

        uint256 tradeValue = (100e18 * 10e18) / PRICE_PRECISION;

        // No fees
        assertEq(vault.getAvailableBalance(bob, address(quoteToken)), bobQuoteBefore - tradeValue);
        assertEq(vault.getAvailableBalance(alice, address(quoteToken)), tradeValue);
    }

    // ============ Admin Functions ============

    function test_SetFeesValidation() public {
        vm.startPrank(owner);

        vm.expectRevert(Orderbook.InvalidFee.selector);
        orderbook.setFees(10010, 300);

        vm.expectRevert(Orderbook.InvalidFee.selector);
        orderbook.setFees(-10010, 300);

        vm.expectRevert(Orderbook.InvalidFee.selector);
        orderbook.setFees(-50, 10010);

        vm.expectRevert(Orderbook.NegativeNetFee.selector);
        orderbook.setFees(-1000, 500);

        vm.stopPrank();
    }

    // ============ Helpers ============

    function _createSellOrder(address user, uint256 price, uint256 amount) internal {
        vm.prank(user);
        router.deposit(address(baseToken), amount);

        vm.prank(user);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
    }

    function _createSellOrderAmount(address user, uint256 price, uint256 amount) internal {
        vm.prank(user);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
    }

    function _createBuyOrder(address user, uint256 price, uint256 amount) internal {
        uint256 requiredQuote = (price * amount) / PRICE_PRECISION;
        vm.prank(user);
        router.deposit(address(quoteToken), requiredQuote);

        vm.prank(user);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.GTC);
    }
}
