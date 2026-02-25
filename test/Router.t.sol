// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Orderbook} from "../src/Orderbook.sol";
import {LuaRexRouterV1, IOrderbook} from "../src/LuaRexRouterV1.sol";
import {LuaRexVault} from "../src/LuaRexVault.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

contract MockToken is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockWETH is ERC20 {
    constructor() ERC20("Wrapped Ether", "WETH") {}

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        (bool success,) = msg.sender.call{value: amount}("");
        require(success, "ETH transfer failed");
    }

    receive() external payable {
        _mint(msg.sender, msg.value);
    }
}

/// @dev Malicious contract that reverts on receive
contract RevertOnReceive {
    LuaRexRouterV1 public router;

    constructor(LuaRexRouterV1 _router) {
        router = _router;
    }

    function withdrawETH(uint256 amount, uint256 deadline) external {
        router.withdrawETH(amount, deadline);
    }

    receive() external payable {
        revert("I don't accept ETH");
    }
}

/// @dev Malicious contract that reenters on receive
contract ReentrantReceiver {
    LuaRexRouterV1 public router;
    uint256 public attackCount;
    uint256 public maxAttacks;

    constructor(LuaRexRouterV1 _router, uint256 _maxAttacks) {
        router = _router;
        maxAttacks = _maxAttacks;
    }

    function withdrawETH(uint256 amount, uint256 deadline) external {
        router.withdrawETH(amount, deadline);
    }

    receive() external payable {
        if (attackCount < maxAttacks) {
            attackCount++;
            try router.withdrawETH(msg.value, block.timestamp + 1000) {} catch {}
        }
    }
}

/// @dev Minimal factory mock for router tests
contract MockFactory {
    mapping(bytes32 => address) private _markets;
    mapping(address => bool) public isMarket;

    function registerMarket(address baseToken, address quoteToken, address market) external {
        bytes32 pairHash = keccak256(abi.encodePacked(baseToken, quoteToken));
        _markets[pairHash] = market;
        isMarket[market] = true;
    }

    function getMarketByPair(address baseToken, address quoteToken) external view returns (address) {
        return _markets[keccak256(abi.encodePacked(baseToken, quoteToken))];
    }
}

/// @dev Fake orderbook that could try to steal funds
contract FakeOrderbook {
    IERC20 public baseToken;
    IERC20 public quoteToken;

    constructor(address _base, address _quote) {
        baseToken = IERC20(_base);
        quoteToken = IERC20(_quote);
    }

    function createOrderFor(address, uint8, uint256, uint256, uint8) external pure returns (uint256) {
        return 1;
    }
}

// --- Orderbook Router ---

contract LuaRexRouterV1Test is Test {
    Orderbook public orderbook;
    LuaRexRouterV1 public router;
    LuaRexVault public vault;
    MockFactory public mockFactory;
    MockToken public baseToken;
    MockToken public quoteToken;
    MockWETH public weth;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public owner = makeAddr("owner");

    uint256 constant PRICE_PRECISION = 1e18;
    int256 constant MAKER_FEE = -50; // -0.05% (rebate)
    uint256 constant TAKER_FEE = 300; // 0.3%

    function setUp() public {
        // Deploy tokens
        baseToken = new MockToken("Base Token", "BASE");
        quoteToken = new MockToken("Quote Token", "QUOTE");
        weth = new MockWETH();

        // Deploy vault
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        // Deploy orderbook with vault
        vm.prank(owner);
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), MAKER_FEE, TAKER_FEE);

        // Deploy mock factory and register the market
        mockFactory = new MockFactory();
        mockFactory.registerMarket(address(baseToken), address(quoteToken), address(orderbook));

        // Deploy router with vault, weth, and factory
        router = new LuaRexRouterV1(address(vault), address(weth), address(mockFactory));

        // Set router as trusted on vault and orderbook
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        vm.startPrank(owner);
        orderbook.setTrustedRouter(address(router));
        vm.stopPrank();

        // Mint tokens to users
        baseToken.mint(alice, 1000e18);
        baseToken.mint(bob, 1000e18);
        quoteToken.mint(alice, 100000e18);
        quoteToken.mint(bob, 100000e18);

        // Give alice some ETH
        vm.deal(alice, 100 ether);
        vm.deal(bob, 100 ether);

        // Approve router (not orderbook - that's the point of the router)
        vm.startPrank(alice);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    // ============ Internal Helpers ============

    function _depositAndCreateOrder(
        IOrderbook ob,
        address token,
        uint256 depositAmount,
        IOrderbook.Side side,
        uint256 price,
        uint256 amount,
        IOrderbook.OrderType orderType,
        uint256 deadline
    ) internal returns (uint256) {
        router.deposit(token, depositAmount, deadline);
        return router.createOrder(ob, side, price, amount, orderType, deadline);
    }

    function _depositETHAndCreateOrder(
        IOrderbook ob,
        uint256 ethAmount,
        IOrderbook.Side side,
        uint256 price,
        uint256 amount,
        IOrderbook.OrderType orderType,
        uint256 deadline
    ) internal returns (uint256) {
        router.depositETH{value: ethAmount}(deadline);
        return router.createOrder(ob, side, price, amount, orderType, deadline);
    }

    // ============ Deposit Tests ============

    function test_Deposit() public {
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18, block.timestamp + 1 hours);

        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
        assertEq(baseToken.balanceOf(alice), 900e18);
    }

    function test_DepositQuoteToken() public {
        vm.prank(alice);
        router.deposit(address(quoteToken), 5000e18, block.timestamp + 1 hours);

        assertEq(vault.getAvailableBalance(alice, address(quoteToken)), 5000e18);
    }

    function test_RevertDepositExpiredDeadline() public {
        vm.warp(1000);

        vm.prank(alice);
        vm.expectRevert(LuaRexRouterV1.Expired.selector);
        router.deposit(
            address(baseToken),
            100e18,
            500 // deadline in the past
        );
    }

    function test_RevertDepositZeroAmount() public {
        vm.prank(alice);
        vm.expectRevert(LuaRexRouterV1.InvalidAmount.selector);
        router.deposit(address(baseToken), 0, block.timestamp + 1 hours);
    }

    // ============ Deposit + Order Flow Tests ============

    function test_DepositAndCreateBuyOrder() public {
        uint256 price = 50 * PRICE_PRECISION;
        uint256 amount = 10e18;
        uint256 depositAmount = 1000e18; // enough for the order

        vm.startPrank(alice);
        uint256 orderId = _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(quoteToken),
            depositAmount,
            IOrderbook.Side.Buy,
            price,
            amount,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Check order was created
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.owner, alice);
        assertEq(uint256(order.side), uint256(Orderbook.Side.Buy));
        assertEq(order.price, price);
        assertEq(order.amount, amount);
        assertTrue(order.active);

        // Check balances: deposited 1000, locked 500 (10 * 50) for the order
        assertEq(vault.getAvailableBalance(alice, address(quoteToken)), 500e18);
    }

    function test_DepositAndCreateSellOrder() public {
        uint256 price = 50 * PRICE_PRECISION;
        uint256 amount = 10e18;
        uint256 depositAmount = 100e18;

        vm.startPrank(alice);
        uint256 orderId = _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            depositAmount,
            IOrderbook.Side.Sell,
            price,
            amount,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Check order was created
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.owner, alice);
        assertEq(uint256(order.side), uint256(Orderbook.Side.Sell));
        assertEq(order.price, price);
        assertEq(order.amount, amount);
        assertTrue(order.active);

        // Check balances: deposited 100, locked 10 for the order
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 90e18);
    }

    function test_DepositThenCreatePostOnlyOrder() public {
        vm.startPrank(alice);
        uint256 orderId = _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.PostOnly,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertTrue(order.active);
    }

    // ============ Deposit and Trade (IOC) Tests ============

    function test_DepositAndTradeIOC() public {
        // First, create a resting sell order with bob via router
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        uint256 aliceQuoteBefore = quoteToken.balanceOf(alice);

        // Alice deposits then trades via router (separate calls)
        vm.startPrank(alice);
        router.deposit(address(quoteToken), 1000e18, block.timestamp + 1 hours);
        router.createOrder(
            IOrderbook(address(orderbook)),
            IOrderbook.Side.Buy,
            50 * PRICE_PRECISION, // limit price
            5e18, // trade amount
            IOrderbook.OrderType.IOC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice should have received base tokens
        assertGt(vault.getAvailableBalance(alice, address(baseToken)), 0);

        // Quote tokens should have been spent
        assertLt(quoteToken.balanceOf(alice), aliceQuoteBefore);
    }

    function test_DepositAndTradeIOCPartialFill() public {
        // Create small resting order via router
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            5e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            5e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice deposits then tries to buy more than available - IOC fills what it can
        vm.startPrank(alice);
        router.deposit(address(quoteToken), 1000e18, block.timestamp + 1 hours);
        router.createOrder(
            IOrderbook(address(orderbook)),
            IOrderbook.Side.Buy,
            50 * PRICE_PRECISION,
            10e18, // wants 10, only 5 available
            IOrderbook.OrderType.IOC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice should have received 5e18 base tokens minus net fee (fee-on-received)
        uint256 netFee = (5e18 * 300) / 100000;
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 5e18 - netFee);
    }

    // ============ ETH/WETH Tests ============

    function test_DepositETH() public {
        // Deploy orderbook with WETH as quote token
        vm.prank(owner);
        Orderbook wethOrderbook = new Orderbook(address(vault), address(baseToken), address(weth), MAKER_FEE, TAKER_FEE);

        vault.authorizeMarket(address(wethOrderbook));
        vm.prank(owner);
        wethOrderbook.setTrustedRouter(address(router));

        uint256 aliceEthBefore = alice.balance;

        vm.prank(alice);
        router.depositETH{value: 10 ether}(block.timestamp + 1 hours);

        assertEq(vault.getAvailableBalance(alice, address(weth)), 10 ether);
        assertEq(alice.balance, aliceEthBefore - 10 ether);
    }

    function test_DepositETHThenCreateOrder() public {
        // Deploy orderbook with WETH as quote token
        vm.prank(owner);
        Orderbook wethOrderbook = new Orderbook(address(vault), address(baseToken), address(weth), MAKER_FEE, TAKER_FEE);

        mockFactory.registerMarket(address(baseToken), address(weth), address(wethOrderbook));
        vault.authorizeMarket(address(wethOrderbook));
        vm.startPrank(owner);
        wethOrderbook.setTrustedRouter(address(router));
        vm.stopPrank();

        vm.startPrank(alice);
        uint256 orderId = _depositETHAndCreateOrder(
            IOrderbook(address(wethOrderbook)),
            10 ether,
            IOrderbook.Side.Buy,
            50 * PRICE_PRECISION,
            0.1 ether, // buy 0.1 base tokens
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        Orderbook.Order memory order = wethOrderbook.getOrder(orderId);
        assertEq(order.owner, alice);
        assertTrue(order.active);
    }

    function test_DepositETHAndTrade() public {
        // Deploy orderbook with WETH as quote token
        vm.prank(owner);
        Orderbook wethOrderbook = new Orderbook(address(vault), address(baseToken), address(weth), MAKER_FEE, TAKER_FEE);

        mockFactory.registerMarket(address(baseToken), address(weth), address(wethOrderbook));
        vault.authorizeMarket(address(wethOrderbook));
        vm.startPrank(owner);
        wethOrderbook.setTrustedRouter(address(router));
        vm.stopPrank();

        // Bob creates a sell order via router
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(wethOrderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            1 * PRICE_PRECISION, // 1 WETH per base
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice deposits ETH then trades (separate calls)
        vm.startPrank(alice);
        router.depositETH{value: 6 ether}(block.timestamp + 1 hours);
        router.createOrder(
            IOrderbook(address(wethOrderbook)),
            IOrderbook.Side.Buy,
            1 * PRICE_PRECISION, // limit price
            5e18, // buy 5 base tokens
            IOrderbook.OrderType.IOC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice should have received base tokens minus net fee (fee-on-received)
        uint256 netFeeETH = (5e18 * 300) / 100000;
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 5e18 - netFeeETH);
    }

    function test_RevertDepositETHZeroValue() public {
        vm.prank(alice);
        vm.expectRevert(LuaRexRouterV1.InvalidValue.selector);
        router.depositETH{value: 0}(block.timestamp + 1 hours);
    }

    // ============ Trusted Router Tests ============

    function test_RevertCreateOrderForNotTrustedRouter() public {
        // Deploy a second router that is NOT trusted
        LuaRexRouterV1 untrustedRouter = new LuaRexRouterV1(address(vault), address(weth), address(mockFactory));

        vm.startPrank(alice);
        baseToken.approve(address(untrustedRouter), type(uint256).max);

        // Untrusted router's deposit calls vault.depositFor which requires trusted router
        vm.expectRevert(LuaRexVault.NotTrustedRouter.selector);
        untrustedRouter.deposit(
            address(baseToken),
            100e18,
            block.timestamp + 1 hours
        );
        vm.stopPrank();
    }

    function test_RevertWhenRouterNotSet() public {
        // Deploy new orderbook without setting trusted router
        vm.prank(owner);
        Orderbook newOrderbook =
            new Orderbook(address(vault), address(baseToken), address(quoteToken), MAKER_FEE, TAKER_FEE);

        mockFactory.registerMarket(address(baseToken), address(quoteToken), address(newOrderbook));
        vault.authorizeMarket(address(newOrderbook));

        // Deposit succeeds (router is trusted on vault), but createOrder fails (router not trusted on orderbook)
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18, block.timestamp + 1 hours);

        vm.expectRevert(Orderbook.NotTrustedRouter.selector);
        router.createOrder(
            IOrderbook(address(newOrderbook)),
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();
    }

    // ============ Multicall Tests ============

    function test_Multicall() public {
        // Encode two deposit calls
        bytes[] memory calls = new bytes[](2);

        calls[0] = abi.encodeWithSelector(router.deposit.selector, address(baseToken), 50e18, block.timestamp + 1 hours);

        calls[1] =
            abi.encodeWithSelector(router.deposit.selector, address(quoteToken), 1000e18, block.timestamp + 1 hours);

        vm.prank(alice);
        router.multicall(calls);

        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 50e18);
        assertEq(vault.getAvailableBalance(alice, address(quoteToken)), 1000e18);
    }

    // ============ Order Matching Tests ============

    function test_DepositAndCreateOrderWithMatching() public {
        // Bob creates a sell order via router
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice creates a matching buy order via router
        // Price crosses (alice buying at 50, bob selling at 50)
        vm.startPrank(alice);
        uint256 orderId = _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(quoteToken),
            1000e18,
            IOrderbook.Side.Buy,
            50 * PRICE_PRECISION,
            10e18, // same amount
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Order should be fully filled (orderId = 0 for fully matched GTC)
        // Or if partial, check alice received base tokens
        assertGt(vault.getAvailableBalance(alice, address(baseToken)), 0);
    }

    function test_FOKOrderViaTrustedRouter() public {
        // Bob creates a sell order via router
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice creates FOK order via router - should fill entirely
        vm.startPrank(alice);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(quoteToken),
            1000e18,
            IOrderbook.Side.Buy,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.FOK,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice should have received all base tokens minus net fee (fee-on-received)
        uint256 netFeeFOK = (10e18 * 300) / 100000;
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 10e18 - netFeeFOK);
    }

    function test_RevertFOKNotEnoughLiquidity() public {
        // Bob creates a small sell order via router
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            5e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            5e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice tries FOK for more than available
        vm.startPrank(alice);
        router.deposit(address(quoteToken), 1000e18, block.timestamp + 1 hours);
        vm.expectRevert(Orderbook.FOKNotFilled.selector);
        router.createOrder(
            IOrderbook(address(orderbook)),
            IOrderbook.Side.Buy,
            50 * PRICE_PRECISION,
            10e18, // wants 10, only 5 available
            IOrderbook.OrderType.FOK,
            block.timestamp + 1 hours
        );
        vm.stopPrank();
    }

    // ============ Router Order Function Tests ============

    function test_CreateOrder() public {
        // Deposit first
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18, block.timestamp + 1 hours);

        uint256 orderId = router.createOrder(
            IOrderbook(address(orderbook)),
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.owner, alice);
        assertEq(uint256(order.side), uint256(Orderbook.Side.Sell));
        assertEq(order.price, 50 * PRICE_PRECISION);
        assertEq(order.amount, 10e18);
        assertTrue(order.active);
    }

    function test_CreateOrderBatch() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18, block.timestamp + 1 hours);

        IOrderbook.OrderParams[] memory params = new IOrderbook.OrderParams[](2);
        params[0] =
            IOrderbook.OrderParams({side: IOrderbook.Side.Sell, price: 50 * PRICE_PRECISION, amount: 5e18});
        params[1] =
            IOrderbook.OrderParams({side: IOrderbook.Side.Sell, price: 55 * PRICE_PRECISION, amount: 5e18});

        uint256[] memory orderIds =
            router.createOrderBatch(IOrderbook(address(orderbook)), params, block.timestamp + 1 hours);
        vm.stopPrank();

        assertEq(orderIds.length, 2);
        Orderbook.Order memory order0 = orderbook.getOrder(orderIds[0]);
        Orderbook.Order memory order1 = orderbook.getOrder(orderIds[1]);
        assertEq(order0.price, 50 * PRICE_PRECISION);
        assertEq(order1.price, 55 * PRICE_PRECISION);
        assertTrue(order0.active);
        assertTrue(order1.active);
    }

    function test_EditOrder() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18, block.timestamp + 1 hours);

        uint256 orderId = router.createOrder(
            IOrderbook(address(orderbook)),
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );

        router.editOrder(IOrderbook(address(orderbook)), orderId, 60 * PRICE_PRECISION, 5e18, block.timestamp + 1 hours);
        vm.stopPrank();

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.price, 60 * PRICE_PRECISION);
        assertEq(order.amount, 5e18);
    }

    function test_EditOrderBatch() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18, block.timestamp + 1 hours);

        IOrderbook.OrderParams[] memory params = new IOrderbook.OrderParams[](2);
        params[0] =
            IOrderbook.OrderParams({side: IOrderbook.Side.Sell, price: 50 * PRICE_PRECISION, amount: 5e18});
        params[1] =
            IOrderbook.OrderParams({side: IOrderbook.Side.Sell, price: 55 * PRICE_PRECISION, amount: 5e18});

        uint256[] memory orderIds =
            router.createOrderBatch(IOrderbook(address(orderbook)), params, block.timestamp + 1 hours);

        IOrderbook.EditParams[] memory edits = new IOrderbook.EditParams[](2);
        edits[0] = IOrderbook.EditParams({orderId: orderIds[0], newPrice: 51 * PRICE_PRECISION, newAmount: 3e18});
        edits[1] = IOrderbook.EditParams({orderId: orderIds[1], newPrice: 56 * PRICE_PRECISION, newAmount: 4e18});

        router.editOrderBatch(IOrderbook(address(orderbook)), edits, block.timestamp + 1 hours);
        vm.stopPrank();

        Orderbook.Order memory order0 = orderbook.getOrder(orderIds[0]);
        Orderbook.Order memory order1 = orderbook.getOrder(orderIds[1]);
        assertEq(order0.price, 51 * PRICE_PRECISION);
        assertEq(order0.amount, 3e18);
        assertEq(order1.price, 56 * PRICE_PRECISION);
        assertEq(order1.amount, 4e18);
    }

    function test_CancelOrder() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18, block.timestamp + 1 hours);

        uint256 orderId = router.createOrder(
            IOrderbook(address(orderbook)),
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );

        router.cancelOrder(IOrderbook(address(orderbook)), orderId);
        vm.stopPrank();

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertFalse(order.active);
        // Funds should be unlocked
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
    }

    function test_CancelOrderBatch() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18, block.timestamp + 1 hours);

        IOrderbook.OrderParams[] memory params = new IOrderbook.OrderParams[](2);
        params[0] =
            IOrderbook.OrderParams({side: IOrderbook.Side.Sell, price: 50 * PRICE_PRECISION, amount: 5e18});
        params[1] =
            IOrderbook.OrderParams({side: IOrderbook.Side.Sell, price: 55 * PRICE_PRECISION, amount: 5e18});

        uint256[] memory orderIds =
            router.createOrderBatch(IOrderbook(address(orderbook)), params, block.timestamp + 1 hours);

        router.cancelOrderBatch(IOrderbook(address(orderbook)), orderIds);
        vm.stopPrank();

        assertFalse(orderbook.getOrder(orderIds[0]).active);
        assertFalse(orderbook.getOrder(orderIds[1]).active);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
    }



    function test_Withdraw() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18, block.timestamp + 1 hours);

        uint256 balanceBefore = baseToken.balanceOf(alice);
        router.withdraw(address(baseToken), 50e18, block.timestamp + 1 hours);
        vm.stopPrank();

        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 50e18);
        assertEq(baseToken.balanceOf(alice), balanceBefore + 50e18);
    }

    function test_Trade() public {
        // Bob creates a resting sell order
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice deposits and uses trade() as a market order
        vm.startPrank(alice);
        router.deposit(address(quoteToken), 1000e18, block.timestamp + 1 hours);
        router.createOrder(
            IOrderbook(address(orderbook)), IOrderbook.Side.Buy, 50 * PRICE_PRECISION, 5e18, IOrderbook.OrderType.IOC, block.timestamp + 1 hours
        );
        vm.stopPrank();

        uint256 netFee = (5e18 * 300) / 100000;
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 5e18 - netFee);
    }

    function test_RevertCreateOrderExpiredDeadline() public {
        vm.warp(1000);

        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18, block.timestamp + 1 hours);

        vm.expectRevert(LuaRexRouterV1.Expired.selector);
        router.createOrder(
            IOrderbook(address(orderbook)),
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            500 // deadline in the past
        );
        vm.stopPrank();
    }

    // ============ swapExactInput Tests ============

    function test_SwapExactInput_BuyBasic() public {
        // Bob creates sell order: 10 base at price 50
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice swaps 500 quote to buy base
        uint256 aliceBaseBefore = baseToken.balanceOf(alice);
        uint256 aliceQuoteBefore = quoteToken.balanceOf(alice);

        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(quoteToken),
            address(baseToken),
            500e18, // amountIn (quote)
            1, // minAmountOut (base)
            alice,
            block.timestamp + 1 hours
        );

        // Alice should have received base tokens (minus taker fee)
        assertTrue(amountOut > 0, "Should receive base tokens");
        assertEq(baseToken.balanceOf(alice), aliceBaseBefore + amountOut, "Base balance mismatch");
        // Alice should have spent quote (some may be refunded)
        assertTrue(quoteToken.balanceOf(alice) < aliceQuoteBefore, "Should have spent quote");

        // No tokens left in router
        assertEq(baseToken.balanceOf(address(router)), 0);
        assertEq(quoteToken.balanceOf(address(router)), 0);
    }

    function test_SwapExactInput_SellBasic() public {
        // Bob creates buy order: 10 base at price 50
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(quoteToken),
            10000e18,
            IOrderbook.Side.Buy,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice sells 5 base
        uint256 aliceQuoteBefore = quoteToken.balanceOf(alice);

        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(baseToken),
            address(quoteToken),
            5e18, // amountIn (base)
            1, // minAmountOut (quote)
            alice,
            block.timestamp + 1 hours
        );

        // Alice should have received quote tokens
        assertTrue(amountOut > 0, "Should receive quote tokens");
        assertEq(quoteToken.balanceOf(alice), aliceQuoteBefore + amountOut, "Quote balance mismatch");

        // No tokens left in router
        assertEq(baseToken.balanceOf(address(router)), 0);
        assertEq(quoteToken.balanceOf(address(router)), 0);
    }

    function test_SwapExactInput_PartialFillReturnsUnspent() public {
        // Bob creates sell order: 2 base at price 50 (cost = 100 quote)
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            2e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice sends 500 quote but only 2 base available (costs ~100 quote)
        uint256 aliceQuoteBefore = quoteToken.balanceOf(alice);

        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(quoteToken), address(baseToken), 500e18, 1, alice, block.timestamp + 1 hours
        );

        // Alice should have received ~2 base (minus fee)
        assertTrue(amountOut > 0, "Should receive some base");
        // Alice should have been refunded most of the 500 quote
        uint256 quoteSpent = aliceQuoteBefore - quoteToken.balanceOf(alice);
        assertTrue(quoteSpent < 150e18, "Should have spent ~100 quote, not 500");

        // No tokens left in router
        assertEq(baseToken.balanceOf(address(router)), 0);
        assertEq(quoteToken.balanceOf(address(router)), 0);
    }

    function test_SwapExactInput_MinAmountOutReverts() public {
        // Bob creates sell order: 1 base at price 50
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            1e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice wants at least 10 base but only 1 available
        vm.prank(alice);
        vm.expectRevert(LuaRexRouterV1.InsufficientOutput.selector);
        router.swapExactInput(
            address(quoteToken),
            address(baseToken),
            5000e18,
            10e18, // minAmountOut — can't be satisfied
            alice,
            block.timestamp + 1 hours
        );
    }

    function test_SwapExactInput_EmptyBookReturnsNothing() public {
        // No orders on book — IOC fills nothing
        vm.prank(alice);
        vm.expectRevert(LuaRexRouterV1.InsufficientOutput.selector);
        router.swapExactInput(
            address(quoteToken),
            address(baseToken),
            500e18,
            1, // even minAmountOut=1 can't be met
            alice,
            block.timestamp + 1 hours
        );
    }

    function test_SwapExactInput_ZeroAmountReverts() public {
        vm.prank(alice);
        vm.expectRevert(LuaRexRouterV1.InvalidAmount.selector);
        router.swapExactInput(address(quoteToken), address(baseToken), 0, 1, alice, block.timestamp + 1 hours);
    }

    function test_SwapExactInput_ExpiredDeadlineReverts() public {
        vm.prank(alice);
        vm.expectRevert(LuaRexRouterV1.Expired.selector);
        router.swapExactInput(address(quoteToken), address(baseToken), 500e18, 1, alice, block.timestamp - 1);
    }

    function test_SwapExactInput_MultiplePriceLevels() public {
        // Bob creates sells at 50, 55, 60
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            2e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        router.createOrder(
            IOrderbook(address(orderbook)),
            IOrderbook.Side.Sell,
            55 * PRICE_PRECISION,
            2e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        router.createOrder(
            IOrderbook(address(orderbook)),
            IOrderbook.Side.Sell,
            60 * PRICE_PRECISION,
            2e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice sends 500 quote — should fill across all 3 levels
        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(quoteToken), address(baseToken), 500e18, 1, alice, block.timestamp + 1 hours
        );

        // Should have filled at least some from multiple levels
        assertTrue(amountOut > 2e18, "Should fill more than one level");

        // No tokens left in router
        assertEq(baseToken.balanceOf(address(router)), 0);
        assertEq(quoteToken.balanceOf(address(router)), 0);
    }

    function test_SwapExactInput_EmptyBookZeroMinSucceeds() public {
        // No orders on book, minAmountOut=0 — should succeed immediately with no token movement
        uint256 aliceQuoteBefore = quoteToken.balanceOf(alice);

        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(quoteToken),
            address(baseToken),
            500e18,
            0, // minAmountOut=0 accepts zero fills
            alice,
            block.timestamp + 1 hours
        );

        assertEq(amountOut, 0, "Should get nothing from empty book");
        // No tokens moved — early return before pull
        assertEq(quoteToken.balanceOf(alice), aliceQuoteBefore, "No input should be pulled");
        assertEq(baseToken.balanceOf(address(router)), 0);
        assertEq(quoteToken.balanceOf(address(router)), 0);
    }

    function test_SwapExactInput_SellPartialFillRefund() public {
        // Bob creates buy for only 3 base at price 50
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(quoteToken),
            10000e18,
            IOrderbook.Side.Buy,
            50 * PRICE_PRECISION,
            3e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice tries to sell 10 base — only 3 can be matched
        uint256 aliceBaseBefore = baseToken.balanceOf(alice);
        uint256 aliceQuoteBefore = quoteToken.balanceOf(alice);

        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(baseToken), address(quoteToken), 10e18, 1, alice, block.timestamp + 1 hours
        );

        // Alice should have received quote from 3 base fill (minus fees)
        assertTrue(amountOut > 0, "Should receive some quote");
        assertEq(quoteToken.balanceOf(alice), aliceQuoteBefore + amountOut, "Quote balance mismatch");
        // Alice should have been refunded 7 base (10 - 3)
        uint256 baseSpent = aliceBaseBefore - baseToken.balanceOf(alice);
        assertEq(baseSpent, 3e18, "Should have spent only 3 base");
        // No tokens stuck in router
        assertEq(baseToken.balanceOf(address(router)), 0);
        assertEq(quoteToken.balanceOf(address(router)), 0);
    }

    function test_SwapExactInput_ExistingVaultBalance() public {
        // Bob creates sell order
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice already has vault balances from a previous deposit
        vm.startPrank(alice);
        router.deposit(address(quoteToken), 1000e18, block.timestamp + 1 hours);
        router.deposit(address(baseToken), 5e18, block.timestamp + 1 hours);
        vm.stopPrank();

        uint256 aliceVaultQuoteBefore = vault.getAvailableBalance(alice, address(quoteToken));
        uint256 aliceVaultBaseBefore = vault.getAvailableBalance(alice, address(baseToken));
        uint256 aliceWalletQuoteBefore = quoteToken.balanceOf(alice);
        uint256 aliceWalletBaseBefore = baseToken.balanceOf(alice);

        // Swap should only use wallet tokens, not vault tokens
        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(quoteToken),
            address(baseToken),
            250e18, // 250 quote from wallet
            1,
            alice,
            block.timestamp + 1 hours
        );

        // Vault balances should be unchanged (snapshot approach)
        assertEq(vault.getAvailableBalance(alice, address(quoteToken)), aliceVaultQuoteBefore, "Vault quote untouched");
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), aliceVaultBaseBefore, "Vault base untouched");
        // Wallet got output, spent input
        assertEq(baseToken.balanceOf(alice), aliceWalletBaseBefore + amountOut, "Wallet base increased");
        assertTrue(quoteToken.balanceOf(alice) < aliceWalletQuoteBefore, "Wallet quote decreased");
        // No tokens stuck in router
        assertEq(baseToken.balanceOf(address(router)), 0);
        assertEq(quoteToken.balanceOf(address(router)), 0);
    }

    function test_SwapExactInput_BuyMultiLevelPartialFill() public {
        // Bob creates sell orders at two price levels:
        // Level 1: 3 base at price 100
        // Level 2: 5 base at price 200
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            100 * PRICE_PRECISION,
            3e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        router.createOrder(
            IOrderbook(address(orderbook)),
            IOrderbook.Side.Sell,
            200 * PRICE_PRECISION,
            5e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice swaps 500 quote via swapExactInput (buy side)
        // ioAmount = 500/100 = 5 base (based on best ask)
        // Level 1: fill 3 @ 100 = 300 cost, available = 200
        // Level 2: want 2 @ 200 = 400, but available = 200 → partial fill 1 @ 200
        // Total: 4 base, 500 cost
        uint256 aliceBaseBefore = baseToken.balanceOf(alice);
        uint256 aliceQuoteBefore = quoteToken.balanceOf(alice);

        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(quoteToken), address(baseToken), 500e18, 1, alice, block.timestamp + 1 hours
        );

        // Should have filled across both levels (more than just the 3 at level 1)
        uint256 expectedBase = 4e18;
        uint256 takerFee = (expectedBase * TAKER_FEE) / 100000;
        uint256 expectedOut = expectedBase - takerFee;

        assertEq(amountOut, expectedOut, "Should fill 4 base across two levels");
        assertEq(baseToken.balanceOf(alice), aliceBaseBefore + amountOut, "Wallet base mismatch");

        // Alice should have spent exactly 500 quote from wallet (300 + 200)
        assertEq(quoteToken.balanceOf(alice), aliceQuoteBefore - 500e18, "Wallet quote mismatch");

        // No vault balance left (swap withdrew everything)
        assertEq(vault.getAvailableBalance(alice, address(quoteToken)), 0, "No quote left in vault");
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 0, "No base left in vault");

        // No tokens stuck in router
        assertEq(baseToken.balanceOf(address(router)), 0);
        assertEq(quoteToken.balanceOf(address(router)), 0);
    }

    function test_SwapExactInput_SellEmptyBookZeroMinRefunds() public {
        // No buy orders — sell IOC fills nothing, minAmountOut=0
        uint256 aliceBaseBefore = baseToken.balanceOf(alice);

        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(baseToken), address(quoteToken), 5e18, 0, alice, block.timestamp + 1 hours
        );

        assertEq(amountOut, 0, "Should get nothing from empty book");
        assertEq(baseToken.balanceOf(alice), aliceBaseBefore, "All base should be refunded");
        assertEq(baseToken.balanceOf(address(router)), 0);
        assertEq(quoteToken.balanceOf(address(router)), 0);
    }

    // ============ Side Inference Tests ============

    function test_SwapExactInput_InfersBuySide_QuoteToBase() public {
        // Market is base/quote. Sending quoteToken in, wanting baseToken out → should infer Buy.
        // Bob creates sell order (asks)
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        uint256 aliceBaseBefore = baseToken.balanceOf(alice);
        uint256 aliceQuoteBefore = quoteToken.balanceOf(alice);

        // tokenIn=quote, tokenOut=base → router should infer Buy side
        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(quoteToken), address(baseToken), 500e18, 1, alice, block.timestamp + 1 hours
        );

        // Alice received base (bought it)
        assertTrue(amountOut > 0, "Should receive base");
        assertEq(baseToken.balanceOf(alice), aliceBaseBefore + amountOut);
        assertTrue(quoteToken.balanceOf(alice) < aliceQuoteBefore, "Should have spent quote");
    }

    function test_SwapExactInput_InfersSellSide_BaseToQuote() public {
        // Market is base/quote. Sending baseToken in, wanting quoteToken out → should infer Sell.
        // Bob creates buy order (bids)
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(quoteToken),
            10000e18,
            IOrderbook.Side.Buy,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        uint256 aliceBaseBefore = baseToken.balanceOf(alice);
        uint256 aliceQuoteBefore = quoteToken.balanceOf(alice);

        // tokenIn=base, tokenOut=quote → router should infer Sell side
        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(baseToken), address(quoteToken), 5e18, 1, alice, block.timestamp + 1 hours
        );

        // Alice received quote (sold base for it)
        assertTrue(amountOut > 0, "Should receive quote");
        assertEq(quoteToken.balanceOf(alice), aliceQuoteBefore + amountOut);
        assertEq(baseToken.balanceOf(alice), aliceBaseBefore - 5e18, "Should have spent all base");
    }

    function test_SwapExactInput_MarketNotFound_RevertsForUnknownPair() public {
        // Use tokens that have no market registered in the factory
        MockToken tokenX = new MockToken("Token X", "X");
        MockToken tokenY = new MockToken("Token Y", "Y");

        tokenX.mint(alice, 1000e18);
        vm.prank(alice);
        tokenX.approve(address(router), type(uint256).max);

        vm.prank(alice);
        vm.expectRevert(LuaRexRouterV1.MarketNotFound.selector);
        router.swapExactInput(address(tokenX), address(tokenY), 100e18, 0, alice, block.timestamp + 1 hours);
    }

    function test_SwapExactInput_SameTokensBothDirections() public {
        // Verify both directions work on the same market:
        // Direction 1: quote → base (buy)
        // Direction 2: base → quote (sell)

        // Bob creates orders on both sides of the book
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(quoteToken),
            10000e18,
            IOrderbook.Side.Buy,
            40 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Direction 1: Alice buys base with quote
        uint256 aliceBaseBefore = baseToken.balanceOf(alice);
        vm.prank(alice);
        uint256 buyOut = router.swapExactInput(
            address(quoteToken), address(baseToken), 250e18, 1, alice, block.timestamp + 1 hours
        );
        assertTrue(buyOut > 0, "Buy direction should fill");
        assertEq(baseToken.balanceOf(alice), aliceBaseBefore + buyOut, "Should receive base from buy");

        // Direction 2: Alice sells base for quote
        uint256 aliceQuoteBefore = quoteToken.balanceOf(alice);
        vm.prank(alice);
        uint256 sellOut = router.swapExactInput(
            address(baseToken), address(quoteToken), 2e18, 1, alice, block.timestamp + 1 hours
        );
        assertTrue(sellOut > 0, "Sell direction should fill");
        assertEq(quoteToken.balanceOf(alice), aliceQuoteBefore + sellOut, "Should receive quote from sell");
    }

    function test_SwapExactInput_CorrectAmountsForInferredBuy() public {
        // Verify the inferred buy side produces the correct fill amounts.
        // Bob sells 5 base at price 100
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            100 * PRICE_PRECISION,
            5e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice swaps exactly 500 quote → should buy 5 base at price 100
        uint256 aliceQuoteBefore = quoteToken.balanceOf(alice);

        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(quoteToken), address(baseToken), 500e18, 1, alice, block.timestamp + 1 hours
        );

        // Expected: 5 base minus taker fee (0.3%)
        uint256 expectedBase = 5e18;
        uint256 takerFeeAmount = (expectedBase * TAKER_FEE) / 100000;
        assertEq(amountOut, expectedBase - takerFeeAmount, "Buy amount should match expected fill minus fee");

        // Alice should have spent exactly 500 quote
        assertEq(quoteToken.balanceOf(alice), aliceQuoteBefore - 500e18, "Should spend exactly 500 quote");
    }

    function test_SwapExactInput_CorrectAmountsForInferredSell() public {
        // Verify the inferred sell side produces the correct fill amounts.
        // Bob bids for 5 base at price 100
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(quoteToken),
            10000e18,
            IOrderbook.Side.Buy,
            100 * PRICE_PRECISION,
            5e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice swaps exactly 5 base → should sell at price 100 for 500 quote
        uint256 aliceBaseBefore = baseToken.balanceOf(alice);

        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(baseToken), address(quoteToken), 5e18, 1, alice, block.timestamp + 1 hours
        );

        // Expected: 500 quote minus taker fee (0.3%)
        uint256 expectedQuote = 500e18;
        uint256 takerFeeAmount = (expectedQuote * TAKER_FEE) / 100000;
        assertEq(amountOut, expectedQuote - takerFeeAmount, "Sell amount should match expected fill minus fee");

        // Alice should have spent exactly 5 base
        assertEq(baseToken.balanceOf(alice), aliceBaseBefore - 5e18, "Should spend exactly 5 base");
    }

    // ============ Recipient Tests ============

    function test_SwapExactInput_OutputGoesToRecipient() public {
        // Bob creates sell order
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        address charlie = makeAddr("charlie");
        uint256 charlieBaseBefore = baseToken.balanceOf(charlie);
        uint256 aliceQuoteBefore = quoteToken.balanceOf(alice);

        // Alice swaps but sends output to charlie
        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(quoteToken), address(baseToken), 500e18, 1, charlie, block.timestamp + 1 hours
        );

        // Charlie received the base tokens
        assertEq(baseToken.balanceOf(charlie), charlieBaseBefore + amountOut, "Recipient should receive output");
        // Alice's base balance unchanged (she's not the recipient)
        assertEq(baseToken.balanceOf(alice), 1000e18, "Caller base balance should be unchanged");
        // Alice spent quote
        assertTrue(quoteToken.balanceOf(alice) < aliceQuoteBefore, "Caller should have spent input");
    }

    function test_SwapExactInput_RefundGoesToCallerNotRecipient() public {
        // Bob creates sell order: only 2 base at price 50 (costs 100 quote)
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            2e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        address charlie = makeAddr("charlie");
        uint256 aliceQuoteBefore = quoteToken.balanceOf(alice);
        uint256 charlieQuoteBefore = quoteToken.balanceOf(charlie);

        // Alice sends 500 quote but only ~100 is needed; refund should go to alice, not charlie
        vm.prank(alice);
        router.swapExactInput(
            address(quoteToken), address(baseToken), 500e18, 1, charlie, block.timestamp + 1 hours
        );

        // Alice should have been refunded most of the 500 quote
        uint256 aliceQuoteSpent = aliceQuoteBefore - quoteToken.balanceOf(alice);
        assertTrue(aliceQuoteSpent < 150e18, "Caller should get refund, spent ~100 not 500");
        // Charlie should not have received any quote refund
        assertEq(quoteToken.balanceOf(charlie), charlieQuoteBefore, "Recipient should not get refund");
    }

    function test_SwapExactInput_RecipientZeroAddressReverts() public {
        vm.prank(alice);
        vm.expectRevert(LuaRexRouterV1.ZeroAddress.selector);
        router.swapExactInput(
            address(quoteToken), address(baseToken), 500e18, 1, address(0), block.timestamp + 1 hours
        );
    }

    function test_SwapExactInput_RecipientIsCaller() public {
        // Verify the common case (recipient == msg.sender) still works correctly
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        uint256 aliceBaseBefore = baseToken.balanceOf(alice);

        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(quoteToken), address(baseToken), 500e18, 1, alice, block.timestamp + 1 hours
        );

        assertEq(baseToken.balanceOf(alice), aliceBaseBefore + amountOut, "Self-recipient should work");
    }

    function test_SwapExactInput_SellOutputGoesToRecipient() public {
        // Test recipient works for sell side too
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(quoteToken),
            10000e18,
            IOrderbook.Side.Buy,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        address charlie = makeAddr("charlie");
        uint256 charlieQuoteBefore = quoteToken.balanceOf(charlie);
        uint256 aliceBaseBefore = baseToken.balanceOf(alice);

        // Alice sells base, sends quote output to charlie
        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(baseToken), address(quoteToken), 5e18, 1, charlie, block.timestamp + 1 hours
        );

        // Charlie received the quote
        assertEq(quoteToken.balanceOf(charlie), charlieQuoteBefore + amountOut, "Recipient should receive sell output");
        // Alice spent base
        assertEq(baseToken.balanceOf(alice), aliceBaseBefore - 5e18, "Caller should spend base");
    }
}

// --- Router Security ---

contract RouterSecurityTest is Test {
    LuaRexRouterV1 public router;
    LuaRexVault public vault;
    Orderbook public orderbook;
    MockFactory public mockFactory;
    MockToken public baseToken;
    MockToken public quoteToken;
    MockWETH public weth;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public attacker = makeAddr("attacker");

    uint256 constant PRICE_PRECISION = 1e18;

    function setUp() public {
        vm.startPrank(owner);

        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");
        weth = new MockWETH();

        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), -50, 300);

        mockFactory = new MockFactory();
        mockFactory.registerMarket(address(baseToken), address(quoteToken), address(orderbook));
        router = new LuaRexRouterV1(address(vault), address(weth), address(mockFactory));

        vault.authorizeMarket(address(orderbook));
        vault.setTrustedRouter(address(router));
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();

        // Fund users
        baseToken.mint(alice, 1_000_000e18);
        quoteToken.mint(alice, 1_000_000e18);
        baseToken.mint(bob, 1_000_000e18);
        quoteToken.mint(bob, 1_000_000e18);
        vm.deal(alice, 100 ether);
        vm.deal(bob, 100 ether);

        vm.prank(alice);
        baseToken.approve(address(router), type(uint256).max);
        vm.prank(alice);
        quoteToken.approve(address(router), type(uint256).max);
        vm.prank(bob);
        baseToken.approve(address(router), type(uint256).max);
        vm.prank(bob);
        quoteToken.approve(address(router), type(uint256).max);
    }

    // ============ Internal Helpers ============

    function _depositAndCreateOrder(
        IOrderbook ob,
        address token,
        uint256 depositAmount,
        IOrderbook.Side side,
        uint256 price,
        uint256 amount,
        IOrderbook.OrderType orderType,
        uint256 deadline
    ) internal returns (uint256) {
        router.deposit(token, depositAmount, deadline);
        return router.createOrder(ob, side, price, amount, orderType, deadline);
    }

    function _depositETHAndCreateOrder(
        IOrderbook ob,
        uint256 ethAmount,
        IOrderbook.Side side,
        uint256 price,
        uint256 amount,
        IOrderbook.OrderType orderType,
        uint256 deadline
    ) internal returns (uint256) {
        router.depositETH{value: ethAmount}(deadline);
        return router.createOrder(ob, side, price, amount, orderType, deadline);
    }

    // ============ Basic Functionality ============

    function test_Deposit() public {
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18, block.timestamp + 1000);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
    }

    function test_DepositThenCreateOrder() public {
        vm.startPrank(alice);
        uint256 orderId = _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1000
        );
        vm.stopPrank();
        assertTrue(orderId > 0);
    }

    // ============ Deadline Tests ============

    function test_RevertOnExpiredDeadline() public {
        vm.prank(alice);
        vm.expectRevert(LuaRexRouterV1.Expired.selector);
        router.deposit(address(baseToken), 100e18, block.timestamp - 1);
    }

    function test_DeadlineExactlyNow() public {
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18, block.timestamp);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
    }

    // ============ Zero Amount Tests ============

    function test_RevertOnZeroDeposit() public {
        vm.prank(alice);
        vm.expectRevert(LuaRexRouterV1.InvalidAmount.selector);
        router.deposit(address(baseToken), 0, block.timestamp + 1000);
    }

    function test_RevertOnZeroETHDeposit() public {
        vm.prank(alice);
        vm.expectRevert(LuaRexRouterV1.InvalidValue.selector);
        router.depositETH{value: 0}(block.timestamp + 1000);
    }

    // ============ ETH Handling ============

    function test_DepositETH() public {
        vm.prank(alice);
        router.depositETH{value: 1 ether}(block.timestamp + 1000);
        assertEq(vault.getAvailableBalance(alice, address(weth)), 1 ether);
    }

    function test_WithdrawETH() public {
        vm.startPrank(alice);
        router.depositETH{value: 1 ether}(block.timestamp + 1000);
        uint256 balanceBefore = alice.balance;
        router.withdrawETH(1 ether, block.timestamp + 1000);
        assertEq(alice.balance, balanceBefore + 1 ether);
        vm.stopPrank();
    }

    function test_RevertOnReceiveETHFromNonWETH() public {
        vm.prank(alice);
        (bool success,) = address(router).call{value: 1 ether}("");
        assertFalse(success);
    }

    function test_WithdrawETHToContractThatReverts() public {
        vm.prank(owner);
        vault.setTrustedRouter(address(this));

        RevertOnReceive malicious = new RevertOnReceive(router);
        vm.deal(address(malicious), 10 ether);

        vm.prank(address(malicious));
        weth.deposit{value: 1 ether}();
        vm.prank(address(malicious));
        weth.approve(address(vault), 1 ether);
        vm.prank(address(malicious));
        vault.deposit(address(weth), 1 ether);

        vm.prank(owner);
        vault.setTrustedRouter(address(router));

        vm.expectRevert(LuaRexRouterV1.ETHTransferFailed.selector);
        malicious.withdrawETH(1 ether, block.timestamp + 1000);

        // Can still withdraw WETH directly
        vm.prank(address(malicious));
        vault.withdraw(address(weth), 1 ether);
        assertEq(weth.balanceOf(address(malicious)), 1 ether);
    }

    // ============ Reentrancy Protection ============

    function test_ReentrancyProtectionOnWithdrawETH() public {
        vm.prank(owner);
        vault.setTrustedRouter(address(this));

        ReentrantReceiver reentrant = new ReentrantReceiver(router, 5);
        // Fund with exactly the amount needed for WETH deposit
        vm.deal(address(reentrant), 5 ether);

        vm.prank(address(reentrant));
        weth.deposit{value: 5 ether}();
        vm.prank(address(reentrant));
        weth.approve(address(vault), 5 ether);
        vm.prank(address(reentrant));
        vault.deposit(address(weth), 5 ether);

        // Attacker now has 0 ETH and 5 WETH in vault
        assertEq(address(reentrant).balance, 0);

        vm.prank(owner);
        vault.setTrustedRouter(address(router));

        // Attempt reentrant withdrawal - reentrancy guard blocks additional withdrawals
        reentrant.withdrawETH(1 ether, block.timestamp + 1000);

        // Only 1 ether withdrawn due to reentrancy guard (reentrant calls silently fail)
        assertEq(vault.getAvailableBalance(address(reentrant), address(weth)), 4 ether);
        assertEq(address(reentrant).balance, 1 ether);
        assertEq(reentrant.attackCount(), 1); // Only 1 attack attempt (the first reentry)
    }

    // ============ WETH Validation ============

    function test_DepositETHOnNonWETHOrderbook() public {
        vm.prank(owner);
        Orderbook nonWETH = new Orderbook(address(vault), address(baseToken), address(quoteToken), -50, 300);
        mockFactory.registerMarket(address(baseToken), address(quoteToken), address(nonWETH));
        vm.prank(owner);
        vault.authorizeMarket(address(nonWETH));
        vm.prank(owner);
        nonWETH.setTrustedRouter(address(router));

        // ETH deposit succeeds (wraps to WETH in vault), but creating a buy order on a
        // non-WETH orderbook fails because the user has no quoteToken balance in vault
        vm.startPrank(alice);
        router.depositETH{value: 1 ether}(block.timestamp + 1000);
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        router.createOrder(
            IOrderbook(address(nonWETH)),
            IOrderbook.Side.Buy,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1000
        );
        vm.stopPrank();
    }

    function test_DepositETHOnWETHQuoteOrderbook() public {
        vm.prank(owner);
        Orderbook wethQuote = new Orderbook(address(vault), address(baseToken), address(weth), -50, 300);
        mockFactory.registerMarket(address(baseToken), address(weth), address(wethQuote));
        vm.prank(owner);
        vault.authorizeMarket(address(wethQuote));
        vm.prank(owner);
        wethQuote.setTrustedRouter(address(router));

        vm.startPrank(alice);
        uint256 orderId = _depositETHAndCreateOrder(
            IOrderbook(address(wethQuote)),
            1 ether,
            IOrderbook.Side.Buy,
            50 * PRICE_PRECISION,
            0.01e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1000
        );
        vm.stopPrank();
        assertTrue(orderId > 0);
    }

    // ============ Fake Orderbook ============

    function test_FakeOrderbookCannotStealFunds() public {
        // Router validates orderbooks against the factory — fake orderbooks are rejected immediately
        FakeOrderbook fake = new FakeOrderbook(address(baseToken), address(quoteToken));

        vm.startPrank(alice);
        router.deposit(address(baseToken), 50e18, block.timestamp + 1000);

        vm.expectRevert(LuaRexRouterV1.MarketNotFound.selector);
        router.createOrder(
            IOrderbook(address(fake)),
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1000
        );
        vm.stopPrank();

        // Funds remain safe in vault
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 50e18);
        assertEq(baseToken.balanceOf(address(fake)), 0);
    }

    // ============ Amount Mismatch ============

    function test_DepositLessThanOrderAmount() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 5e18, block.timestamp + 1000);
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        router.createOrder(
            IOrderbook(address(orderbook)),
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1000
        );
        vm.stopPrank();
    }

    function test_DepositMoreThanOrderAmount() public {
        vm.startPrank(alice);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1000
        );
        vm.stopPrank();
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 90e18);
    }

    // ============ Multicall ============

    function test_MulticallDeposits() public {
        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeWithSelector(router.deposit.selector, address(baseToken), 50e18, block.timestamp + 1000);
        calls[1] = abi.encodeWithSelector(router.deposit.selector, address(quoteToken), 100e18, block.timestamp + 1000);

        vm.prank(alice);
        router.multicall(calls);

        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 50e18);
        assertEq(vault.getAvailableBalance(alice, address(quoteToken)), 100e18);
    }

    function test_MulticallAtomicRevert() public {
        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeWithSelector(router.deposit.selector, address(baseToken), 50e18, block.timestamp + 1000);
        calls[1] = abi.encodeWithSelector(router.deposit.selector, address(baseToken), 0, block.timestamp + 1000);

        vm.prank(alice);
        vm.expectRevert(LuaRexRouterV1.InvalidAmount.selector);
        router.multicall(calls);

        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 0);
    }

    // ============ Owner Functions ============

    function test_OnlyOwnerCanTransferOwnership() public {
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        router.transferOwnership(attacker);
    }

    function test_TransferOwnership() public {
        vm.prank(owner);
        router.transferOwnership(alice);
        // 2-step: owner unchanged until accepted
        assertEq(router.owner(), owner);
        assertEq(router.pendingOwner(), alice);

        vm.prank(alice);
        router.acceptOwnership();
        assertEq(router.owner(), alice);
    }

    function test_OnlyOwnerCanRescueTokens() public {
        baseToken.mint(address(router), 100e18);
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        router.rescueTokens(address(baseToken), attacker, 100e18);
    }

    function test_RescueTokens() public {
        baseToken.mint(address(router), 100e18);
        vm.prank(owner);
        router.rescueTokens(address(baseToken), owner, 100e18);
        assertEq(baseToken.balanceOf(owner), 100e18);
    }

    function test_OnlyOwnerCanRescueETH() public {
        vm.deal(address(router), 1 ether);
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        router.rescueETH(attacker);
    }

    function test_RescueETH() public {
        vm.deal(address(router), 1 ether);
        vm.prank(owner);
        router.rescueETH(owner);
        assertEq(address(router).balance, 0);
    }

    function test_CannotRescueNoETH() public {
        vm.prank(owner);
        vm.expectRevert(LuaRexRouterV1.NoETHToRescue.selector);
        router.rescueETH(owner);
    }

    // ============ No Token Leftover ============

    function test_NoTokensLeftInRouter() public {
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18, block.timestamp + 1000);
        assertEq(baseToken.balanceOf(address(router)), 0);
    }

    function test_NoWETHLeftAfterDeposit() public {
        vm.prank(alice);
        router.depositETH{value: 1 ether}(block.timestamp + 1000);
        assertEq(weth.balanceOf(address(router)), 0);
    }

    function test_NoETHLeftAfterWithdraw() public {
        vm.startPrank(alice);
        router.depositETH{value: 1 ether}(block.timestamp + 1000);
        router.withdrawETH(1 ether, block.timestamp + 1000);
        vm.stopPrank();
        assertEq(address(router).balance, 0);
    }

    // ============ Large/Small Amounts ============

    function test_LargeDeposit() public {
        uint256 large = 1e30;
        baseToken.mint(alice, large);
        vm.prank(alice);
        baseToken.approve(address(router), large);
        vm.prank(alice);
        router.deposit(address(baseToken), large, block.timestamp + 1000);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), large);
    }

    function test_SmallDeposit() public {
        vm.prank(alice);
        router.deposit(address(baseToken), 1, block.timestamp + 1000);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 1);
    }

    // ============ Trade Functions ============

    function test_DepositAndTrade() public {
        // Alice creates a sell order
        vm.startPrank(alice);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            50 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1000
        );
        vm.stopPrank();

        // Bob deposits then trades against Alice's order
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 1000e18, block.timestamp + 1000);
        router.createOrder(
            IOrderbook(address(orderbook)), IOrderbook.Side.Buy, 50 * PRICE_PRECISION, 5e18, IOrderbook.OrderType.IOC, block.timestamp + 1000
        );
        vm.stopPrank();

        assertTrue(vault.getAvailableBalance(bob, address(baseToken)) > 0);
    }

    // ============ Gas Test ============

    function test_DepositWithinGasLimit() public {
        uint256 gasBefore = gasleft();
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18, block.timestamp + 1000);
        uint256 gasUsed = gasBefore - gasleft();
        assertLt(gasUsed, 200_000);
    }

    // ============ Budget Protection Tests ============

    /// @dev Demonstrates the gapped-book attack vector that previously drained
    ///      a user's pre-existing vault balance via swapExactInput on the buy side.
    ///      The fix uses marketBuyFor with a quote budget cap to prevent overspending.
    function test_SwapExactInput_GappedBook_ProtectsPreExistingBalance() public {
        address attacker = makeAddr("attacker");
        baseToken.mint(attacker, 1_000_000e18);
        quoteToken.mint(attacker, 1_000_000e18);

        // Attacker places sell at a very low price (dust bait)
        vm.startPrank(attacker);
        baseToken.approve(address(router), type(uint256).max);
        router.deposit(address(baseToken), 100e18, block.timestamp + 1 hours);
        router.createOrder(
            IOrderbook(address(orderbook)),
            IOrderbook.Side.Sell,
            1 * PRICE_PRECISION, // 1 quote per base — very cheap
            1e18, // 1 base
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );

        // Attacker places sell at a hugely inflated price
        router.deposit(address(baseToken), 100e18, block.timestamp + 1 hours);
        router.createOrder(
            IOrderbook(address(orderbook)),
            IOrderbook.Side.Sell,
            10000 * PRICE_PRECISION, // 10,000 quote per base — 10,000x markup
            100e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Victim has large pre-existing vault balance
        vm.startPrank(alice);
        router.deposit(address(quoteToken), 50_000e18, block.timestamp + 1 hours);

        uint256 vaultQuoteBefore = vault.getAvailableBalance(alice, address(quoteToken));
        assertEq(vaultQuoteBefore, 50_000e18, "Pre-existing vault balance");

        // Victim swaps just 2 QUOTE for BASE (tiny swap on gapped book).
        // bestAsk = 1 PRICE_PRECISION → ioAmount = 2e18 base tokens.
        // IOC fills 1 base at price 1 (cost 1 quote). The second level at 10,000
        // would cost 10,000 quote, but the IOC can only access amountIn (2 QUOTE)
        // because pre-existing balance was temporarily isolated.
        uint256 amountOut = router.swapExactInput(
            address(quoteToken),
            address(baseToken),
            2e18, // only 2 QUOTE
            0, // no minAmountOut
            alice,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Swap succeeded — got at least the fill at price 1
        assertTrue(amountOut > 0, "Got base tokens");
        // Victim's pre-existing vault balance is fully preserved
        assertEq(vault.getAvailableBalance(alice, address(quoteToken)), vaultQuoteBefore, "Vault balance safe");
    }

    /// @dev Normal swaps still work fine — the protection only triggers on overspend.
    function test_SwapExactInput_NormalBuy_WithExistingVaultBalance() public {
        // Bob places a sell at a fair price
        vm.startPrank(bob);
        router.deposit(address(baseToken), 50e18, block.timestamp + 1 hours);
        router.createOrder(
            IOrderbook(address(orderbook)),
            IOrderbook.Side.Sell,
            100 * PRICE_PRECISION, // 100 quote per base
            50e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice has pre-existing vault balance
        vm.startPrank(alice);
        router.deposit(address(quoteToken), 10_000e18, block.timestamp + 1 hours);

        uint256 vaultQuoteBefore = vault.getAvailableBalance(alice, address(quoteToken));

        // Alice swaps 500 QUOTE for BASE — single price level, should work normally
        uint256 amountOut = router.swapExactInput(
            address(quoteToken),
            address(baseToken),
            500e18, // 500 QUOTE → ~5 BASE at price 100
            1, // at least 1 base
            alice,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        assertTrue(amountOut > 0, "Got base tokens");
        // Vault quote balance should be unchanged (only wallet tokens spent)
        assertEq(vault.getAvailableBalance(alice, address(quoteToken)), vaultQuoteBefore, "Vault quote untouched");
    }

    // ============ marketBuyFor Tests ============

    /// @dev Budget exhausted across multiple price levels — stops matching when budget runs out
    function test_MarketBuyFor_BudgetExhausted() public {
        // Bob creates sell orders at 3 price levels:
        // Level 1: 5 base at 100 (cost = 500)
        // Level 2: 5 base at 200 (cost = 1000)
        // Level 3: 5 base at 300 (cost = 1500)
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            100 * PRICE_PRECISION,
            5e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        router.createOrder(
            IOrderbook(address(orderbook)),
            IOrderbook.Side.Sell,
            200 * PRICE_PRECISION,
            5e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        router.createOrder(
            IOrderbook(address(orderbook)),
            IOrderbook.Side.Sell,
            300 * PRICE_PRECISION,
            5e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice swaps 800 QUOTE — should fill Level 1 (500) + partial Level 2 (300)
        uint256 aliceBaseBefore = baseToken.balanceOf(alice);
        uint256 aliceQuoteBefore = quoteToken.balanceOf(alice);

        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(quoteToken), address(baseToken), 800e18, 1, alice, block.timestamp + 1 hours
        );

        assertTrue(amountOut > 0, "Should fill across levels");
        // Should get 5 base from level 1 + ~1.5 base from level 2 (300/200=1.5)
        // Budget: 500 (level 1) + 300 (partial level 2) = 800 total
        uint256 quoteSpent = aliceQuoteBefore - quoteToken.balanceOf(alice);
        assertLe(quoteSpent, 800e18, "Should not overspend budget");
        // Level 3 should be untouched
        assertTrue(quoteSpent <= 800e18, "Should stop before level 3");

        // No tokens stuck
        assertEq(baseToken.balanceOf(address(router)), 0);
        assertEq(quoteToken.balanceOf(address(router)), 0);
    }

    /// @dev Last fill at budget boundary is correctly constrained
    function test_MarketBuyFor_PartialFillAtBudgetBoundary() public {
        // Bob creates sell: 10 base at price 100 (total cost = 1000)
        vm.startPrank(bob);
        _depositAndCreateOrder(
            IOrderbook(address(orderbook)),
            address(baseToken),
            100e18,
            IOrderbook.Side.Sell,
            100 * PRICE_PRECISION,
            10e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Alice sends 350 QUOTE — can only buy 3.5 base at price 100 (350/100)
        uint256 aliceBaseBefore = baseToken.balanceOf(alice);
        uint256 aliceQuoteBefore = quoteToken.balanceOf(alice);

        vm.prank(alice);
        uint256 amountOut = router.swapExactInput(
            address(quoteToken), address(baseToken), 350e18, 1, alice, block.timestamp + 1 hours
        );

        assertTrue(amountOut > 0, "Should partial fill");
        uint256 quoteSpent = aliceQuoteBefore - quoteToken.balanceOf(alice);
        assertLe(quoteSpent, 350e18, "Should not overspend budget");
        // Should have gotten ~3.5 base (minus fees)
        uint256 baseFilled = 35e17; // 3.5 base
        uint256 expectedFee = (baseFilled * 300) / 100000;
        assertEq(amountOut, baseFilled - expectedFee, "Partial fill should be budget-constrained");

        // No tokens stuck
        assertEq(baseToken.balanceOf(address(router)), 0);
        assertEq(quoteToken.balanceOf(address(router)), 0);
    }
}
