// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Script, console} from "forge-std/Script.sol";
import {Orderbook} from "../src/Orderbook.sol";
import {OrderbookLens} from "../src/OrderbookLens.sol";
import {LuaRexVault} from "../src/LuaRexVault.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract MockToken is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {
        _mint(msg.sender, 10_000_000e18);
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Router for benchmarking - mirrors LuaRexRouterV1 functionality
contract BenchmarkRouter {
    LuaRexVault public immutable vault;

    constructor(address _vault) {
        vault = LuaRexVault(_vault);
    }

    function deposit(address token, uint256 amount) external {
        ERC20(token).transferFrom(msg.sender, address(this), amount);
        ERC20(token).approve(address(vault), amount);
        vault.depositFor(token, amount, msg.sender);
    }

    function withdraw(address token, uint256 amount) external {
        vault.withdrawFor(token, amount, msg.sender, msg.sender);
    }

    function createOrder(Orderbook orderbook, Orderbook.Side side, uint256 price, uint256 amount)
        external
        returns (uint256)
    {
        return orderbook.createOrderFor(msg.sender, side, price, amount, Orderbook.OrderType.GTC);
    }

    function createOrderWithType(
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

    function editOrder(Orderbook orderbook, uint256 orderId, uint256 newPrice, uint256 newAmount) external {
        orderbook.editOrderFor(msg.sender, orderId, newPrice, newAmount);
    }

    function editOrderBatch(Orderbook orderbook, Orderbook.EditParams[] calldata edits) external {
        orderbook.editOrderBatchFor(msg.sender, edits);
    }

    function cancelOrder(Orderbook orderbook, uint256 orderId) external {
        orderbook.cancelOrderFor(msg.sender, orderId);
    }

    function cancelOrderBatch(Orderbook orderbook, uint256[] calldata orderIds) external {
        orderbook.cancelOrderBatchFor(msg.sender, orderIds);
    }



    function trade(Orderbook orderbook, Orderbook.Side side, uint256 amount, uint256 limitPrice) external {
        orderbook.createOrderFor(msg.sender, side, limitPrice, amount, Orderbook.OrderType.IOC);
    }
}

contract GasBenchmark is Script {
    Orderbook public orderbook;
    OrderbookLens public lens;
    LuaRexVault public vault;
    BenchmarkRouter public router;
    MockToken public baseToken;
    MockToken public quoteToken;

    // Use separate addresses for maker and taker
    address public maker;
    address public taker;

    uint256 constant PRICE_PRECISION = 1e18;

    function run() external {
        vm.startBroadcast();

        _printHeader("LUAREX DEX GAS BENCHMARK");

        // ============ DEPLOYMENT ============
        _printSection("DEPLOYMENT COSTS");

        uint256 gasBefore = gasleft();
        baseToken = new MockToken("Base Token", "BASE");
        uint256 gasAfter = gasleft();
        console.log("MockToken deployment:        ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        quoteToken = new MockToken("Quote Token", "QUOTE");
        gasAfter = gasleft();

        gasBefore = gasleft();
        vault = new LuaRexVault();
        gasAfter = gasleft();
        console.log("LuaRexVault deployment:      ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        orderbook = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            -50, // -0.05% maker rebate
            300 // 0.3% taker fee
        );
        gasAfter = gasleft();
        console.log("Orderbook deployment:        ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        router = new BenchmarkRouter(address(vault));
        gasAfter = gasleft();
        console.log("BenchmarkRouter deployment:  ", gasBefore - gasAfter, "gas");

        lens = new OrderbookLens();

        // Setup
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        vault.allowToken(address(baseToken));
        vault.allowToken(address(quoteToken));
        orderbook.setTrustedRouter(address(router));
        // Setup maker (msg.sender) and taker addresses
        maker = msg.sender;
        taker = address(0x1234567890123456789012345678901234567890); // Taker address

        // Fund maker
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);

        // Fund taker
        baseToken.mint(taker, 10_000_000e18);
        quoteToken.mint(taker, 10_000_000e18);
        vm.stopBroadcast();
        vm.startPrank(taker);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        router.deposit(address(baseToken), 1_000_000e18);
        router.deposit(address(quoteToken), 5_000_000e18);
        vm.stopPrank();
        vm.startBroadcast();

        // ============ VAULT OPERATIONS ============
        _printSection("VAULT OPERATIONS");

        gasBefore = gasleft();
        router.deposit(address(baseToken), 100000e18);
        gasAfter = gasleft();
        console.log("Deposit (first token):       ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        router.deposit(address(baseToken), 100000e18);
        gasAfter = gasleft();
        console.log("Deposit (same token again):  ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        router.deposit(address(quoteToken), 5000000e18);
        gasAfter = gasleft();
        console.log("Deposit (second token):      ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        router.withdraw(address(baseToken), 1000e18);
        gasAfter = gasleft();
        console.log("Withdraw:                    ", gasBefore - gasAfter, "gas");

        // ============ CREATE ORDER ============
        _printSection("CREATE ORDER (GTC)");

        gasBefore = gasleft();
        uint256 order1 = router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 100e18);
        gasAfter = gasleft();
        console.log("First order (new price lvl): ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        uint256 order2 = router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 50e18);
        gasAfter = gasleft();
        console.log("Same price level:            ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        uint256 order3 = router.createOrder(orderbook, Orderbook.Side.Sell, 101 * PRICE_PRECISION, 75e18);
        gasAfter = gasleft();
        console.log("New price level (2nd):       ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        router.createOrder(orderbook, Orderbook.Side.Sell, 102 * PRICE_PRECISION, 100e18);
        gasAfter = gasleft();
        console.log("New price level (3rd):       ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        router.createOrder(orderbook, Orderbook.Side.Buy, 95 * PRICE_PRECISION, 100e18);
        gasAfter = gasleft();
        console.log("Buy order (first):           ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        router.createOrder(orderbook, Orderbook.Side.Buy, 94 * PRICE_PRECISION, 100e18);
        gasAfter = gasleft();
        console.log("Buy order (2nd price lvl):   ", gasBefore - gasAfter, "gas");

        // ============ ORDER TYPES ============
        _printSection("ORDER TYPES");

        gasBefore = gasleft();
        router.createOrderWithType(
            orderbook, Orderbook.Side.Sell, 103 * PRICE_PRECISION, 50e18, Orderbook.OrderType.PostOnly
        );
        gasAfter = gasleft();
        console.log("PostOnly order:              ", gasBefore - gasAfter, "gas");

        // Use taker for IOC/FOK orders that match against maker's sell orders
        vm.stopBroadcast();
        vm.startPrank(taker);

        gasBefore = gasleft();
        router.createOrderWithType(orderbook, Orderbook.Side.Buy, 100 * PRICE_PRECISION, 10e18, Orderbook.OrderType.IOC);
        gasAfter = gasleft();
        console.log("IOC order (partial fill):    ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        router.createOrderWithType(orderbook, Orderbook.Side.Buy, 100 * PRICE_PRECISION, 50e18, Orderbook.OrderType.FOK);
        gasAfter = gasleft();
        console.log("FOK order (full fill):       ", gasBefore - gasAfter, "gas");

        vm.stopPrank();
        vm.startBroadcast();

        // Refill sell side for more tests
        router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 200e18);

        // ============ EDIT ORDER ============
        _printSection("EDIT ORDER");

        gasBefore = gasleft();
        router.editOrder(orderbook, order1, 99 * PRICE_PRECISION, 0);
        gasAfter = gasleft();
        console.log("Edit price only:             ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        router.editOrder(orderbook, order2, 0, 75e18);
        gasAfter = gasleft();
        console.log("Edit amount (increase):      ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        router.editOrder(orderbook, order3, 100 * PRICE_PRECISION, 50e18);
        gasAfter = gasleft();
        console.log("Edit price + amount:         ", gasBefore - gasAfter, "gas");

        // Create more orders for batch edit test
        uint256 editBatch1 = router.createOrder(orderbook, Orderbook.Side.Sell, 110 * PRICE_PRECISION, 20e18);
        uint256 editBatch2 = router.createOrder(orderbook, Orderbook.Side.Sell, 111 * PRICE_PRECISION, 20e18);
        uint256 editBatch3 = router.createOrder(orderbook, Orderbook.Side.Sell, 112 * PRICE_PRECISION, 20e18);
        uint256 editBatch4 = router.createOrder(orderbook, Orderbook.Side.Sell, 113 * PRICE_PRECISION, 20e18);
        uint256 editBatch5 = router.createOrder(orderbook, Orderbook.Side.Sell, 114 * PRICE_PRECISION, 20e18);

        Orderbook.EditParams[] memory editParams = new Orderbook.EditParams[](5);
        editParams[0] = Orderbook.EditParams({orderId: editBatch1, newPrice: 115 * PRICE_PRECISION, newAmount: 0});
        editParams[1] = Orderbook.EditParams({orderId: editBatch2, newPrice: 116 * PRICE_PRECISION, newAmount: 0});
        editParams[2] = Orderbook.EditParams({orderId: editBatch3, newPrice: 117 * PRICE_PRECISION, newAmount: 0});
        editParams[3] = Orderbook.EditParams({orderId: editBatch4, newPrice: 118 * PRICE_PRECISION, newAmount: 0});
        editParams[4] = Orderbook.EditParams({orderId: editBatch5, newPrice: 119 * PRICE_PRECISION, newAmount: 0});

        gasBefore = gasleft();
        router.editOrderBatch(orderbook, editParams);
        gasAfter = gasleft();
        console.log("Edit batch (5 orders):       ", gasBefore - gasAfter, "gas");
        console.log("  Per order average:         ", (gasBefore - gasAfter) / 5, "gas");

        // ============ TRADE (IOC) ============
        _printSection("TRADE (IOC ORDER)");

        // Setup fresh orderbook state (maker creates sell orders)
        router.createOrder(orderbook, Orderbook.Side.Sell, 105 * PRICE_PRECISION, 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 106 * PRICE_PRECISION, 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 107 * PRICE_PRECISION, 100e18);

        // Taker executes trades against maker's orders
        vm.stopBroadcast();
        vm.startPrank(taker);

        gasBefore = gasleft();
        router.trade(orderbook, Orderbook.Side.Buy, 50e18, 110 * PRICE_PRECISION);
        gasAfter = gasleft();
        console.log("Partial fill (1 order):      ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        router.trade(orderbook, Orderbook.Side.Buy, 100e18, 110 * PRICE_PRECISION);
        gasAfter = gasleft();
        console.log("Fill spanning 2 orders:      ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        router.trade(orderbook, Orderbook.Side.Buy, 200e18, 110 * PRICE_PRECISION);
        gasAfter = gasleft();
        console.log("Fill spanning 3+ orders:     ", gasBefore - gasAfter, "gas");

        vm.stopPrank();
        vm.startBroadcast();

        // Sell side trades (maker creates buy order)
        router.createOrder(orderbook, Orderbook.Side.Buy, 90 * PRICE_PRECISION, 100e18);

        // Taker sells against maker's buy order
        vm.stopBroadcast();
        vm.startPrank(taker);

        gasBefore = gasleft();
        router.trade(orderbook, Orderbook.Side.Sell, 50e18, 85 * PRICE_PRECISION);
        gasAfter = gasleft();
        console.log("Sell trade (partial):        ", gasBefore - gasAfter, "gas");

        vm.stopPrank();
        vm.startBroadcast();

        // ============ CANCEL ORDER ============
        _printSection("CANCEL ORDER");

        uint256 cancelId1 = router.createOrder(orderbook, Orderbook.Side.Sell, 150 * PRICE_PRECISION, 50e18);
        uint256 cancelId2 = router.createOrder(orderbook, Orderbook.Side.Sell, 151 * PRICE_PRECISION, 50e18);
        uint256 cancelId3 = router.createOrder(orderbook, Orderbook.Side.Sell, 152 * PRICE_PRECISION, 50e18);

        gasBefore = gasleft();
        router.cancelOrder(orderbook, cancelId1);
        gasAfter = gasleft();
        console.log("Cancel single order:         ", gasBefore - gasAfter, "gas");

        uint256[] memory cancelIds = new uint256[](2);
        cancelIds[0] = cancelId2;
        cancelIds[1] = cancelId3;

        gasBefore = gasleft();
        router.cancelOrderBatch(orderbook, cancelIds);
        gasAfter = gasleft();
        console.log("Cancel batch (2 orders):     ", gasBefore - gasAfter, "gas");

        // Cancel batch (4 orders)
        uint256 cb1 = router.createOrder(orderbook, Orderbook.Side.Sell, 160 * PRICE_PRECISION, 50e18);
        uint256 cb2 = router.createOrder(orderbook, Orderbook.Side.Sell, 161 * PRICE_PRECISION, 50e18);
        uint256 cb3 = router.createOrder(orderbook, Orderbook.Side.Sell, 162 * PRICE_PRECISION, 50e18);
        uint256 cb4 = router.createOrder(orderbook, Orderbook.Side.Sell, 163 * PRICE_PRECISION, 50e18);
        uint256[] memory cancelBatch4 = new uint256[](4);
        cancelBatch4[0] = cb1;
        cancelBatch4[1] = cb2;
        cancelBatch4[2] = cb3;
        cancelBatch4[3] = cb4;

        gasBefore = gasleft();
        router.cancelOrderBatch(orderbook, cancelBatch4);
        gasAfter = gasleft();
        console.log("Cancel batch (4 orders):     ", gasBefore - gasAfter, "gas");

        // ============ BATCH OPERATIONS ============
        _printSection("BATCH OPERATIONS");

        Orderbook.OrderParams[] memory batchParams = new Orderbook.OrderParams[](5);
        for (uint256 i = 0; i < 5; i++) {
            batchParams[i] = Orderbook.OrderParams({
                side: Orderbook.Side.Sell, price: (200 + i) * PRICE_PRECISION, amount: 10e18
            });
        }

        gasBefore = gasleft();
        router.createOrderBatch(orderbook, batchParams);
        gasAfter = gasleft();
        console.log("Create batch (5 orders):     ", gasBefore - gasAfter, "gas");
        console.log("  Per order average:         ", (gasBefore - gasAfter) / 5, "gas");

        Orderbook.OrderParams[] memory batchParams10 = new Orderbook.OrderParams[](10);
        for (uint256 i = 0; i < 10; i++) {
            batchParams10[i] = Orderbook.OrderParams({
                side: Orderbook.Side.Buy, price: (50 + i) * PRICE_PRECISION, amount: 10e18
            });
        }

        gasBefore = gasleft();
        router.createOrderBatch(orderbook, batchParams10);
        gasAfter = gasleft();
        console.log("Create batch (10 orders):    ", gasBefore - gasAfter, "gas");
        console.log("  Per order average:         ", (gasBefore - gasAfter) / 10, "gas");

        // ============ VIEW FUNCTIONS ============
        _printSection("VIEW FUNCTIONS");

        gasBefore = gasleft();
        orderbook.getBestBid();
        gasAfter = gasleft();
        console.log("getBestBid():                ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        orderbook.getBestAsk();
        gasAfter = gasleft();
        console.log("getBestAsk():                ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        lens.getSpread(orderbook);
        gasAfter = gasleft();
        console.log("getSpread():                 ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        lens.getMidPrice(orderbook);
        gasAfter = gasleft();
        console.log("getMidPrice():               ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        vault.getAvailableBalance(msg.sender, address(baseToken));
        gasAfter = gasleft();
        console.log("getAvailableBalance():       ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        orderbook.getOrder(1);
        gasAfter = gasleft();
        console.log("getOrder():                  ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        orderbook.getUserOrders(maker);
        gasAfter = gasleft();
        console.log("getUserOrders():             ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        lens.getActiveOrders(orderbook, maker);
        gasAfter = gasleft();
        console.log("getActiveOrders():           ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        orderbook.getPriceLevels(Orderbook.Side.Sell);
        gasAfter = gasleft();
        console.log("getPriceLevels():            ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        lens.getOrderbookDepth(orderbook, Orderbook.Side.Sell, 5);
        gasAfter = gasleft();
        console.log("getOrderbookDepth(5):        ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        lens.getOrderbookDepth(orderbook, Orderbook.Side.Sell, 10);
        gasAfter = gasleft();
        console.log("getOrderbookDepth(10):       ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        lens.getOrderbook(orderbook, 10);
        gasAfter = gasleft();
        console.log("getOrderbook(10):            ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        lens.getOrderbook(orderbook, 20);
        gasAfter = gasleft();
        console.log("getOrderbook(20):            ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        orderbook.wouldMatch(Orderbook.Side.Buy, 200 * PRICE_PRECISION);
        gasAfter = gasleft();
        console.log("wouldMatch():                ", gasBefore - gasAfter, "gas");

        // ============ ADMIN FUNCTIONS ============
        _printSection("ADMIN FUNCTIONS");

        gasBefore = gasleft();
        orderbook.setFees(-50, 300);
        gasAfter = gasleft();
        console.log("setFees():                   ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        vault.setTokenAllowlistEnabled(true);
        gasAfter = gasleft();
        console.log("setTokenAllowlistEnabled():  ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        vault.allowToken(address(baseToken));
        gasAfter = gasleft();
        console.log("allowToken():                ", gasBefore - gasAfter, "gas");

        // Disable allowlist for cleanup
        vault.setTokenAllowlistEnabled(false);

        // ============ DIRECT USER CALLS (no router) ============
        _printHeader("DIRECT USER CALLS (no router)");

        _printSection("DIRECT VAULT DEPOSIT");

        // Approve vault directly (not router)
        baseToken.approve(address(vault), type(uint256).max);
        quoteToken.approve(address(vault), type(uint256).max);

        gasBefore = gasleft();
        vault.deposit(address(baseToken), 100000e18);
        gasAfter = gasleft();
        console.log("Direct deposit (base):       ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        vault.deposit(address(quoteToken), 500000e18);
        gasAfter = gasleft();
        console.log("Direct deposit (quote):      ", gasBefore - gasAfter, "gas");

        _printSection("DIRECT CREATE ORDER");

        gasBefore = gasleft();
        uint256 directOrder1 =
            orderbook.createOrder(Orderbook.Side.Sell, 500 * PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);
        gasAfter = gasleft();
        console.log("Direct create (new lvl):     ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        uint256 directOrder2 =
            orderbook.createOrder(Orderbook.Side.Sell, 500 * PRICE_PRECISION, 50e18, Orderbook.OrderType.GTC);
        gasAfter = gasleft();
        console.log("Direct create (same lvl):    ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        uint256 directOrder3 =
            orderbook.createOrder(Orderbook.Side.Sell, 501 * PRICE_PRECISION, 75e18, Orderbook.OrderType.GTC);
        gasAfter = gasleft();
        console.log("Direct create (2nd lvl):     ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        orderbook.createOrder(Orderbook.Side.Buy, 490 * PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);
        gasAfter = gasleft();
        console.log("Direct buy order:            ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        orderbook.createOrder(Orderbook.Side.Sell, 502 * PRICE_PRECISION, 50e18, Orderbook.OrderType.PostOnly);
        gasAfter = gasleft();
        console.log("Direct PostOnly:             ", gasBefore - gasAfter, "gas");

        _printSection("DIRECT BATCH CREATE");

        Orderbook.OrderParams[] memory directBatchParams = new Orderbook.OrderParams[](5);
        for (uint256 i = 0; i < 5; i++) {
            directBatchParams[i] = Orderbook.OrderParams({
                side: Orderbook.Side.Sell, price: (600 + i) * PRICE_PRECISION, amount: 10e18
            });
        }

        gasBefore = gasleft();
        orderbook.createOrderBatch(directBatchParams);
        gasAfter = gasleft();
        console.log("Direct batch (5 orders):     ", gasBefore - gasAfter, "gas");
        console.log("  Per order average:         ", (gasBefore - gasAfter) / 5, "gas");

        _printSection("DIRECT EDIT ORDER");

        gasBefore = gasleft();
        orderbook.editOrder(directOrder1, 499 * PRICE_PRECISION, 0);
        gasAfter = gasleft();
        console.log("Direct edit price:           ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        orderbook.editOrder(directOrder2, 0, 75e18);
        gasAfter = gasleft();
        console.log("Direct edit amount:          ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        orderbook.editOrder(directOrder3, 498 * PRICE_PRECISION, 50e18);
        gasAfter = gasleft();
        console.log("Direct edit price+amount:    ", gasBefore - gasAfter, "gas");

        Orderbook.EditParams[] memory directEditParams = new Orderbook.EditParams[](3);
        directEditParams[0] =
            Orderbook.EditParams({orderId: directOrder1, newPrice: 497 * PRICE_PRECISION, newAmount: 0});
        directEditParams[1] =
            Orderbook.EditParams({orderId: directOrder2, newPrice: 496 * PRICE_PRECISION, newAmount: 0});
        directEditParams[2] =
            Orderbook.EditParams({orderId: directOrder3, newPrice: 495 * PRICE_PRECISION, newAmount: 0});

        gasBefore = gasleft();
        orderbook.editOrderBatch(directEditParams);
        gasAfter = gasleft();
        console.log("Direct edit batch (3):       ", gasBefore - gasAfter, "gas");
        console.log("  Per order average:         ", (gasBefore - gasAfter) / 3, "gas");

        _printSection("DIRECT CANCEL ORDER");

        gasBefore = gasleft();
        orderbook.cancelOrder(directOrder1);
        gasAfter = gasleft();
        console.log("Direct cancel single:        ", gasBefore - gasAfter, "gas");

        uint256[] memory directCancelIds = new uint256[](2);
        directCancelIds[0] = directOrder2;
        directCancelIds[1] = directOrder3;

        gasBefore = gasleft();
        orderbook.cancelOrderBatch(directCancelIds);
        gasAfter = gasleft();
        console.log("Direct cancel batch (2):     ", gasBefore - gasAfter, "gas");

        // Create fresh orders for cancel batch benchmark
        uint256 dcb1 = orderbook.createOrder(Orderbook.Side.Sell, 700 * PRICE_PRECISION, 50e18, Orderbook.OrderType.GTC);
        uint256 dcb2 = orderbook.createOrder(Orderbook.Side.Sell, 701 * PRICE_PRECISION, 50e18, Orderbook.OrderType.GTC);
        uint256 dcb3 = orderbook.createOrder(Orderbook.Side.Sell, 702 * PRICE_PRECISION, 50e18, Orderbook.OrderType.GTC);
        uint256 dcb4 = orderbook.createOrder(Orderbook.Side.Sell, 703 * PRICE_PRECISION, 50e18, Orderbook.OrderType.GTC);
        uint256[] memory directBatch4 = new uint256[](4);
        directBatch4[0] = dcb1;
        directBatch4[1] = dcb2;
        directBatch4[2] = dcb3;
        directBatch4[3] = dcb4;

        gasBefore = gasleft();
        orderbook.cancelOrderBatch(directBatch4);
        gasAfter = gasleft();
        console.log("Direct cancel batch (4):     ", gasBefore - gasAfter, "gas");

        _printSection("DIRECT TRADE (IOC)");

        // Maker creates sell orders for taker to match against
        orderbook.createOrder(Orderbook.Side.Sell, 505 * PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);
        orderbook.createOrder(Orderbook.Side.Sell, 506 * PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);

        vm.stopBroadcast();
        vm.startPrank(taker);

        gasBefore = gasleft();
        orderbook.createOrder(Orderbook.Side.Buy, 510 * PRICE_PRECISION, 50e18, Orderbook.OrderType.IOC);
        gasAfter = gasleft();
        console.log("Direct IOC (partial fill):   ", gasBefore - gasAfter, "gas");

        gasBefore = gasleft();
        orderbook.createOrder(Orderbook.Side.Buy, 510 * PRICE_PRECISION, 50e18, Orderbook.OrderType.FOK);
        gasAfter = gasleft();
        console.log("Direct FOK (full fill):      ", gasBefore - gasAfter, "gas");

        vm.stopPrank();
        vm.startBroadcast();

        _printHeader("BENCHMARK COMPLETE");

        vm.stopBroadcast();
    }

    function _printHeader(string memory title) internal pure {
        console.log("");
        console.log("============================================================");
        console.log(title);
        console.log("============================================================");
        console.log("");
    }

    function _printSection(string memory title) internal pure {
        console.log("");
        console.log("---", title, "---");
    }
}
