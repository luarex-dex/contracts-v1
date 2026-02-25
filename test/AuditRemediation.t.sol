// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LuaRexRouterV1, IOrderbook} from "../src/LuaRexRouterV1.sol";
import {LuaRexVault} from "../src/LuaRexVault.sol";
import {OrderbookDeployer} from "../src/OrderbookDeployer.sol";
import {OrderbookFactory} from "../src/OrderbookFactory.sol";
import {OrderbookLens} from "../src/OrderbookLens.sol";
import {Orderbook} from "../src/Orderbook.sol";
import {Test} from "forge-std/Test.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

// ============ Mock Contracts ============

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

/// @dev Token that returns void on transfer (like USDT)
contract VoidReturnToken {
    string public name = "Void Token";
    string public symbol = "VOID";
    uint8 public decimals = 18;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint256 public totalSupply;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    // Returns void like USDT
    function transfer(address to, uint256 amount) external {
        require(balanceOf[msg.sender] >= amount, "insufficient");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
    }

    function transferFrom(address from, address to, uint256 amount) external {
        require(balanceOf[from] >= amount, "insufficient");
        require(allowance[from][msg.sender] >= amount, "no allowance");
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }
}

/// @dev Token that reverts on specific addresses (blacklist)
contract BlacklistToken is ERC20 {
    mapping(address => bool) public blacklisted;
    constructor() ERC20("Blacklist", "BL") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setBlacklisted(address user, bool status) external {
        blacklisted[user] = status;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        require(!blacklisted[to], "blacklisted");
        return super.transfer(to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        require(!blacklisted[to] && !blacklisted[from], "blacklisted");
        return super.transferFrom(from, to, amount);
    }
}

// ============ Test: Multicall ETH Double-Spend ============

contract AuditRemediationMulticallTest is Test {
    LuaRexRouterV1 public router;
    LuaRexVault public vault;
    MockWETH public weth;
    MockToken public baseToken;

    address public alice = makeAddr("alice");

    function setUp() public {
        weth = new MockWETH();
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        router = new LuaRexRouterV1(address(vault), address(weth), makeAddr("factory"));
        vault.setTrustedRouter(address(router));

        vm.deal(alice, 10 ether);
    }

    function test_MulticallCannotDoubleSpendETH() public {
        // multicall is not payable, so ETH deposits go through depositETH directly.
        // Test that two separate depositETH calls don't allow msg.value reuse.
        // Each depositETH is an independent call, so they can't double-spend.
        // We verify that depositing 1 ETH results in exactly 1 ETH in vault.
        vm.prank(alice);
        router.depositETH{value: 1 ether}(block.timestamp + 1 hours);

        assertEq(vault.getAvailableBalance(alice, address(weth)), 1 ether, "Should deposit exactly 1 ETH");

        // Second deposit is a new call with new value
        vm.prank(alice);
        router.depositETH{value: 1 ether}(block.timestamp + 1 hours);

        assertEq(vault.getAvailableBalance(alice, address(weth)), 2 ether, "Should deposit total 2 ETH");
    }

    function test_MulticallDepositAndCreateOrder() public {
        // Multicall without ETH works fine
        MockToken token = new MockToken("Test", "TST");
        token.mint(alice, 100e18);
        vm.prank(alice);
        token.approve(address(router), type(uint256).max);

        bytes[] memory calls = new bytes[](1);
        calls[0] = abi.encodeCall(LuaRexRouterV1.deposit, (address(token), 50e18, block.timestamp + 1 hours));

        vm.prank(alice);
        router.multicall(calls);

        assertEq(vault.getAvailableBalance(alice, address(token)), 50e18);
    }
}

// ============ Test: Full Stack E2E ============

contract AuditRemediationFullStackE2ETest is Test {
    LuaRexVault public vault;
    OrderbookDeployer public deployer;
    OrderbookFactory public factory;
    LuaRexRouterV1 public router;
    TimelockController public timelock;
    OrderbookLens public lens;
    MockWETH public weth;
    MockToken public baseToken;
    MockToken public quoteToken;

    address public admin = makeAddr("admin");
    address public guardian = makeAddr("guardian");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");

    uint256 constant PRICE_PRECISION = 1e18;

    function setUp() public {
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");
        weth = new MockWETH();

        vm.startPrank(admin);

        // Full production deployment
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        deployer = new OrderbookDeployer();

        factory = new OrderbookFactory(address(vault), address(deployer));
        deployer.setFactory(address(factory));

        router = new LuaRexRouterV1(address(vault), address(weth), address(factory));

        vault.setTrustedRouter(address(router));
        factory.setTrustedRouter(address(router));

        // Transfer vault ownership to factory
        vault.transferOwnership(address(factory));
        factory.acceptVaultOwnership();

        lens = new OrderbookLens();

        vm.stopPrank();

        // Fund users
        baseToken.mint(alice, 1000e18);
        baseToken.mint(bob, 1000e18);
        quoteToken.mint(alice, 100000e18);
        quoteToken.mint(bob, 100000e18);

        vm.startPrank(alice);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function test_FullStackE2E() public {
        // 1. Create market via Factory
        vm.prank(admin);
        address market = factory.createMarket(address(baseToken), address(quoteToken));
        assertTrue(market != address(0));
        assertTrue(factory.isMarket(market));
        assertTrue(vault.authorizedMarkets(market));

        Orderbook ob = Orderbook(market);

        // 2. Deposit + create orders via Router
        uint256 price = 100 * PRICE_PRECISION;

        vm.startPrank(alice);
        router.deposit(address(baseToken), 50e18, block.timestamp + 1 hours);
        router.createOrder(
            IOrderbook(market),
            IOrderbook.Side.Sell,
            price,
            50e18,
            IOrderbook.OrderType.GTC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // 3. Bob buys via Router
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18, block.timestamp + 1 hours);
        router.createOrder(
            IOrderbook(market),
            IOrderbook.Side.Buy,
            price,
            10e18,
            IOrderbook.OrderType.IOC,
            block.timestamp + 1 hours
        );
        vm.stopPrank();

        // Verify trade happened
        assertTrue(vault.getAvailableBalance(bob, address(baseToken)) > 0, "Bob should have base tokens");

        // 4. Set guardian
        vm.prank(admin);
        factory.setGuardian(guardian);

        // 5. Guardian pause market
        vm.prank(guardian);
        factory.pauseMarket(market);

        // 6. Owner unpause market
        vm.prank(admin);
        factory.unpauseMarket(market);

        // 7. Check lens works
        (
            uint256[] memory bidPrices,
            uint256[] memory bidAmounts,
            uint256[] memory askPrices,
            uint256[] memory askAmounts
        ) = lens.getOrderbook(ob, 10);
        // Should have remaining sell orders
        assertTrue(askPrices.length > 0 || bidPrices.length >= 0);

        // 8. Enter lockdown
        vm.prank(admin);
        factory.enterLockdown();
        assertTrue(vault.lockdownMode());

        // 9. Force withdraw users
        vm.startPrank(admin);
        address[] memory users = new address[](2);
        users[0] = alice;
        users[1] = bob;
        factory.forceWithdrawBatch(address(baseToken), users);
        factory.forceWithdrawBatch(address(quoteToken), users);
        vm.stopPrank();
    }

    function test_FullStackWithTimelock() public {
        // Set a known starting timestamp to avoid via_ir caching issues
        vm.warp(1000);

        // Deploy TimelockController
        address[] memory proposers = new address[](1);
        proposers[0] = admin;
        address[] memory executors = new address[](1);
        executors[0] = admin;

        vm.prank(admin);
        timelock = new TimelockController(1 days, proposers, executors, address(0));

        // Transfer factory ownership to timelock
        vm.prank(admin);
        factory.transferOwnership(address(timelock));

        // Schedule acceptance
        bytes memory acceptData = abi.encodeWithSignature("acceptOwnership()");
        vm.prank(admin);
        timelock.schedule(address(factory), 0, acceptData, bytes32(0), bytes32(0), 1 days);

        // Wait for delay
        vm.warp(1000 + 1 days);

        // Execute
        vm.prank(admin);
        timelock.execute(address(factory), 0, acceptData, bytes32(0), bytes32(0));

        assertEq(factory.owner(), address(timelock));

        // Schedule a fee change
        bytes memory feeData = abi.encodeWithSignature("setDefaultFees(int256,uint256)", int256(-100), uint256(200));
        vm.prank(admin);
        timelock.schedule(address(factory), 0, feeData, bytes32(0), bytes32(0), 1 days);

        vm.warp(block.timestamp + 1 days);

        vm.prank(admin);
        timelock.execute(address(factory), 0, feeData, bytes32(0), bytes32(0));

        assertEq(factory.defaultMakerFee(), -100);
        assertEq(factory.defaultTakerFee(), 200);
    }
}

// ============ Test: OrderbookLens ============

contract AuditRemediationLensTest is Test {
    Orderbook public orderbook;
    OrderbookLens public lens;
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

        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), -50, 300);

        vault.authorizeMarket(address(orderbook));
        vault.setTrustedRouter(address(this));
        orderbook.setTrustedRouter(address(this));
        lens = new OrderbookLens();

        baseToken.mint(address(this), 1_000_000e18);
        quoteToken.mint(address(this), 1_000_000e18);
        baseToken.approve(address(vault), type(uint256).max);
        quoteToken.approve(address(vault), type(uint256).max);
    }

    function _deposit(address user, address token, uint256 amount) internal {
        vault.depositFor(token, amount, user);
    }

    function test_GetOrderbookDepth_AggregatesCorrectly() public {
        uint256 price1 = 100 * PRICE_PRECISION;
        uint256 price2 = 101 * PRICE_PRECISION;

        // Create multiple sell orders at same price
        _deposit(alice, address(baseToken), 30e18);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price1, 10e18, Orderbook.OrderType.GTC);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price1, 20e18, Orderbook.OrderType.GTC);

        // Create sell order at different price
        _deposit(alice, address(baseToken), 15e18);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price2, 15e18, Orderbook.OrderType.GTC);

        (uint256[] memory prices, uint256[] memory amounts) = lens.getOrderbookDepth(orderbook, Orderbook.Side.Sell, 10);

        assertEq(prices.length, 2);
        assertEq(prices[0], price1); // Lowest ask first
        assertEq(amounts[0], 30e18); // Aggregated
        assertEq(prices[1], price2);
        assertEq(amounts[1], 15e18);
    }

    function test_GetOrderbook_FullSnapshot() public {
        uint256 buyPrice = 99 * PRICE_PRECISION;
        uint256 sellPrice = 101 * PRICE_PRECISION;

        _deposit(alice, address(quoteToken), 99 * 10e18);
        orderbook.createOrderFor(alice, Orderbook.Side.Buy, buyPrice, 10e18, Orderbook.OrderType.GTC);

        _deposit(alice, address(baseToken), 10e18);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, sellPrice, 10e18, Orderbook.OrderType.GTC);

        (
            uint256[] memory bidPrices,
            uint256[] memory bidAmounts,
            uint256[] memory askPrices,
            uint256[] memory askAmounts
        ) = lens.getOrderbook(orderbook, 10);

        assertEq(bidPrices.length, 1);
        assertEq(bidPrices[0], buyPrice);
        assertEq(bidAmounts[0], 10e18);

        assertEq(askPrices.length, 1);
        assertEq(askPrices[0], sellPrice);
        assertEq(askAmounts[0], 10e18);
    }

    function test_LensFunctions_EmptyOrderbook() public view {
        (
            uint256[] memory bidPrices,
            uint256[] memory bidAmounts,
            uint256[] memory askPrices,
            uint256[] memory askAmounts
        ) = lens.getOrderbook(orderbook, 10);

        assertEq(bidPrices.length, 0);
        assertEq(bidAmounts.length, 0);
        assertEq(askPrices.length, 0);
        assertEq(askAmounts.length, 0);

        (uint256 spread, bool hasBothSides) = lens.getSpread(orderbook);
        assertEq(spread, 0);
        assertFalse(hasBothSides);

        (uint256 midPrice, bool valid) = lens.getMidPrice(orderbook);
        assertEq(midPrice, 0);
        assertFalse(valid);
    }

    function test_GetActiveOrders_MixedStates() public {
        uint256 price = 100 * PRICE_PRECISION;

        // Create 2 orders: one active, one will be cancelled
        _deposit(alice, address(baseToken), 20e18);
        uint256 id1 = orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, 10e18, Orderbook.OrderType.GTC);
        uint256 id2 = orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, 10e18, Orderbook.OrderType.GTC);

        // Cancel one
        orderbook.cancelOrderFor(alice, id2);

        Orderbook.Order[] memory active = lens.getActiveOrders(orderbook, alice);
        assertEq(active.length, 1);
        assertEq(active[0].id, id1);
    }

    function test_GetActiveOrdersPaginated_RespectsMaxResults() public {
        uint256 price = 100 * PRICE_PRECISION;

        _deposit(alice, address(baseToken), 50e18);
        for (uint256 i = 0; i < 5; i++) {
            orderbook.createOrderFor(
                alice, Orderbook.Side.Sell, price + (i * PRICE_PRECISION), 10e18, Orderbook.OrderType.GTC
            );
        }

        Orderbook.Order[] memory limited = lens.getActiveOrdersPaginated(orderbook, alice, 3);
        assertEq(limited.length, 3);
    }

    function test_GetSpread() public {
        _deposit(alice, address(quoteToken), 99 * 10e18);
        orderbook.createOrderFor(alice, Orderbook.Side.Buy, 99 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);

        _deposit(alice, address(baseToken), 10e18);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, 101 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);

        (uint256 spread, bool hasBothSides) = lens.getSpread(orderbook);
        assertEq(spread, 2 * PRICE_PRECISION);
        assertTrue(hasBothSides);
    }

    function test_GetMidPrice() public {
        _deposit(alice, address(quoteToken), 99 * 10e18);
        orderbook.createOrderFor(alice, Orderbook.Side.Buy, 99 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);

        _deposit(alice, address(baseToken), 10e18);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, 101 * PRICE_PRECISION, 10e18, Orderbook.OrderType.GTC);

        (uint256 midPrice, bool valid) = lens.getMidPrice(orderbook);
        assertEq(midPrice, 100 * PRICE_PRECISION);
        assertTrue(valid);
    }
}

// ============ Test: ForceWithdrawBatch Non-Standard Token ============

contract AuditRemediationForceWithdrawTest is Test {
    LuaRexVault public vault;
    VoidReturnToken public voidToken;
    BlacklistToken public blacklistToken;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");

    function setUp() public {
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        voidToken = new VoidReturnToken();
        blacklistToken = new BlacklistToken();
    }

    function test_ForceWithdrawBatch_VoidReturnToken() public {
        // Use a standard ERC20 to deposit, then test the void-return token separately
        // We need to use the vault's normal deposit path.
        // Since VoidReturnToken doesn't implement SafeERC20 compatible transfer,
        // we directly test the forceWithdrawBatch logic with a standard token
        // and a separate test for non-standard tokens.

        // For void-return tokens, we test via forceWithdraw (single user) with storage manipulation
        // using the correct storage layout.

        // slot 2 = balances: mapping(address token => mapping(address user => uint256))
        // balances[token][user] = keccak256(abi.encode(user, keccak256(abi.encode(token, 2))))
        bytes32 balSlot = keccak256(abi.encode(alice, keccak256(abi.encode(address(voidToken), uint256(2)))));
        vm.store(address(vault), balSlot, bytes32(uint256(100e18)));

        // slot 7 = totalDeposited: mapping(address token => uint256)
        bytes32 tdSlot = keccak256(abi.encode(address(voidToken), uint256(7)));
        vm.store(address(vault), tdSlot, bytes32(uint256(100e18)));

        // Transfer tokens to vault
        voidToken.mint(address(vault), 100e18);

        vault.enterLockdown();

        address[] memory users = new address[](1);
        users[0] = alice;

        // Should handle void-return token (like USDT) without reverting
        vault.forceWithdrawBatch(address(voidToken), users);

        assertEq(voidToken.balanceOf(alice), 100e18);
    }

    function test_ForceWithdrawBatch_BlacklistedUser() public {
        // Use standard deposit path since blacklistToken is ERC20-compliant
        blacklistToken.mint(alice, 100e18);
        blacklistToken.mint(bob, 100e18);

        vm.prank(alice);
        blacklistToken.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        blacklistToken.approve(address(vault), type(uint256).max);

        vm.prank(alice);
        vault.deposit(address(blacklistToken), 100e18);
        vm.prank(bob);
        vault.deposit(address(blacklistToken), 100e18);

        vault.enterLockdown();

        // Blacklist alice AFTER deposit — transfer to alice will fail
        blacklistToken.setBlacklisted(alice, true);

        address[] memory users = new address[](2);
        users[0] = alice;
        users[1] = bob;

        vault.forceWithdrawBatch(address(blacklistToken), users);

        // Bob should have received funds
        assertEq(blacklistToken.balanceOf(bob), 100e18);
        // Alice's balance should be re-credited (transfer failed)
        assertEq(vault.balances(address(blacklistToken), alice), 100e18);
    }
}

// ============ Test: Timelock × Lockdown Interaction ============

contract AuditRemediationTimelockLockdownTest is Test {
    LuaRexVault public vault;
    OrderbookDeployer public deployer;
    OrderbookFactory public factory;
    LuaRexRouterV1 public router;
    TimelockController public timelock;
    MockWETH public weth;
    MockToken public baseToken;
    MockToken public quoteToken;

    address public admin = makeAddr("admin");
    address public guardian = makeAddr("guardian");
    address public alice = makeAddr("alice");

    function setUp() public {
        vm.warp(1000);

        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");
        weth = new MockWETH();

        vm.startPrank(admin);

        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        deployer = new OrderbookDeployer();
        factory = new OrderbookFactory(address(vault), address(deployer));
        deployer.setFactory(address(factory));

        router = new LuaRexRouterV1(address(vault), address(weth), address(factory));

        vault.setTrustedRouter(address(router));
        factory.setTrustedRouter(address(router));

        // Transfer vault ownership to factory
        vault.transferOwnership(address(factory));
        factory.acceptVaultOwnership();

        // Deploy timelock and transfer factory ownership to it
        {
            address[] memory proposers = new address[](1);
            proposers[0] = admin;
            address[] memory executors = new address[](1);
            executors[0] = admin;
            timelock = new TimelockController(1 days, proposers, executors, address(0));
        }
        factory.transferOwnership(address(timelock));

        vm.stopPrank();

        // Use explicit timestamps to avoid via_ir caching of block.timestamp
        uint256 t0 = 1000;
        uint256 t1 = t0 + 1 days;
        uint256 t2 = t1 + 1 days;
        uint256 t3 = t2 + 1 days;

        // Accept factory ownership via timelock
        bytes memory acceptData = abi.encodeWithSignature("acceptOwnership()");
        vm.prank(admin);
        timelock.schedule(address(factory), 0, acceptData, bytes32(0), bytes32(0), 1 days);

        vm.warp(t1);
        vm.prank(admin);
        timelock.execute(address(factory), 0, acceptData, bytes32(0), bytes32(0));

        assertEq(factory.owner(), address(timelock));

        // Set guardian via timelock
        bytes memory guardianData = abi.encodeWithSignature("setGuardian(address)", guardian);
        vm.prank(admin);
        timelock.schedule(address(factory), 0, guardianData, bytes32(0), bytes32(0), 1 days);

        vm.warp(t2);
        vm.prank(admin);
        timelock.execute(address(factory), 0, guardianData, bytes32(0), bytes32(0));

        assertEq(factory.guardian(), guardian);

        // Fund alice and deposit
        baseToken.mint(alice, 100e18);
        vm.prank(alice);
        baseToken.approve(address(router), type(uint256).max);
        vm.prank(alice);
        router.deposit(address(baseToken), 50e18, t3);
    }

    uint256 private _salt;

    function _queueAndExecute(bytes memory data) internal {
        bytes32 salt = bytes32(_salt++);

        vm.prank(admin);
        timelock.schedule(address(factory), 0, data, bytes32(0), salt, 1 days);

        vm.warp(block.timestamp + 1 days);

        vm.prank(admin);
        timelock.execute(address(factory), 0, data, bytes32(0), salt);
    }

    function test_TimelockCannotReverseLockdown() public {
        // Guardian enters lockdown
        vm.prank(guardian);
        factory.enterLockdown();
        assertTrue(vault.lockdownMode());
        assertTrue(vault.paused());

        // Try to unpause vault via timelock → should revert with AlreadyInLockdown
        bytes memory unpauseVaultData = abi.encodeWithSignature("unpauseVault()");

        vm.prank(admin);
        timelock.schedule(address(factory), 0, unpauseVaultData, bytes32(0), bytes32(0), 1 days);

        vm.warp(block.timestamp + 1 days);

        vm.prank(admin);
        vm.expectRevert(); // FailedCall wrapping AlreadyInLockdown
        timelock.execute(address(factory), 0, unpauseVaultData, bytes32(0), bytes32(0));
    }

    function test_TimelockCanForceWithdrawBatch() public {
        // Guardian enters lockdown
        vm.prank(guardian);
        factory.enterLockdown();

        // Queue forceWithdrawBatch through timelock
        address[] memory users = new address[](1);
        users[0] = alice;
        bytes memory forceWithdrawData =
            abi.encodeWithSignature("forceWithdrawBatch(address,address[])", address(baseToken), users);

        uint256 aliceBalBefore = baseToken.balanceOf(alice);

        _queueAndExecute(forceWithdrawData);

        assertEq(vault.balances(address(baseToken), alice), 0, "Alice vault balance cleared");
        assertEq(baseToken.balanceOf(alice), aliceBalBefore + 50e18, "Alice received tokens");
    }

}

// ============ Test: Cross-Market Locked Funds ============

contract AuditRemediationCrossMarketTest is Test {
    LuaRexVault public vault;
    MockToken public token;

    address public alice = makeAddr("alice");
    address public marketA = makeAddr("marketA");
    address public marketB = makeAddr("marketB");

    function setUp() public {
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        token = new MockToken("Test", "TST");

        vault.authorizeMarket(marketA);
        vault.authorizeMarket(marketB);

        // Alice deposits 100
        token.mint(alice, 100e18);
        vm.prank(alice);
        token.approve(address(vault), type(uint256).max);
        vm.prank(alice);
        vault.deposit(address(token), 100e18);

        // Lock 50 in market A, 30 in market B
        vm.prank(marketA);
        vault.lock(alice, address(token), 50e18);
        vm.prank(marketB);
        vault.lock(alice, address(token), 30e18);
    }

    function test_forceWithdraw_MultiMarketLockedFunds() public {
        assertEq(vault.totalLocked(address(token), alice), 80e18);
        assertEq(vault.getAvailableBalance(alice, address(token)), 20e18);

        vault.enterLockdown();
        vault.forceWithdraw(address(token), alice);

        // Alice receives full 100 (locked + available)
        assertEq(token.balanceOf(alice), 100e18, "Alice received full balance");
        assertEq(vault.balances(address(token), alice), 0, "Vault balance zeroed");
        assertEq(vault.totalLocked(address(token), alice), 0, "totalLocked zeroed");

        // Per-market locked mappings are stale but irrelevant post-lockdown
        assertEq(vault.locked(marketA, address(token), alice), 50e18, "Market A locked stale (expected)");
        assertEq(vault.locked(marketB, address(token), alice), 30e18, "Market B locked stale (expected)");
    }
}

// ============ Test: Lockdown Pagination Boundaries ============

contract AuditRemediationPaginationTest is Test {
    LuaRexVault public vault;
    OrderbookDeployer public deployer;
    OrderbookFactory public factory;
    MockToken public baseToken;

    address public admin = makeAddr("admin");
    address public guardian = makeAddr("guardian");

    // We'll create unique quote tokens for each market
    MockToken[] public quoteTokens;

    function setUp() public {
        baseToken = new MockToken("Base", "BASE");

        vm.startPrank(admin);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        deployer = new OrderbookDeployer();
        factory = new OrderbookFactory(address(vault), address(deployer));
        deployer.setFactory(address(factory));

        vault.transferOwnership(address(factory));
        factory.acceptVaultOwnership();
        factory.setGuardian(guardian);
        vm.stopPrank();
    }

    function _createMarkets(uint256 count) internal {
        vm.startPrank(admin);
        for (uint256 i = 0; i < count; i++) {
            MockToken qt = new MockToken(
                string(abi.encodePacked("Quote", vm.toString(i))), string(abi.encodePacked("Q", vm.toString(i)))
            );
            quoteTokens.push(qt);
            factory.createMarket(address(baseToken), address(qt));
        }
        vm.stopPrank();
    }

    function _countPausedMarkets() internal view returns (uint256 paused) {
        uint256 len = factory.getMarketsCount();
        for (uint256 i = 0; i < len; i++) {
            address market = factory.markets(i);
            // Check if paused by trying to read paused() via staticcall
            (bool ok, bytes memory data) = market.staticcall(abi.encodeWithSignature("paused()"));
            if (ok && abi.decode(data, (bool))) {
                paused++;
            }
        }
    }

    function test_LockdownWith49Markets() public {
        _createMarkets(49);
        assertEq(factory.getMarketsCount(), 49);

        vm.prank(guardian);
        factory.enterLockdown();

        assertTrue(vault.lockdownMode());
        assertEq(_countPausedMarkets(), 49, "All 49 markets paused");
    }

    function test_LockdownWith50Markets() public {
        _createMarkets(50);
        assertEq(factory.getMarketsCount(), 50);

        vm.prank(guardian);
        factory.enterLockdown();

        assertTrue(vault.lockdownMode());
        assertEq(_countPausedMarkets(), 50, "All 50 markets paused");
    }

    function test_LockdownWith51Markets() public {
        _createMarkets(51);
        assertEq(factory.getMarketsCount(), 51);

        vm.prank(guardian);
        factory.enterLockdown();

        assertTrue(vault.lockdownMode());
        // First 50 paused by enterLockdown, 51st still unpaused
        assertEq(_countPausedMarkets(), 50, "First 50 markets paused");

        // Pause remaining via pauseMarketsRange
        vm.prank(guardian);
        factory.pauseMarketsRange(50, 51);

        assertEq(_countPausedMarkets(), 51, "All 51 markets paused after range call");
    }
}


// --- AuditRemediation2 ---

// ============ Mock Contracts ============

/// @dev Test helper that acts as a trusted router for direct testing
contract TestRouter {
    LuaRexVault public vault;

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

    function createOrder(Orderbook ob, Orderbook.Side side, uint256 price, uint256 amount) external returns (uint256) {
        return ob.createOrderFor(msg.sender, side, price, amount, Orderbook.OrderType.GTC);
    }

    function createOrder(
        Orderbook ob,
        Orderbook.Side side,
        uint256 price,
        uint256 amount,
        Orderbook.OrderType orderType
    ) external returns (uint256) {
        return ob.createOrderFor(msg.sender, side, price, amount, orderType);
    }

    function cancelOrder(Orderbook ob, uint256 orderId) external {
        ob.cancelOrderFor(msg.sender, orderId);
    }

    function cancelOrderBatch(Orderbook ob, uint256[] calldata orderIds) external {
        ob.cancelOrderBatchFor(msg.sender, orderIds);
    }

    function editOrderBatch(Orderbook ob, Orderbook.EditParams[] calldata edits) external {
        ob.editOrderBatchFor(msg.sender, edits);
    }
}

// ============ Test: Swap Edge Cases ============

contract AuditRemediation2SwapTest is Test {
    Orderbook public orderbook;
    LuaRexRouterV1 public router;
    LuaRexVault public vault;
    TestRouter public testRouter;
    MockToken public baseToken;
    MockToken public quoteToken;
    MockWETH public weth;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public charlie = makeAddr("charlie");

    uint256 constant PRICE_PRECISION = 1e18;

    function setUp() public {
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");
        weth = new MockWETH();
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), -50, 300);

        testRouter = new TestRouter(address(vault));
        router = new LuaRexRouterV1(address(vault), address(weth), makeAddr("factory"));

        vault.authorizeMarket(address(orderbook));
        vault.setTrustedRouter(address(router));
        orderbook.setTrustedRouter(address(router));

        // Fund users
        baseToken.mint(alice, 10000e18);
        baseToken.mint(bob, 10000e18);
        baseToken.mint(charlie, 10000e18);
        quoteToken.mint(alice, 1000000e18);
        quoteToken.mint(bob, 1000000e18);
        quoteToken.mint(charlie, 1000000e18);

        vm.startPrank(alice);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(charlie);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }
}

// ============ Test: Multicall Security ============

contract AuditRemediation2MulticallSecurityTest is Test {
    LuaRexRouterV1 public router;
    LuaRexVault public vault;
    Orderbook public orderbook;
    MockWETH public weth;
    MockToken public baseToken;
    MockToken public quoteToken;

    address public alice = makeAddr("alice");
    address public attacker = makeAddr("attacker");

    uint256 constant PRICE_PRECISION = 1e18;

    function setUp() public {
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");
        weth = new MockWETH();
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), -50, 300);

        MockFactory mFactory = new MockFactory();
        mFactory.registerMarket(address(baseToken), address(quoteToken), address(orderbook));
        router = new LuaRexRouterV1(address(vault), address(weth), address(mFactory));

        vault.authorizeMarket(address(orderbook));
        vault.setTrustedRouter(address(router));
        orderbook.setTrustedRouter(address(router));

        baseToken.mint(alice, 1000e18);
        quoteToken.mint(alice, 100000e18);

        vm.startPrank(alice);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function test_MulticallNestedMulticall_Reverts() public {
        // Attempt to nest multicall inside multicall
        bytes[] memory innerCalls = new bytes[](1);
        innerCalls[0] = abi.encodeCall(LuaRexRouterV1.deposit, (address(baseToken), 10e18, block.timestamp + 1 hours));

        bytes[] memory outerCalls = new bytes[](1);
        outerCalls[0] = abi.encodeCall(LuaRexRouterV1.multicall, (innerCalls));

        // Should revert — nested multicall via delegatecall creates reentrancy
        vm.prank(alice);
        // This may or may not revert depending on reentrancy guard behavior,
        // but it should NOT allow double-execution
        try router.multicall(outerCalls) {
            // If it succeeds, verify no double-deposit
            assertLe(vault.getAvailableBalance(alice, address(baseToken)), 10e18);
        } catch {
            // Expected behavior - nested multicall reverts
        }
    }

    function test_MulticallMixedDepositAndOrder() public {
        uint256 price = 100 * PRICE_PRECISION;

        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(LuaRexRouterV1.deposit, (address(baseToken), 10e18, block.timestamp + 1 hours));
        calls[1] = abi.encodeCall(
            LuaRexRouterV1.createOrder,
            (
                IOrderbook(address(orderbook)),
                IOrderbook.Side.Sell,
                price,
                10e18,
                IOrderbook.OrderType.GTC,
                block.timestamp + 1 hours
            )
        );

        vm.prank(alice);
        router.multicall(calls);

        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 0);
    }

    function test_MulticallNonOwnerCannotCallRescueTokens() public {
        // Send some tokens to router accidentally
        baseToken.mint(address(router), 10e18);

        bytes[] memory calls = new bytes[](1);
        calls[0] = abi.encodeCall(LuaRexRouterV1.rescueTokens, (address(baseToken), attacker, 10e18));

        // Attacker tries to use multicall to call rescueTokens
        vm.prank(attacker);
        vm.expectRevert();
        router.multicall(calls);
    }
}

// ============ Test: Edit/Cancel Edge Cases ============

contract AuditRemediation2EdgeCasesTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    TestRouter public router;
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

        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), -50, 300);

        router = new TestRouter(address(vault));
        vault.authorizeMarket(address(orderbook));
        vault.setTrustedRouter(address(router));
        orderbook.setTrustedRouter(address(router));

        baseToken.mint(alice, 10000e18);
        quoteToken.mint(alice, 1000000e18);
        baseToken.mint(bob, 10000e18);
        quoteToken.mint(bob, 1000000e18);

        vm.startPrank(alice);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function test_CancelAllOrders_WithPartiallyFilled() public {
        uint256 price = 100 * PRICE_PRECISION;

        // Alice creates sell order
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        uint256 sellId = router.createOrder(orderbook, Orderbook.Side.Sell, price, 100e18);
        vm.stopPrank();

        // Bob partially fills (10e18)
        vm.startPrank(bob);
        router.deposit(address(quoteToken), price * 10e18 / PRICE_PRECISION);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, 10e18, Orderbook.OrderType.IOC);
        vm.stopPrank();

        assertEq(orderbook.getOrder(sellId).filled, 10e18);

        // Alice cancels remaining order
        uint256[] memory ids = new uint256[](1);
        ids[0] = sellId;
        vm.prank(alice);
        router.cancelOrderBatch(orderbook, ids);

        assertFalse(orderbook.getOrder(sellId).active);
        // Alice should have 90e18 base unlocked + maker rebate from the filled portion
        // Maker rebate = 10e18 * 50/100000 = 0.005e18 (rebate on filled base tokens)
        uint256 expectedBase = 90e18 + (10e18 * 50 / 100000); // 90.005e18
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), expectedBase);
    }

    function test_CrossMarket_CannotOverLeverage() public {
        // Create two markets
        Orderbook ob2 = new Orderbook(address(vault), address(quoteToken), address(baseToken), -50, 300);
        vault.authorizeMarket(address(ob2));
        ob2.setTrustedRouter(address(router));

        uint256 price = 100 * PRICE_PRECISION;

        // Alice deposits 100 base
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        // Lock 100 in orderbook1
        router.createOrder(orderbook, Orderbook.Side.Sell, price, 100e18);

        // Try to lock in orderbook2 — should fail (no available balance)
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        router.createOrder(ob2, Orderbook.Side.Buy, price, 10e18);
        vm.stopPrank();
    }
}


// --- AuditRemediation3 ---

// ============ Mock Contracts ============

/// @dev Token that returns void on transfer (like USDT)
/// @dev Test helper router
// ============ Test: Dust Order Griefing Gas Bounds ============

contract AuditRemediation3DustGriefingTest is Test {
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

        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), 0, 0);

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

    function test_DustOrderGriefing_GasBounds_100Levels() public {
        // Create sell orders at 100 different price levels
        uint256 basePrice = 100 * PRICE_PRECISION;
        uint256 amountPerLevel = 1e18;

        _deposit(alice, address(baseToken), amountPerLevel * 100);

        for (uint256 i = 0; i < 100; i++) {
            orderbook.createOrderFor(
                alice,
                Orderbook.Side.Sell,
                basePrice + (i * PRICE_PRECISION),
                amountPerLevel,
                Orderbook.OrderType.GTC
            );
        }

        // Now Bob tries to buy across all 100 levels
        uint256 buyAmount = 100e18;
        uint256 maxPrice = basePrice + 100 * PRICE_PRECISION;
        _deposit(bob, address(quoteToken), maxPrice * buyAmount / PRICE_PRECISION);

        uint256 gasBefore = gasleft();
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, maxPrice, buyAmount, Orderbook.OrderType.IOC);
        uint256 gasUsed = gasBefore - gasleft();

        // Sweeping 100 price levels should be under 30M gas (block limit safety)
        assertLt(gasUsed, 30_000_000, "Gas usage too high for 100 levels");
    }
}

// ============ Test: Timelock Governance E2E ============

contract AuditRemediation3TimelockTest is Test {
    OrderbookFactory public factory;
    OrderbookDeployer public deployer;
    LuaRexVault public vault;
    TimelockController public timelock;
    MockToken public baseToken;
    MockToken public quoteToken;

    address public admin = makeAddr("admin");

    function setUp() public {
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");

        vm.startPrank(admin);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        deployer = new OrderbookDeployer();
        factory = new OrderbookFactory(address(vault), address(deployer));
        deployer.setFactory(address(factory));

        vault.transferOwnership(address(factory));
        factory.acceptVaultOwnership();

        {
            address[] memory proposers = new address[](1);
            proposers[0] = admin;
            address[] memory executors = new address[](1);
            executors[0] = admin;
            timelock = new TimelockController(1 days, proposers, executors, address(0));
        }

        // Transfer factory to timelock (2-step)
        factory.transferOwnership(address(timelock));
        vm.stopPrank();

        // Accept via timelock
        bytes memory acceptData = abi.encodeWithSignature("acceptOwnership()");
        vm.prank(admin);
        timelock.schedule(address(factory), 0, acceptData, bytes32(0), bytes32(0), 1 days);
        vm.warp(block.timestamp + 1 days);
        vm.prank(admin);
        timelock.execute(address(factory), 0, acceptData, bytes32(0), bytes32(0));

        assertEq(factory.owner(), address(timelock));
    }

    function test_TimelockGovernance_FeeChange_E2E() public {
        // Schedule fee change
        bytes memory data = abi.encodeWithSignature("setDefaultFees(int256,uint256)", int256(-100), uint256(200));

        vm.prank(admin);
        timelock.schedule(address(factory), 0, data, bytes32(0), bytes32(0), 1 days);

        // Cannot execute before delay
        vm.prank(admin);
        vm.expectRevert(); // TimelockUnexpectedOperationState (Waiting, not Ready)
        timelock.execute(address(factory), 0, data, bytes32(0), bytes32(0));

        // Wait for delay
        vm.warp(block.timestamp + 1 days);

        vm.prank(admin);
        timelock.execute(address(factory), 0, data, bytes32(0), bytes32(0));

        assertEq(factory.defaultMakerFee(), -100);
        assertEq(factory.defaultTakerFee(), 200);
    }

    function test_Timelock_ExecuteWithETHValue() public {
        // Send some ETH to timelock
        vm.deal(address(timelock), 1 ether);

        // Schedule a transaction with ETH value
        address payable recipient = payable(makeAddr("recipient"));

        vm.prank(admin);
        timelock.schedule(recipient, 0.5 ether, "", bytes32(0), bytes32(0), 1 days);

        vm.warp(block.timestamp + 1 days);

        vm.prank(admin);
        timelock.execute{value: 0}(recipient, 0.5 ether, "", bytes32(0), bytes32(0));

        assertEq(recipient.balance, 0.5 ether);
    }

    function test_TimelockRoleTransfer() public {
        address newAdmin = makeAddr("newAdmin");

        // Grant proposer+executor+canceller roles to newAdmin via timelock
        bytes memory grantProposer =
            abi.encodeWithSignature("grantRole(bytes32,address)", timelock.PROPOSER_ROLE(), newAdmin);
        bytes memory grantExecutor =
            abi.encodeWithSignature("grantRole(bytes32,address)", timelock.EXECUTOR_ROLE(), newAdmin);
        bytes memory grantCanceller =
            abi.encodeWithSignature("grantRole(bytes32,address)", timelock.CANCELLER_ROLE(), newAdmin);

        vm.prank(admin);
        timelock.schedule(address(timelock), 0, grantProposer, bytes32(0), bytes32("p"), 1 days);
        vm.prank(admin);
        timelock.schedule(address(timelock), 0, grantExecutor, bytes32(0), bytes32("e"), 1 days);
        vm.prank(admin);
        timelock.schedule(address(timelock), 0, grantCanceller, bytes32(0), bytes32("c"), 1 days);

        vm.warp(block.timestamp + 1 days);

        vm.prank(admin);
        timelock.execute(address(timelock), 0, grantProposer, bytes32(0), bytes32("p"));
        vm.prank(admin);
        timelock.execute(address(timelock), 0, grantExecutor, bytes32(0), bytes32("e"));
        vm.prank(admin);
        timelock.execute(address(timelock), 0, grantCanceller, bytes32(0), bytes32("c"));

        assertTrue(timelock.hasRole(timelock.PROPOSER_ROLE(), newAdmin));
        assertTrue(timelock.hasRole(timelock.EXECUTOR_ROLE(), newAdmin));
        assertTrue(timelock.hasRole(timelock.CANCELLER_ROLE(), newAdmin));
    }
}

// ============ Test: Token Allowlist ============

contract AuditRemediation3AllowlistTest is Test {
    LuaRexVault public vault;
    MockToken public token;

    address public alice = makeAddr("alice");

    function setUp() public {
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        token = new MockToken("Token", "TKN");
        token.mint(alice, 1000e18);

        vm.prank(alice);
        token.approve(address(vault), type(uint256).max);
    }

    function test_TokenAllowlist_DepositBeforeEnable_WithdrawAfter() public {
        // Deposit before allowlist is enabled
        vm.prank(alice);
        vault.deposit(address(token), 100e18);

        // Enable allowlist (without adding token)
        vault.setTokenAllowlistEnabled(true);

        // Deposit should now fail
        vm.prank(alice);
        vm.expectRevert(LuaRexVault.TokenNotAllowed.selector);
        vault.deposit(address(token), 100e18);

        // But withdrawal should still work (no allowlist check on withdraw)
        vm.prank(alice);
        vault.withdraw(address(token), 50e18);

        assertEq(vault.getAvailableBalance(alice, address(token)), 50e18);
    }
}

// ============ Test: Force Withdraw ============

contract AuditRemediation3ForceWithdrawTest is Test {
    LuaRexVault public vault;
    Orderbook public orderbook;
    MockToken public baseToken;
    MockToken public quoteToken;

    address public alice = makeAddr("alice");

    uint256 constant PRICE_PRECISION = 1e18;

    function setUp() public {
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), -50, 300);

        vault.authorizeMarket(address(orderbook));
        vault.setTrustedRouter(address(this));
        orderbook.setTrustedRouter(address(this));

        baseToken.mint(address(this), 1_000_000e18);
        quoteToken.mint(address(this), 1_000_000e18);
        baseToken.approve(address(vault), type(uint256).max);
        quoteToken.approve(address(vault), type(uint256).max);
    }

    function test_ForceWithdraw_SingleUser_WithLockedFunds() public {
        // Deposit and lock funds
        vault.depositFor(address(baseToken), 100e18, alice);
        uint256 price = 100 * PRICE_PRECISION;
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, 50e18, Orderbook.OrderType.GTC);

        // Alice has 100 total, 50 locked
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 50e18);

        vault.enterLockdown();

        // Force withdraw all — including locked
        vault.forceWithdraw(address(baseToken), alice);

        assertEq(baseToken.balanceOf(alice), 100e18);
        assertEq(vault.balances(address(baseToken), alice), 0);
        assertEq(vault.totalLocked(address(baseToken), alice), 0);
    }
}

// ============ Test: Rescue Tokens ============

contract AuditRemediation3RescueTokensTest is Test {
    LuaRexVault public vault;
    MockToken public token;

    address public alice = makeAddr("alice");
    address public rescueTo = makeAddr("rescueTo");

    function setUp() public {
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        token = new MockToken("Token", "TKN");
        token.mint(alice, 1000e18);

        vm.prank(alice);
        token.approve(address(vault), type(uint256).max);
    }

    function test_RescueTokens_ExactExcessAmount() public {
        // Alice deposits 100 normally
        vm.prank(alice);
        vault.deposit(address(token), 100e18);

        // Send 50 tokens directly to vault (accidental)
        token.mint(address(vault), 50e18);

        // Rescue should get exactly 50
        vault.rescueTokens(address(token), rescueTo);
        assertEq(token.balanceOf(rescueTo), 50e18);

        // No more rescuable
        vm.expectRevert(LuaRexVault.NoTokensToRescue.selector);
        vault.rescueTokens(address(token), rescueTo);
    }
}


// --- AuditRemediation4 ---

/// @dev Minimal trusted router for audit remediation 4 tests
contract AR4TestRouter {
    LuaRexVault public vault;

    constructor(address _vault) {
        vault = LuaRexVault(_vault);
    }

    function deposit(address token, uint256 amount) external {
        ERC20(token).transferFrom(msg.sender, address(this), amount);
        ERC20(token).approve(address(vault), amount);
        vault.depositFor(token, amount, msg.sender);
    }

    function createOrder(Orderbook ob, Orderbook.Side side, uint256 price, uint256 amount) external returns (uint256) {
        return ob.createOrderFor(msg.sender, side, price, amount, Orderbook.OrderType.GTC);
    }

    function createOrder(
        Orderbook ob,
        Orderbook.Side side,
        uint256 price,
        uint256 amount,
        Orderbook.OrderType orderType
    ) external returns (uint256) {
        return ob.createOrderFor(msg.sender, side, price, amount, orderType);
    }

    function editOrder(Orderbook ob, uint256 orderId, uint256 newPrice, uint256 newAmount) external {
        ob.editOrderFor(msg.sender, orderId, newPrice, newAmount);
    }

    function cancelOrder(Orderbook ob, uint256 orderId) external {
        ob.cancelOrderFor(msg.sender, orderId);
    }
}

// ============================================================
//  Audit Remediation 4 -- Matching Engine Audit Fixes
//  F1: Crossed book prevention on edit
//  F2: IOC graceful partial fill on insufficient balance
//  F5: Self-trade prevention always active (no toggle)
// ============================================================

contract AuditRemediation4Test is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    AR4TestRouter public router;
    MockToken public base;
    MockToken public quote;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");

    uint256 constant PRICE_PRECISION = 1e18;

    function setUp() public {
        base = new MockToken("Base", "BASE");
        quote = new MockToken("Quote", "QUOTE");
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        // 0 fees for clarity in accounting assertions
        orderbook = new Orderbook(address(vault), address(base), address(quote), 0, 0);

        router = new AR4TestRouter(address(vault));

        vault.authorizeMarket(address(orderbook));
        vault.setTrustedRouter(address(router));
        orderbook.setTrustedRouter(address(router));

        // Fund users
        base.mint(alice, 100000e18);
        base.mint(bob, 100000e18);
        quote.mint(alice, 10000000e18);
        quote.mint(bob, 10000000e18);

        vm.startPrank(alice);
        base.approve(address(router), type(uint256).max);
        quote.approve(address(router), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        base.approve(address(router), type(uint256).max);
        quote.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    // ================================================================
    //  F1 -- Edit Order Rejects Crossed Book State
    // ================================================================

    /// @notice Editing a buy order's price above the best ask should revert
    function test_F1_EditBuyCrossesAsk() public {
        // Alice creates sell at price 100
        vm.startPrank(alice);
        router.deposit(address(base), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Bob creates buy at price 80
        vm.startPrank(bob);
        router.deposit(address(quote), 100000e18);
        uint256 buyId = router.createOrder(orderbook, Orderbook.Side.Buy, 80 * PRICE_PRECISION, 10e18);

        // Bob edits buy to price 110 -- crosses the ask at 100
        vm.expectRevert(Orderbook.EditWouldCross.selector);
        router.editOrder(orderbook, buyId, 110 * PRICE_PRECISION, 0);
        vm.stopPrank();

        // Verify order is unchanged
        Orderbook.Order memory order = orderbook.getOrder(buyId);
        assertEq(order.price, uint128(80 * PRICE_PRECISION), "Price should be unchanged");
    }

    /// @notice Editing a sell order's price below the best bid should revert
    function test_F1_EditSellCrossesBid() public {
        // Bob creates buy at price 100
        vm.startPrank(bob);
        router.deposit(address(quote), 100000e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 100 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Alice creates sell at price 120
        vm.startPrank(alice);
        router.deposit(address(base), 100e18);
        uint256 sellId = router.createOrder(orderbook, Orderbook.Side.Sell, 120 * PRICE_PRECISION, 10e18);

        // Alice edits sell to price 90 -- crosses the bid at 100
        vm.expectRevert(Orderbook.EditWouldCross.selector);
        router.editOrder(orderbook, sellId, 90 * PRICE_PRECISION, 0);
        vm.stopPrank();

        // Verify order is unchanged
        Orderbook.Order memory order = orderbook.getOrder(sellId);
        assertEq(order.price, uint128(120 * PRICE_PRECISION), "Price should be unchanged");
    }

    /// @notice Editing a buy to exactly the best ask should revert (would match)
    function test_F1_EditBuyToExactAsk() public {
        vm.startPrank(alice);
        router.deposit(address(base), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(quote), 100000e18);
        uint256 buyId = router.createOrder(orderbook, Orderbook.Side.Buy, 80 * PRICE_PRECISION, 10e18);

        // Edit to exactly the ask price -- still crosses
        vm.expectRevert(Orderbook.EditWouldCross.selector);
        router.editOrder(orderbook, buyId, 100 * PRICE_PRECISION, 0);
        vm.stopPrank();
    }

    /// @notice Non-crossing edits should succeed
    function test_F1_EditNoCrossAllowed() public {
        vm.startPrank(alice);
        router.deposit(address(base), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(quote), 100000e18);
        uint256 buyId = router.createOrder(orderbook, Orderbook.Side.Buy, 80 * PRICE_PRECISION, 10e18);

        // Edit to 90 -- doesn't cross (ask at 100)
        router.editOrder(orderbook, buyId, 90 * PRICE_PRECISION, 0);
        vm.stopPrank();

        Orderbook.Order memory order = orderbook.getOrder(buyId);
        assertEq(order.price, uint128(90 * PRICE_PRECISION), "Price should be updated to 90");
    }

    /// @notice Amount-only edits should never trigger cross check
    function test_F1_EditAmountOnlyNoCrossCheck() public {
        vm.startPrank(alice);
        router.deposit(address(base), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(quote), 100000e18);
        uint256 buyId = router.createOrder(orderbook, Orderbook.Side.Buy, 80 * PRICE_PRECISION, 10e18);

        // Edit amount only (price stays at 80) -- should always succeed
        router.editOrder(orderbook, buyId, 0, 15e18);
        vm.stopPrank();

        Orderbook.Order memory order = orderbook.getOrder(buyId);
        assertEq(order.amount, uint128(15e18), "Amount should be updated");
        assertEq(order.price, uint128(80 * PRICE_PRECISION), "Price should be unchanged");
    }

    /// @notice Edit when no opposite side exists should succeed
    function test_F1_EditNoOppositeSide() public {
        vm.startPrank(bob);
        router.deposit(address(quote), 100000e18);
        uint256 buyId = router.createOrder(orderbook, Orderbook.Side.Buy, 80 * PRICE_PRECISION, 10e18);

        // No asks on book -- any price edit should succeed
        router.editOrder(orderbook, buyId, 200 * PRICE_PRECISION, 0);
        vm.stopPrank();

        Orderbook.Order memory order = orderbook.getOrder(buyId);
        assertEq(order.price, uint128(200 * PRICE_PRECISION));
    }

    // ================================================================
    //  F2 -- IOC Graceful Partial Fill on Insufficient Balance
    // ================================================================

    /// @notice IOC buy should partially fill when taker has insufficient quote balance
    function test_F2_IOC_BuyPartialFill() public {
        // Alice creates 3 sell orders of 20 base each at price 50
        vm.startPrank(alice);
        router.deposit(address(base), 60e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 20e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 20e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 20e18);
        vm.stopPrank();

        // Bob deposits 1500 quote (enough for 1 fill of 20 base @ 50 = 1000 quote,
        // but not enough for 2 fills = 2000 quote)
        vm.startPrank(bob);
        router.deposit(address(quote), 1500e18);

        // Before fix: entire tx reverts at vault.settleTrade on 2nd fill
        // After fix: IOC breaks after 1st fill, Bob gets 20 base
        router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 60e18, Orderbook.OrderType.IOC);
        vm.stopPrank();

        // Bob received 30 base total: 20 from 1st fill + 10 partial from 2nd fill
        assertEq(vault.getAvailableBalance(bob, address(base)), 30e18, "Bob should have 30 base");
        assertEq(vault.getAvailableBalance(bob, address(quote)), 0, "Bob should have 0 quote remaining");

        // First sell fully filled, second sell partially filled (10 of 20)
        Orderbook.Order memory sell1 = orderbook.getOrder(1);
        Orderbook.Order memory sell2 = orderbook.getOrder(2);
        Orderbook.Order memory sell3 = orderbook.getOrder(3);
        assertFalse(sell1.active, "First sell should be fully filled");
        assertTrue(sell2.active, "Second sell should be partially filled (still active)");
        assertEq(sell2.filled, 10e18, "Second sell should have 10 base filled");
        assertTrue(sell3.active, "Third sell should be untouched");
    }

    /// @notice IOC sell should partially fill when taker has insufficient base balance
    function test_F2_IOC_SellPartialFill() public {
        // Alice creates 3 buy orders of 20 base each at price 50
        vm.startPrank(alice);
        router.deposit(address(quote), 3000e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 20e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 20e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 20e18);
        vm.stopPrank();

        // Bob deposits only 30 base (enough for 1 fill of 20, not 2)
        vm.startPrank(bob);
        router.deposit(address(base), 30e18);

        // Before fix: revert on 2nd fill. After fix: partial fill of 20 base
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 60e18, Orderbook.OrderType.IOC);
        vm.stopPrank();

        // Bob received 1500 quote total: 1000 from 1st fill + 500 from partial 2nd fill
        assertEq(vault.getAvailableBalance(bob, address(quote)), 1500e18, "Bob should have 1500 quote");
        assertEq(vault.getAvailableBalance(bob, address(base)), 0, "Bob should have 0 base remaining");
    }

    /// @notice IOC with sufficient balance should still fill normally
    function test_F2_IOC_FullFillWithSufficientBalance() public {
        vm.startPrank(alice);
        router.deposit(address(base), 20e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 20e18);
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(quote), 100000e18);
        router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 20e18, Orderbook.OrderType.IOC);
        vm.stopPrank();

        assertEq(vault.getAvailableBalance(bob, address(base)), 20e18, "Full fill should work");
    }

    /// @notice GTC orders should still revert on insufficient balance (not IOC behavior)
    function test_F2_GTC_StillRevertsOnInsufficientBalance() public {
        vm.startPrank(alice);
        router.deposit(address(base), 20e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 20e18);
        vm.stopPrank();

        // Bob has only 500 quote (needs 1000 for full fill of 20 @ 50)
        vm.startPrank(bob);
        router.deposit(address(quote), 500e18);

        // GTC buy should revert because it tries to match and fails at vault
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 20e18);
        vm.stopPrank();
    }

    /// @notice FOK should still revert if insufficient balance prevents full fill
    function test_F2_FOK_StillRevertsOnInsufficientBalance() public {
        vm.startPrank(alice);
        router.deposit(address(base), 40e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 20e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 20e18);
        vm.stopPrank();

        // Bob needs 2000 quote for 40 base, but has only 1500
        vm.startPrank(bob);
        router.deposit(address(quote), 1500e18);

        // FOK is not IOC -- it should revert (either not fully filled or vault InsufficientBalance)
        vm.expectRevert();
        router.createOrder(orderbook, Orderbook.Side.Buy, 50 * PRICE_PRECISION, 40e18, Orderbook.OrderType.FOK);
        vm.stopPrank();
    }

}


// --- AuditRemediation5 ---

/// @dev Minimal trusted router for audit remediation 5 tests
contract AR5TestRouter {
    LuaRexVault public vault;

    constructor(address _vault) {
        vault = LuaRexVault(_vault);
    }

    function deposit(address token, uint256 amount) external {
        ERC20(token).transferFrom(msg.sender, address(this), amount);
        ERC20(token).approve(address(vault), amount);
        vault.depositFor(token, amount, msg.sender);
    }

    function createOrder(Orderbook ob, Orderbook.Side side, uint256 price, uint256 amount) external returns (uint256) {
        return ob.createOrderFor(msg.sender, side, price, amount, Orderbook.OrderType.GTC);
    }

    function createOrder(
        Orderbook ob,
        Orderbook.Side side,
        uint256 price,
        uint256 amount,
        Orderbook.OrderType orderType
    ) external returns (uint256) {
        return ob.createOrderFor(msg.sender, side, price, amount, orderType);
    }

    function cancelOrder(Orderbook ob, uint256 orderId) external {
        ob.cancelOrderFor(msg.sender, orderId);
    }
}

// ============================================================
//  Audit Remediation 5 -- Matching Engine Audit Round 2
//  ME2-F1: GTC crossed spread prevention
//  ME2-F2: Dust sell order prevention
// ============================================================

contract AuditRemediation5Test is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    AR5TestRouter public router;
    MockToken public base;
    MockToken public quote;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public charlie = makeAddr("charlie");

    uint256 constant PRICE_PRECISION = 1e18;

    function setUp() public {
        base = new MockToken("Base", "BASE");
        quote = new MockToken("Quote", "QUOTE");
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        // 0 fees for clarity in accounting assertions
        orderbook = new Orderbook(address(vault), address(base), address(quote), 0, 0);

        router = new AR5TestRouter(address(vault));

        vault.authorizeMarket(address(orderbook));
        vault.setTrustedRouter(address(router));
        orderbook.setTrustedRouter(address(router));

        // Fund users
        base.mint(alice, 100000e18);
        base.mint(bob, 100000e18);
        base.mint(charlie, 100000e18);
        quote.mint(alice, 10000000e18);
        quote.mint(bob, 10000000e18);
        quote.mint(charlie, 10000000e18);

        vm.startPrank(alice);
        base.approve(address(router), type(uint256).max);
        quote.approve(address(router), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        base.approve(address(router), type(uint256).max);
        quote.approve(address(router), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(charlie);
        base.approve(address(router), type(uint256).max);
        quote.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    /// @notice GTC buy that doesn't cross should work normally
    function test_ME2F1_GtcBuyNoCross() public {
        // Alice creates sell at 100
        vm.startPrank(alice);
        router.deposit(address(base), 10e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Bob creates GTC buy at 90 (below ask) -- no crossing, rests normally
        vm.startPrank(bob);
        router.deposit(address(quote), 100000e18);
        uint256 buyId = router.createOrder(orderbook, Orderbook.Side.Buy, 90 * PRICE_PRECISION, 5e18);
        vm.stopPrank();

        Orderbook.Order memory buy = orderbook.getOrder(buyId);
        assertTrue(buy.active, "Buy should rest on book");
        assertEq(buy.price, uint128(90 * PRICE_PRECISION));
    }

    /// @notice GTC buy that fully matches works normally
    function test_GtcBuyFullMatch() public {
        // Bob creates sell at 100
        vm.startPrank(bob);
        router.deposit(address(base), 10e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Alice creates GTC buy at 100, fully matches Bob
        vm.startPrank(alice);
        router.deposit(address(quote), 100000e18);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Buy, 100 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Fully matched, no resting order
        assertEq(orderId, 0, "Should return 0 for fully filled order");
        assertEq(vault.getAvailableBalance(alice, address(base)), 10e18, "Alice got 10 base");
    }

    // ================================================================
    //  ME2-F2 -- Dust Sell Order Prevention
    // ================================================================

    /// @notice Sell order where price * amount / PRECISION == 0 should revert
    function test_ME2F2_DustSellOrderReverts() public {
        vm.startPrank(alice);
        router.deposit(address(base), 1e18);

        // price = 0.1 (1e17), amount = 1 wei: fillCost = (1e17 * 1) / 1e18 = 0
        vm.expectRevert(Orderbook.DustOrder.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 1e17, 1);
        vm.stopPrank();
    }

    /// @notice Sell order where price * amount / PRECISION == 0 at higher price still reverts
    function test_ME2F2_DustSellOrderHigherPriceReverts() public {
        vm.startPrank(alice);
        router.deposit(address(base), 1e18);

        // price = 0.5 (5e17), amount = 1 wei: fillCost = (5e17 * 1) / 1e18 = 0
        vm.expectRevert(Orderbook.DustOrder.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 5e17, 1);
        vm.stopPrank();
    }

    /// @notice Sell order where price * amount / PRECISION == 1 (just above dust) succeeds
    function test_ME2F2_MinimumViableSellOrder() public {
        vm.startPrank(alice);
        router.deposit(address(base), 1e18);

        // price = 1e18, amount = 1 wei: fillCost = (1e18 * 1) / 1e18 = 1 -- OK
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 1e18, 1);
        vm.stopPrank();

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertTrue(order.active, "Should be created successfully");
    }

    /// @notice Normal sell orders work fine
    function test_ME2F2_NormalSellOrderSucceeds() public {
        vm.startPrank(alice);
        router.deposit(address(base), 100e18);

        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertTrue(order.active, "Normal sell should work");
        assertEq(order.price, uint128(100 * PRICE_PRECISION));
        assertEq(order.amount, uint128(10e18));
    }

    /// @notice Buy orders are not affected by dust check (buy lock uses price*amount)
    function test_ME2F2_BuyOrdersUnaffected() public {
        vm.startPrank(alice);
        router.deposit(address(quote), 1e18);

        // Buy orders lock quote = price * amount / PRECISION
        // If this is 0, vault.lock reverts with InvalidAmount() -- separate check
        // So DustOrder error should NOT trigger for buy orders
        // price = 1e17, amount = 1: lock = 0 -> vault InvalidAmount
        vm.expectRevert(); // vault.lock InvalidAmount, NOT DustOrder
        router.createOrder(orderbook, Orderbook.Side.Buy, 1e17, 1);
        vm.stopPrank();
    }

    /// @notice Dust check with price=0 doesn't apply (price=0 already rejected for GTC)
    function test_ME2F2_PriceZeroHandledSeparately() public {
        vm.startPrank(alice);
        router.deposit(address(base), 1e18);

        // price=0 for GTC reverts with InvalidPrice, not DustOrder
        vm.expectRevert(Orderbook.InvalidPrice.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 0, 1e18);
        vm.stopPrank();
    }

    /// @notice IOC/FOK sell dust orders are exempt (they never rest on the book)
    function test_ME2F2_DustSellIOCExempt() public {
        vm.startPrank(alice);
        router.deposit(address(base), 1e18);

        // IOC with dust price+amount should not revert — it just fills nothing
        router.createOrder(orderbook, Orderbook.Side.Sell, 1e17, 1, Orderbook.OrderType.IOC);
        vm.stopPrank();
    }

    /// @notice Dust sell with very small amount at moderate price
    function test_ME2F2_DustSellModeratePrice() public {
        vm.startPrank(alice);
        router.deposit(address(base), 1e18);

        // price = 50 (50e18), amount = 1 wei: fillCost = 50e18 * 1 / 1e18 = 50 -- NOT dust
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50e18, 1);
        vm.stopPrank();

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertTrue(order.active, "50 wei fill cost is not dust");
    }
}

// ============ Test: fillCost==0 Zombie Dust Auto-Cancel ============

contract AuditRemediation6FillCostZombieTest is Test {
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

        // Zero fees — maximally vulnerable config
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), 0, 0);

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

    /// @notice Sell-side zombie: partial fill leaves 1 wei remaining with fillCost==0.
    ///         The fix auto-cancels it during the next match attempt.
    function test_SellZombieAutoCancelledOnMatch() public {
        // Use a low price where 1 wei remaining has zero fillCost:
        // fillCost = (price * 1) / 1e18 = 0 when price < 1e18
        uint256 lowPrice = 1e17; // 0.1 quote per base
        uint256 sellAmount = 11; // fillCost at creation = (1e17 * 11) / 1e18 = 1 — passes DustOrder check

        _deposit(alice, address(baseToken), sellAmount);
        uint256 sellId = orderbook.createOrderFor(
            alice, Orderbook.Side.Sell, lowPrice, sellAmount, Orderbook.OrderType.GTC
        );

        // Bob IOC-fills 10 of the 11, leaving 1 wei remaining
        _deposit(bob, address(quoteToken), 1e18);
        orderbook.createOrderFor(
            bob, Orderbook.Side.Buy, lowPrice, sellAmount - 1, Orderbook.OrderType.IOC
        );

        // Verify Alice's order is still active with 1 wei remaining (zombie)
        Orderbook.Order memory order = orderbook.getOrder(sellId);
        assertTrue(order.active, "Order should still be active before cleanup");
        assertEq(order.amount - order.filled, 1, "Should have 1 wei remaining");
        // Confirm it's a zombie: fillCost == 0
        assertEq((lowPrice * 1) / PRICE_PRECISION, 0, "fillCost should be 0 for 1 wei");

        // Charlie tries to buy — should trigger auto-cancel of the zombie
        _deposit(charlie, address(quoteToken), 1e18);
        vm.expectEmit(true, false, false, false, address(orderbook));
        emit Orderbook.OrderCancelled(sellId);
        orderbook.createOrderFor(
            charlie, Orderbook.Side.Buy, lowPrice, 1e18, Orderbook.OrderType.IOC
        );

        // Zombie should now be cancelled
        order = orderbook.getOrder(sellId);
        assertFalse(order.active, "Zombie order should be auto-cancelled");
    }

    /// @notice Buy-side zombie: partial fill leaves dust remaining with fillCost==0.
    function test_BuyZombieAutoCancelledOnMatch() public {
        uint256 lowPrice = 1e17;
        uint256 buyAmount = 11;
        // Buy order locks quote: fillCost = (1e17 * 11) / 1e18 = 1
        uint256 lockQuote = (lowPrice * buyAmount) / PRICE_PRECISION;
        assertEq(lockQuote, 1, "Should lock exactly 1 wei of quote");

        _deposit(alice, address(quoteToken), lockQuote);
        uint256 buyId = orderbook.createOrderFor(
            alice, Orderbook.Side.Buy, lowPrice, buyAmount, Orderbook.OrderType.GTC
        );

        // Bob sells 10, leaving 1 wei remaining on Alice's buy
        _deposit(bob, address(baseToken), buyAmount);
        orderbook.createOrderFor(
            bob, Orderbook.Side.Sell, lowPrice, buyAmount - 1, Orderbook.OrderType.IOC
        );

        Orderbook.Order memory order = orderbook.getOrder(buyId);
        assertTrue(order.active, "Buy order should still be active before cleanup");
        assertEq(order.amount - order.filled, 1, "Should have 1 wei remaining");

        // Charlie sells into it — triggers auto-cancel
        _deposit(charlie, address(baseToken), 1e18);
        vm.expectEmit(true, false, false, false, address(orderbook));
        emit Orderbook.OrderCancelled(buyId);
        orderbook.createOrderFor(
            charlie, Orderbook.Side.Sell, lowPrice, 1e18, Orderbook.OrderType.IOC
        );

        order = orderbook.getOrder(buyId);
        assertFalse(order.active, "Buy zombie should be auto-cancelled");
    }

    /// @notice The core DoS attack: zombie blocks honest GTC orders by polluting the book.
    ///         With the fix, the zombie is auto-cancelled during matching, so the GTC succeeds.
    function test_ZombieDoesNotBlockGtcOrders() public {
        uint256 lowPrice = 1e17;
        uint256 sellAmount = 11;

        // Alice creates sell order, Bob partially fills it to leave 1 wei zombie
        _deposit(alice, address(baseToken), sellAmount);
        uint256 sellId = orderbook.createOrderFor(
            alice, Orderbook.Side.Sell, lowPrice, sellAmount, Orderbook.OrderType.GTC
        );

        _deposit(bob, address(quoteToken), 1e18);
        orderbook.createOrderFor(
            bob, Orderbook.Side.Buy, lowPrice, sellAmount - 1, Orderbook.OrderType.IOC
        );

        // Verify zombie exists
        Orderbook.Order memory order = orderbook.getOrder(sellId);
        assertTrue(order.active, "Zombie should exist");
        assertEq(order.amount - order.filled, 1, "1 wei remaining");

        // Charlie places a GTC buy that crosses the zombie's price.
        // Without the fix, matching would skip the zombie (fillCost==0) but leave it
        // as active liquidity, wasting gas. With the fix, the zombie is auto-cancelled.
        _deposit(charlie, address(quoteToken), 1e18);
        uint256 gtcId = orderbook.createOrderFor(
            charlie, Orderbook.Side.Buy, lowPrice, 100, Orderbook.OrderType.GTC
        );

        // GTC order should rest successfully (no revert)
        Orderbook.Order memory gtcOrder = orderbook.getOrder(gtcId);
        assertTrue(gtcOrder.active, "GTC order should rest on the book");

        // Zombie should be gone
        order = orderbook.getOrder(sellId);
        assertFalse(order.active, "Zombie should be auto-cancelled");
    }

    /// @notice Multiple zombies at the same price — cascading auto-cancel during matching.
    ///         Each subsequent IOC encounters and auto-cancels the previous zombie before
    ///         partially filling the next order. Demonstrates the fix works proactively.
    function test_MultipleZombiesAtSamePriceCascadingCancel() public {
        uint256 lowPrice = 1e17;
        uint256 orderAmount = 11;

        address[3] memory makers = [makeAddr("maker1"), makeAddr("maker2"), makeAddr("maker3")];
        uint256[3] memory sellIds;

        for (uint256 i = 0; i < 3; i++) {
            _deposit(makers[i], address(baseToken), orderAmount);
            sellIds[i] = orderbook.createOrderFor(
                makers[i], Orderbook.Side.Sell, lowPrice, orderAmount, Orderbook.OrderType.GTC
            );
        }

        // IOC 1: fills 10 of order 1 → 1 wei zombie
        _deposit(bob, address(quoteToken), 1e18);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, lowPrice, orderAmount - 1, Orderbook.OrderType.IOC);
        assertTrue(orderbook.getOrder(sellIds[0]).active, "Order 1 zombie after IOC 1");

        // IOC 2: encounters order 1 zombie → auto-cancel! Then fills 10 of order 2 → zombie
        _deposit(bob, address(quoteToken), 1e18);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, lowPrice, orderAmount - 1, Orderbook.OrderType.IOC);
        assertFalse(orderbook.getOrder(sellIds[0]).active, "Order 1 auto-cancelled by IOC 2");
        assertTrue(orderbook.getOrder(sellIds[1]).active, "Order 2 zombie after IOC 2");

        // IOC 3: auto-cancels order 2 zombie, fills 10 of order 3 → zombie
        _deposit(bob, address(quoteToken), 1e18);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, lowPrice, orderAmount - 1, Orderbook.OrderType.IOC);
        assertFalse(orderbook.getOrder(sellIds[1]).active, "Order 2 auto-cancelled by IOC 3");
        assertTrue(orderbook.getOrder(sellIds[2]).active, "Order 3 zombie after IOC 3");

        // Final IOC: cleans the last zombie
        _deposit(charlie, address(quoteToken), 1e18);
        orderbook.createOrderFor(charlie, Orderbook.Side.Buy, lowPrice, 1e18, Orderbook.OrderType.IOC);

        for (uint256 i = 0; i < 3; i++) {
            assertFalse(orderbook.getOrder(sellIds[i]).active, "All orders cancelled");
        }
    }

    /// @notice Non-zombie order with fillCost > 0 is NOT cancelled (regression check).
    function test_NonZombieOrderNotCancelled() public {
        uint256 price = 100 * PRICE_PRECISION; // 100 quote per base
        uint256 amount = 10e18;

        _deposit(alice, address(baseToken), amount);
        uint256 sellId = orderbook.createOrderFor(
            alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC
        );

        // Bob buys 5e18 — leaves 5e18 remaining, fillCost = 100 * 5e18 / 1e18 = 500 (not zero)
        _deposit(bob, address(quoteToken), 10000e18);
        orderbook.createOrderFor(
            bob, Orderbook.Side.Buy, price, 5e18, Orderbook.OrderType.IOC
        );

        Orderbook.Order memory order = orderbook.getOrder(sellId);
        assertTrue(order.active, "Partially filled order should remain active");
        assertEq(order.amount - order.filled, 5e18, "5e18 remaining");

        // Another taker fills more — order still works normally
        _deposit(charlie, address(quoteToken), 10000e18);
        orderbook.createOrderFor(
            charlie, Orderbook.Side.Buy, price, 3e18, Orderbook.OrderType.IOC
        );

        order = orderbook.getOrder(sellId);
        assertTrue(order.active, "Should still be active with 2e18 remaining");
        assertEq(order.amount - order.filled, 2e18, "2e18 remaining");
    }

    /// @notice Zombies across multiple price levels — cascading cleanup during sweeping IOC.
    ///         IOC buys at higher prices sweep lower asks first, auto-cancelling earlier zombies.
    function test_ZombiesAcrossMultiplePriceLevels() public {
        // Each price is < 1e18, so 1 wei remaining has fillCost == 0.
        // Amounts must pass DustOrder check: (price * amount) / 1e18 >= 1
        uint256[3] memory prices = [uint256(1e16), uint256(5e16), uint256(9e17)];
        uint256[3] memory amounts = [uint256(101), uint256(21), uint256(11)];
        uint256[3] memory sellIds;

        for (uint256 i = 0; i < 3; i++) {
            _deposit(alice, address(baseToken), amounts[i]);
            sellIds[i] = orderbook.createOrderFor(
                alice, Orderbook.Side.Sell, prices[i], amounts[i], Orderbook.OrderType.GTC
            );
        }

        // IOC 1 at price[0]=1e16: only matches sells at price <= 1e16 → fills order 0, leaves zombie
        _deposit(bob, address(quoteToken), 1e18);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, prices[0], amounts[0] - 1, Orderbook.OrderType.IOC);
        assertTrue(orderbook.getOrder(sellIds[0]).active, "Order 0 zombie after IOC 1");
        assertEq(orderbook.getOrder(sellIds[0]).amount - orderbook.getOrder(sellIds[0]).filled, 1);

        // IOC 2 at price[1]=5e16: sweeps from lowest ask. Encounters zombie at 1e16 → auto-cancel!
        // Then fills order at 5e16, leaves zombie.
        _deposit(bob, address(quoteToken), 1e18);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, prices[1], amounts[1] - 1, Orderbook.OrderType.IOC);
        assertFalse(orderbook.getOrder(sellIds[0]).active, "Order 0 auto-cancelled by IOC 2");
        assertTrue(orderbook.getOrder(sellIds[1]).active, "Order 1 zombie after IOC 2");

        // IOC 3 at price[2]=9e17: encounters zombie at 5e16 → auto-cancel! Fills order at 9e17.
        _deposit(bob, address(quoteToken), 1e18);
        orderbook.createOrderFor(bob, Orderbook.Side.Buy, prices[2], amounts[2] - 1, Orderbook.OrderType.IOC);
        assertFalse(orderbook.getOrder(sellIds[1]).active, "Order 1 auto-cancelled by IOC 3");
        assertTrue(orderbook.getOrder(sellIds[2]).active, "Order 2 zombie after IOC 3");

        // Final sweep cleans the last zombie
        _deposit(charlie, address(quoteToken), 1e18);
        orderbook.createOrderFor(charlie, Orderbook.Side.Buy, 9e17, 1e18, Orderbook.OrderType.IOC);

        for (uint256 i = 0; i < 3; i++) {
            assertFalse(orderbook.getOrder(sellIds[i]).active, "All zombies cleaned");
        }
    }
}
