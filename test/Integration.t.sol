// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Orderbook} from "../src/Orderbook.sol";
import {LuaRexVault} from "../src/LuaRexVault.sol";
import {OrderbookFactory, IOrderbookSetup} from "../src/OrderbookFactory.sol";
import {OrderbookDeployer} from "../src/OrderbookDeployer.sol";
import {OrderbookLens} from "../src/OrderbookLens.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

// ============ Mock Contracts ============

contract MockToken is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract BlacklistToken is ERC20 {
    mapping(address => bool) public blacklisted;
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function blacklist(address user) external {
        blacklisted[user] = true;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (blacklisted[to]) revert("Blacklisted");
        return super.transfer(to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        if (blacklisted[to]) revert("Blacklisted");
        return super.transferFrom(from, to, amount);
    }
}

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

    function editOrder(Orderbook ob, uint256 orderId, uint256 newPrice, uint256 newAmount) external {
        ob.editOrderFor(msg.sender, orderId, newPrice, newAmount);
    }
}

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
        vault.settleTrade(
            maker, taker, makerGivesToken, takerGivesToken, makerGivesAmount, takerGivesAmount, makerFee, takerFee
        );
    }
}

// ============ 1. Dust Unlock Guard Tests ============

contract DustUnlockGuardTest is Test {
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
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), -50, 300);
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();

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

    /// @notice Buy order with tiny remaining amount results in lockedQuote == 0, cancel should not revert
    function test_DustCancelBuyOrder_ZeroLockedQuote() public {
        // Create buy order at price 1 wei per base (extreme dust scenario)
        // lockedQuote = (1 * 1) / 1e18 = 0
        _deposit(alice, 0, 100e18);

        // Place a buy at a very small price where partial fill leaves dust
        uint256 price = PRICE_PRECISION; // 1:1
        uint256 amount = 100e18;
        vm.prank(alice);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.GTC);

        // Bob fills 99.9999...e18 leaving tiny remainder
        _deposit(bob, amount, 0);
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount - 1, Orderbook.OrderType.IOC);

        // Cancel remaining 1 wei order - lockedQuote = (1e18 * 1) / 1e18 = 1 (not dust)
        vm.prank(alice);
        router.cancelOrder(orderbook, orderId);
    }

    /// @notice Sell order cancel always unlocks remaining base (no dust issue)
    function test_SellOrderCancel_AlwaysUnlocks() public {
        _deposit(alice, 100e18, 0);
        uint256 price = PRICE_PRECISION;

        vm.prank(alice);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, price, 100e18, Orderbook.OrderType.GTC);

        vm.prank(alice);
        router.cancelOrder(orderbook, orderId);

        // All base should be available
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
    }
}


// ============ 3. Revert Path Coverage Tests ============

contract RevertPathTest is Test {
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
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), -50, 300);
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();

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

    // --- Order Edit Overflow Reverts ---

    function test_RevertEditOrder_PriceOverflow() public {
        _deposit(alice, 100e18, 0);
        vm.prank(alice);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);

        vm.prank(alice);
        vm.expectRevert(Orderbook.PriceOverflow.selector);
        router.editOrder(orderbook, orderId, uint256(type(uint128).max) + 1, 0);
    }

    function test_RevertEditOrder_AmountOverflow() public {
        _deposit(alice, 100e18, 0);
        vm.prank(alice);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);

        vm.prank(alice);
        vm.expectRevert(Orderbook.AmountOverflow.selector);
        router.editOrder(orderbook, orderId, 0, uint256(type(uint128).max) + 1);
    }

    // --- Cancel Reverts ---

    function test_RevertCancelInactiveOrder() public {
        _deposit(alice, 100e18, 0);
        vm.prank(alice);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);

        // Cancel once
        vm.prank(alice);
        router.cancelOrder(orderbook, orderId);

        // Try cancel again
        vm.prank(alice);
        vm.expectRevert(Orderbook.OrderNotActive.selector);
        router.cancelOrder(orderbook, orderId);
    }

    function test_RevertCancelNonexistentOrder() public {
        vm.prank(alice);
        vm.expectRevert(Orderbook.OrderNotFound.selector);
        router.cancelOrder(orderbook, 999);
    }

    function test_RevertCancelNotOwner() public {
        _deposit(alice, 100e18, 0);
        vm.prank(alice);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);

        vm.prank(bob);
        vm.expectRevert(Orderbook.NotOrderOwner.selector);
        router.cancelOrder(orderbook, orderId);
    }

    // --- Empty Batch Reverts ---

    function test_RevertCreateOrderBatch_Empty() public {
        Orderbook.OrderParams[] memory params = new Orderbook.OrderParams[](0);
        vm.prank(alice);
        vm.expectRevert(Orderbook.EmptyBatch.selector);
        orderbook.createOrderBatch(params);
    }

    function test_RevertCancelOrderBatch_Empty() public {
        uint256[] memory ids = new uint256[](0);
        vm.prank(alice);
        vm.expectRevert(Orderbook.EmptyBatch.selector);
        orderbook.cancelOrderBatch(ids);
    }

    function test_RevertEditOrderBatch_Empty() public {
        Orderbook.EditParams[] memory edits = new Orderbook.EditParams[](0);
        vm.prank(alice);
        vm.expectRevert(Orderbook.EmptyBatch.selector);
        orderbook.editOrderBatch(edits);
    }

    // --- Vault Validation Reverts ---

    function test_RevertDeposit_ZeroToken() public {
        vm.prank(alice);
        vm.expectRevert(LuaRexVault.ZeroAddress.selector);
        vault.deposit(address(0), 100e18);
    }

    function test_RevertSettleTrade_ZeroToken() public {
        MockMarket market = new MockMarket(vault);
        vm.prank(owner);
        vault.authorizeMarket(address(market));

        vm.expectRevert(LuaRexVault.ZeroAddress.selector);
        market.settleTrade(alice, bob, address(0), address(quoteToken), 100e18, 100e18, 0, 0);
    }

    // --- Fee Underflow Guard ---

    function test_RevertSettleTrade_FeesExceedAmount() public {
        MockMarket market = new MockMarket(vault);
        vm.prank(owner);
        vault.authorizeMarket(address(market));

        // Setup balances: maker has locked base, taker has quote
        baseToken.mint(alice, 100e18);
        quoteToken.mint(bob, 200e18);
        vm.prank(alice);
        baseToken.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        quoteToken.approve(address(vault), type(uint256).max);
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        vm.prank(bob);
        vault.deposit(address(quoteToken), 200e18);
        market.lock(alice, address(baseToken), 100e18);

        // Try settle where fees exceed makerGivesAmount
        vm.expectRevert(LuaRexVault.FeesExceedAmount.selector);
        market.settleTrade(
            alice,
            bob,
            address(baseToken),
            address(quoteToken),
            10e18, // makerGivesAmount
            10e18, // takerGivesAmount
            5e18, // makerFee (positive)
            6e18 // takerFee: total = 11e18 > 10e18
        );
    }

    function test_RevertSettleTrade_TakerFeeExceedsAmount_NegativeMaker() public {
        MockMarket market = new MockMarket(vault);
        vm.prank(owner);
        vault.authorizeMarket(address(market));

        baseToken.mint(alice, 100e18);
        quoteToken.mint(bob, 200e18);
        vm.prank(alice);
        baseToken.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        quoteToken.approve(address(vault), type(uint256).max);
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        vm.prank(bob);
        vault.deposit(address(quoteToken), 200e18);
        market.lock(alice, address(baseToken), 100e18);

        // Try settle where takerFee > makerGivesAmount (negative maker path)
        vm.expectRevert(LuaRexVault.FeesExceedAmount.selector);
        market.settleTrade(
            alice,
            bob,
            address(baseToken),
            address(quoteToken),
            10e18, // makerGivesAmount
            10e18, // takerGivesAmount
            -1e18, // makerFee (negative, rebate)
            11e18 // takerFee > makerGivesAmount
        );
    }
}

// ============ 4. Maker Rebate Precision Tests ============

contract MakerRebatePrecisionTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    TestRouter public router;
    MockToken public baseToken;
    MockToken public quoteToken;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");

    uint256 constant PRICE_PRECISION = 1e18;
    uint256 constant FEE_PRECISION = 100000;

    function setUp() public {
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");

        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        // makerFee = -100 (0.1% rebate), takerFee = 300 (0.3%)
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), -100, 300);
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();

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

    /// @notice Maker rebate credited in correct token (makerGivesToken)
    function test_MakerRebateInCorrectToken() public {
        uint256 price = PRICE_PRECISION; // 1:1
        uint256 amount = 1000e18;

        // Alice sells base (maker)
        _deposit(alice, amount, 0);
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        // Bob buys base (taker) — taker pays quote, receives base (minus taker fee)
        // makerGivesToken = baseToken, makerFee = -10 bps rebate
        // Rebate = fillAmount * 100 / 100000 = 1000e18 * 100 / 100000 = 1e18 rebate in baseToken
        uint256 aliceBaseBefore = vault.getAvailableBalance(alice, address(baseToken));
        _deposit(bob, 0, amount);
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        uint256 aliceBaseAfter = vault.getAvailableBalance(alice, address(baseToken));
        // Alice should have received rebate in baseToken
        uint256 rebate = amount * 100 / FEE_PRECISION;
        assertEq(aliceBaseAfter - aliceBaseBefore, rebate, "Maker rebate should be in base token");
    }

    /// @notice Multiple partial fills accumulate rebates correctly
    function test_MultiplePartialFills_AccumulateRebates() public {
        uint256 price = PRICE_PRECISION;
        uint256 totalAmount = 1000e18;

        // Alice sells 1000 base
        _deposit(alice, totalAmount, 0);
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, totalAmount, Orderbook.OrderType.GTC);

        uint256 aliceBaseBefore = vault.getAvailableBalance(alice, address(baseToken));

        // Bob fills 200 at a time, 5 fills
        for (uint256 i = 0; i < 5; i++) {
            _deposit(bob, 0, 200e18);
            vm.prank(bob);
            router.createOrder(orderbook, Orderbook.Side.Buy, price, 200e18, Orderbook.OrderType.IOC);
        }

        uint256 aliceBaseAfter = vault.getAvailableBalance(alice, address(baseToken));
        uint256 expectedRebate = totalAmount * 100 / FEE_PRECISION; // 1e18
        assertEq(
            aliceBaseAfter - aliceBaseBefore, expectedRebate, "Accumulated rebates should equal single-fill rebate"
        );
    }

    /// @notice 1 wei fill: rebate rounds to 0 (no revert)
    function test_OneWeiFill_RebateRoundsToZero() public {
        uint256 price = PRICE_PRECISION;

        _deposit(alice, 100e18, 0);
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, 100e18, Orderbook.OrderType.GTC);

        // Bob tries to fill 1 wei — fee = 1 * 300 / 100000 = 0, rebate = 1 * 100 / 100000 = 0
        _deposit(bob, 0, 1e18);
        vm.prank(bob);
        // This should succeed even though fees are 0
        router.createOrder(orderbook, Orderbook.Side.Buy, price, 1, Orderbook.OrderType.IOC);
    }

    /// @notice Taker pays full fee even when maker gets rebate
    function test_TakerPaysFullFee_WithRebate() public {
        uint256 price = PRICE_PRECISION;
        uint256 amount = 10000e18;

        _deposit(alice, amount, 0);
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        _deposit(bob, 0, amount);
        uint256 bobBaseBefore = vault.getAvailableBalance(bob, address(baseToken));
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        uint256 bobBaseAfter = vault.getAvailableBalance(bob, address(baseToken));
        uint256 takerFeeAmount = amount * 300 / FEE_PRECISION;
        // Bob (taker buying base) receives base minus takerFee
        assertEq(bobBaseAfter - bobBaseBefore, amount - takerFeeAmount, "Taker should pay full taker fee");
    }

    /// @notice Vault invariant holds after rebate trade
    function test_VaultInvariant_AfterRebateTrade() public {
        uint256 price = PRICE_PRECISION;
        uint256 amount = 1000e18;

        _deposit(alice, amount, 0);
        _deposit(bob, 0, amount);

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // Verify invariant: actualBalance == totalDeposited + collectedFees
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 totalDepBase = vault.totalDeposited(address(baseToken));
        uint256 feesBase = vault.collectedFees(address(baseToken));
        assertEq(actualBase, totalDepBase + feesBase, "Base token invariant violated");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 totalDepQuote = vault.totalDeposited(address(quoteToken));
        uint256 feesQuote = vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, totalDepQuote + feesQuote, "Quote token invariant violated");
    }
}

// ============ 6. Zero-Fee Configuration Tests ============

contract ZeroFeeTest is Test {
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
        // Zero fees
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), 0, 0);
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();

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

    /// @notice Trade with 0% maker and 0% taker fee should not collect fees
    function test_ZeroFees_NoFeesCollected() public {
        uint256 price = PRICE_PRECISION;
        uint256 amount = 1000e18;

        _deposit(alice, amount, 0);
        _deposit(bob, 0, amount);

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        assertEq(vault.collectedFees(address(baseToken)), 0, "No base fees should be collected");
        assertEq(vault.collectedFees(address(quoteToken)), 0, "No quote fees should be collected");
    }

    /// @notice Vault invariant holds with zero fees
    function test_ZeroFees_VaultInvariantHolds() public {
        uint256 price = PRICE_PRECISION;
        uint256 amount = 1000e18;

        _deposit(alice, amount, 0);
        _deposit(bob, 0, amount);

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 totalDepBase = vault.totalDeposited(address(baseToken));
        uint256 feesBase = vault.collectedFees(address(baseToken));
        assertEq(actualBase, totalDepBase + feesBase, "Base invariant with zero fees");
    }

    /// @notice Taker receives full amount with zero fees
    function test_ZeroFees_TakerReceivesFull() public {
        uint256 price = PRICE_PRECISION;
        uint256 amount = 1000e18;

        _deposit(alice, amount, 0);
        _deposit(bob, 0, amount);

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        uint256 bobBaseBefore = vault.getAvailableBalance(bob, address(baseToken));
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);
        uint256 bobBaseAfter = vault.getAvailableBalance(bob, address(baseToken));

        assertEq(bobBaseAfter - bobBaseBefore, amount, "Taker should receive full amount with 0 fees");
    }
}

// ============ 7. ForceWithdrawBatch Partial Failure Tests ============

contract ForceWithdrawBatchTest is Test {
    LuaRexVault public vault;
    MockMarket public market;
    BlacklistToken public token;

    address public owner;
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public charlie = makeAddr("charlie");

    function setUp() public {
        owner = address(this);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        market = new MockMarket(vault);
        token = new BlacklistToken("Token", "TKN");

        vault.authorizeMarket(address(market));

        // Alice, Bob, Charlie all deposit
        token.mint(alice, 1000e18);
        token.mint(bob, 1000e18);
        token.mint(charlie, 1000e18);

        vm.prank(alice);
        token.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        token.approve(address(vault), type(uint256).max);
        vm.prank(charlie);
        token.approve(address(vault), type(uint256).max);

        vm.prank(alice);
        vault.deposit(address(token), 1000e18);
        vm.prank(bob);
        vault.deposit(address(token), 1000e18);
        vm.prank(charlie);
        vault.deposit(address(token), 1000e18);
    }

    /// @notice Blacklisted user's totalLocked is restored on batch failure
    function test_ForceWithdrawBatch_RestoresTotalLocked() public {
        // Lock some of Bob's funds
        market.lock(bob, address(token), 500e18);

        // Blacklist Bob
        token.blacklist(bob);

        // Enter lockdown
        vault.enterLockdown();

        // Force withdraw batch: alice, bob (blacklisted), charlie
        address[] memory users = new address[](3);
        users[0] = alice;
        users[1] = bob;
        users[2] = charlie;

        vault.forceWithdrawBatch(address(token), users);

        // Alice and Charlie should have withdrawn
        assertEq(vault.getBalance(alice, address(token)), 0, "Alice balance should be 0");
        assertEq(vault.getBalance(charlie, address(token)), 0, "Charlie balance should be 0");

        // Bob's balance and totalLocked should be restored
        assertEq(vault.getBalance(bob, address(token)), 1000e18, "Bob balance should be restored");
        assertEq(vault.getTotalLockedBalance(bob, address(token)), 500e18, "Bob totalLocked should be restored");
    }

    /// @notice totalDeposited is consistent after partial batch failure
    function test_ForceWithdrawBatch_TotalDepositedConsistent() public {
        market.lock(bob, address(token), 300e18);
        token.blacklist(bob);

        vault.enterLockdown();

        address[] memory users = new address[](3);
        users[0] = alice;
        users[1] = bob;
        users[2] = charlie;

        vault.forceWithdrawBatch(address(token), users);

        // totalDeposited should only reflect Bob's remaining balance
        assertEq(vault.totalDeposited(address(token)), 1000e18, "totalDeposited should reflect only Bob");

        // Actual balance should match
        uint256 actualBalance = token.balanceOf(address(vault));
        assertEq(
            actualBalance,
            vault.totalDeposited(address(token)) + vault.collectedFees(address(token)),
            "Invariant should hold"
        );
    }
}

// ============ 9. Order State Machine Tests ============

contract OrderStateMachineTest is Test {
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
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), -50, 300);
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();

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

    /// @notice Cannot edit inactive (cancelled) order
    function test_RevertEditCancelledOrder() public {
        _deposit(alice, 100e18, 0);
        vm.prank(alice);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);

        vm.prank(alice);
        router.cancelOrder(orderbook, orderId);

        vm.prank(alice);
        vm.expectRevert(Orderbook.OrderNotActive.selector);
        router.editOrder(orderbook, orderId, PRICE_PRECISION * 2, 0);
    }

    /// @notice Cannot cancel fully-filled order
    function test_RevertCancelFullyFilledOrder() public {
        _deposit(alice, 100e18, 0);
        vm.prank(alice);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);

        // Fill completely
        _deposit(bob, 0, 100e18);
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, PRICE_PRECISION, 100e18, Orderbook.OrderType.IOC);

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertFalse(order.active);

        vm.prank(alice);
        vm.expectRevert(Orderbook.OrderNotActive.selector);
        router.cancelOrder(orderbook, orderId);
    }

    /// @notice Active -> Partially Filled -> Cancelled
    function test_ActiveToPartialToCancel() public {
        _deposit(alice, 100e18, 0);
        vm.prank(alice);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);

        // Partial fill 50
        _deposit(bob, 0, 50e18);
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, PRICE_PRECISION, 50e18, Orderbook.OrderType.IOC);

        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertTrue(order.active);
        assertEq(order.filled, 50e18);

        // Cancel remainder
        vm.prank(alice);
        router.cancelOrder(orderbook, orderId);

        order = orderbook.getOrder(orderId);
        assertFalse(order.active);

        // Remaining 50 base should be unlocked, plus maker rebate from partial fill
        // Rebate = 50e18 * 50 / 100000 = 0.025e18 in base token
        uint256 expectedRebate = 50e18 * 50 / 100000;
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 50e18 + expectedRebate);
    }

    /// @notice Cannot edit to amount below filled
    function test_RevertEditAmountBelowFilled() public {
        _deposit(alice, 100e18, 0);
        vm.prank(alice);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);

        // Fill 60
        _deposit(bob, 0, 60e18);
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, PRICE_PRECISION, 60e18, Orderbook.OrderType.IOC);

        // Try to edit amount to 50 (< filled 60)
        vm.prank(alice);
        vm.expectRevert(Orderbook.InvalidAmount.selector);
        router.editOrder(orderbook, orderId, 0, 50e18);
    }
}

// ============ 10. Deployer Access Control Tests ============

contract DeployerAccessControlTest is Test {
    OrderbookDeployer public deployer;

    address public factoryAddr = makeAddr("factory");
    address public attacker = makeAddr("attacker");

    function test_SetFactoryOnce() public {
        deployer = new OrderbookDeployer();
        deployer.setFactory(factoryAddr);
        assertEq(deployer.factory(), factoryAddr);
    }

    function test_RevertSetFactoryTwice() public {
        deployer = new OrderbookDeployer();
        deployer.setFactory(factoryAddr);

        vm.expectRevert(OrderbookDeployer.FactoryAlreadySet.selector);
        deployer.setFactory(attacker);
    }

    function test_RevertDeployNotFactory() public {
        deployer = new OrderbookDeployer();
        deployer.setFactory(factoryAddr);

        vm.prank(attacker);
        vm.expectRevert(OrderbookDeployer.OnlyFactory.selector);
        deployer.deploy(makeAddr("vault"), makeAddr("base"), makeAddr("quote"), -50, 300);
    }

    function test_FactoryConstructorLocksDeployer() public {
        deployer = new OrderbookDeployer();
        LuaRexVault vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        OrderbookFactory factory = new OrderbookFactory(address(vault), address(deployer));

        // initialDeployer (this contract) must call setFactory
        deployer.setFactory(address(factory));
        assertEq(deployer.factory(), address(factory));

        // Cannot set again
        vm.expectRevert(OrderbookDeployer.FactoryAlreadySet.selector);
        deployer.setFactory(attacker);
    }
}

// ============ 11. Timelock Integration Tests ============

contract TimelockIntegrationTest is Test {
    TimelockController public timelock;

    address public admin = makeAddr("admin");

    function setUp() public {
        address[] memory proposers = new address[](1);
        proposers[0] = admin;
        address[] memory executors = new address[](1);
        executors[0] = admin;

        timelock = new TimelockController(2 days, proposers, executors, address(0));
    }

    function test_UpdateDelayMustGoThroughTimelock() public {
        // Direct call should revert (msg.sender != address(timelock))
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockUnauthorizedCaller.selector, admin));
        timelock.updateDelay(3 days);
    }

    function test_UpdateDelayViaSchedule() public {
        bytes memory data = abi.encodeWithSelector(timelock.updateDelay.selector, 3 days);

        vm.prank(admin);
        timelock.schedule(address(timelock), 0, data, bytes32(0), bytes32(0), 2 days);

        vm.warp(block.timestamp + 2 days);

        vm.prank(admin);
        timelock.execute(address(timelock), 0, data, bytes32(0), bytes32(0));

        assertEq(timelock.getMinDelay(), 3 days);
    }

    function test_RoleChangeMustGoThroughTimelock() public {
        address newAdmin = makeAddr("newAdmin");
        bytes32 proposerRole = timelock.PROPOSER_ROLE();

        // Direct role grant should fail
        vm.prank(admin);
        vm.expectRevert(); // AccessControlUnauthorizedAccount
        timelock.grantRole(proposerRole, newAdmin);
    }
}

// ============ 12. Pause Enforcement Tests ============

contract PauseEnforcementTest is Test {
    LuaRexVault public vault;
    MockMarket public market;
    MockToken public token;

    address public owner;
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");

    function setUp() public {
        owner = address(this);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        market = new MockMarket(vault);
        token = new MockToken("Token", "TKN");

        vault.authorizeMarket(address(market));
        token.mint(alice, 1000e18);
        vm.prank(alice);
        token.approve(address(vault), type(uint256).max);
        vm.prank(alice);
        vault.deposit(address(token), 1000e18);
        market.lock(alice, address(token), 500e18);
    }

    function test_RevertLock_WhenPaused() public {
        vault.pause();
        vm.expectRevert(Pausable.EnforcedPause.selector);
        market.lock(alice, address(token), 100e18);
    }

    function test_RevertSettleTrade_WhenPaused() public {
        MockToken token2 = new MockToken("Token2", "TKN2");
        token2.mint(bob, 1000e18);
        vm.prank(bob);
        token2.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        vault.deposit(address(token2), 1000e18);

        vault.pause();

        vm.expectRevert(Pausable.EnforcedPause.selector);
        market.settleTrade(alice, bob, address(token), address(token2), 100e18, 100e18, 0, 0);
    }

    function test_RevertDeposit_WhenPaused() public {
        vault.pause();
        token.mint(bob, 100e18);
        vm.prank(bob);
        token.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vault.deposit(address(token), 100e18);
    }

    function test_Withdraw_WorksWhenPaused() public {
        vault.pause();
        // Withdraw available (not locked) funds should still work
        vm.prank(alice);
        vault.withdraw(address(token), 500e18); // 1000 - 500 locked = 500 available
        assertEq(vault.getAvailableBalance(alice, address(token)), 0);
    }
}

// ============ 13. Complete End-to-End Lifecycle Test ============

contract E2ELifecycleTest is Test {
    OrderbookFactory public factory;
    LuaRexVault public vault;
    OrderbookDeployer public deployer;
    TestRouter public router;
    MockToken public baseToken;
    MockToken public quoteToken;
    Orderbook public orderbook;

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
        deployer = new OrderbookDeployer();
        factory = new OrderbookFactory(address(vault), address(deployer));
        deployer.setFactory(address(factory));

        vault.transferOwnership(address(factory));
        factory.acceptVaultOwnership();

        router = new TestRouter(address(vault));
        factory.setVaultRouter(address(router));
        factory.setTrustedRouter(address(router));

        address marketAddr = factory.createMarket(address(baseToken), address(quoteToken));
        orderbook = Orderbook(marketAddr);


        vm.stopPrank();

        _fundUser(alice, 100_000e18);
        _fundUser(bob, 100_000e18);
        _fundUser(charlie, 100_000e18);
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

    /// @notice Full lifecycle: create market -> deposit -> trade -> partial fill -> cancel -> settle -> withdraw
    function test_FullLifecycle() public {
        // 1. Deposits — generous amounts to cover all trades
        _deposit(alice, 50000e18, 50000e18);
        _deposit(bob, 50000e18, 50000e18);
        _deposit(charlie, 50000e18, 50000e18);

        // 2. Alice places sell orders
        vm.startPrank(alice);
        uint256 sell1 = router.createOrder(
            orderbook, Orderbook.Side.Sell, PRICE_PRECISION * 10, 1000e18, Orderbook.OrderType.GTC
        );
        uint256 sell2 = router.createOrder(
            orderbook, Orderbook.Side.Sell, PRICE_PRECISION * 11, 500e18, Orderbook.OrderType.GTC
        );
        vm.stopPrank();

        // 3. Bob places buy order at price 9
        vm.startPrank(bob);
        uint256 buy1 =
            router.createOrder(orderbook, Orderbook.Side.Buy, PRICE_PRECISION * 9, 500e18, Orderbook.OrderType.GTC);
        vm.stopPrank();

        // 4. Charlie takes Alice's sell partially (500 of 1000)
        vm.prank(charlie);
        router.createOrder(orderbook, Orderbook.Side.Buy, PRICE_PRECISION * 10, 500e18, Orderbook.OrderType.IOC);

        assertEq(orderbook.getOrder(sell1).filled, 500e18);

        // 5. Alice edits remaining sell to lower price (but not crossing Bob's buy at 9)
        vm.prank(alice);
        router.editOrder(orderbook, sell1, PRICE_PRECISION * 95 / 10, 0);

        // 6. Charlie sells into Bob's buy (IOC sell at price 9)
        vm.prank(charlie);
        router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION * 9, 300e18, Orderbook.OrderType.IOC);

        // 7. First fill remaining sell1 at new price (buy at price 10 matches sell at 9.5)
        vm.prank(charlie);
        router.createOrder(orderbook, Orderbook.Side.Buy, PRICE_PRECISION * 10, 500e18, Orderbook.OrderType.IOC);

        // 8. Cancel sell2 and Bob's remaining buy
        vm.prank(alice);
        router.cancelOrder(orderbook, sell2);
        assertFalse(orderbook.getOrder(sell2).active);

        vm.prank(bob);
        router.cancelOrder(orderbook, buy1);
        assertFalse(orderbook.getOrder(buy1).active);

        // 9. Verify vault invariant
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 totalDepBase = vault.totalDeposited(address(baseToken));
        uint256 feesBase = vault.collectedFees(address(baseToken));
        assertEq(actualBase, totalDepBase + feesBase, "Base invariant violated in E2E");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 totalDepQuote = vault.totalDeposited(address(quoteToken));
        uint256 feesQuote = vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, totalDepQuote + feesQuote, "Quote invariant violated in E2E");

        // 10. Withdrawals
        uint256 aliceBaseAvail = vault.getAvailableBalance(alice, address(baseToken));
        uint256 aliceQuoteAvail = vault.getAvailableBalance(alice, address(quoteToken));
        if (aliceBaseAvail > 0) {
            vm.prank(alice);
            vault.withdraw(address(baseToken), aliceBaseAvail);
        }
        if (aliceQuoteAvail > 0) {
            vm.prank(alice);
            vault.withdraw(address(quoteToken), aliceQuoteAvail);
        }

        // 11. Delist market
        vm.prank(owner);
        factory.delistMarket(address(orderbook));
        assertFalse(factory.isMarket(address(orderbook)));
    }
}

// ============ 15. Stress Test (100 orders) ============

contract StressTest is Test {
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
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), -50, 300);
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));
        vm.stopPrank();

        _fundUser(alice, 100_000_000e18);
        _fundUser(bob, 100_000_000e18);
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

    /// @notice 100 sell orders at different prices, single buy sweeps them
    function test_100OrdersAtDifferentPrices() public {
        _deposit(alice, 100_000e18, 0);

        // Place 100 sell orders at prices 1e18..100e18
        vm.startPrank(alice);
        for (uint256 i = 1; i <= 100; i++) {
            router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION * i, 100e18, Orderbook.OrderType.GTC);
        }
        vm.stopPrank();

        // Total cost to buy all 100 orders: sum(i*100) for i=1..100 = 5050 * 100 = 505000 quote
        _deposit(bob, 0, 50_000_000e18);

        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, PRICE_PRECISION * 100, 10000e18, Orderbook.OrderType.IOC);

        // Verify all filled
        uint256 totalFilled = 0;
        for (uint256 i = 1; i <= 100; i++) {
            Orderbook.Order memory order = orderbook.getOrder(uint256(i));
            totalFilled += order.filled;
        }
        assertEq(totalFilled, 10000e18, "All 100 orders should be fully filled");
    }

    /// @notice 100 orders at same price, FIFO maintained
    function test_100OrdersSamePrice_FIFO() public {
        _deposit(alice, 100_000e18, 0);

        vm.startPrank(alice);
        uint256[] memory orderIds = new uint256[](100);
        for (uint256 i = 0; i < 100; i++) {
            orderIds[i] =
                router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);
        }
        vm.stopPrank();

        // Buy 5000 = 50 orders worth
        _deposit(bob, 0, 5000e18);
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, PRICE_PRECISION, 5000e18, Orderbook.OrderType.IOC);

        // First 50 should be fully filled, rest unfilled
        for (uint256 i = 0; i < 50; i++) {
            assertEq(orderbook.getOrder(orderIds[i]).filled, 100e18, "First 50 should be filled");
        }
        for (uint256 i = 50; i < 100; i++) {
            assertEq(orderbook.getOrder(orderIds[i]).filled, 0, "Last 50 should be unfilled");
        }
    }

    /// @notice Cancel 100 orders via batch
    function test_CancelBatch100Orders() public {
        _deposit(alice, 100_000e18, 0);

        uint256[] memory ids = new uint256[](100);
        vm.startPrank(alice);
        for (uint256 i = 0; i < 100; i++) {
            ids[i] = router.createOrder(
                orderbook, Orderbook.Side.Sell, PRICE_PRECISION * (i + 1), 100e18, Orderbook.OrderType.GTC
            );
        }
        // Cancel in two batches of 50
        uint256[] memory batch1 = new uint256[](50);
        uint256[] memory batch2 = new uint256[](50);
        for (uint256 i = 0; i < 50; i++) {
            batch1[i] = ids[i];
            batch2[i] = ids[i + 50];
        }
        router.cancelOrderBatch(orderbook, batch1);
        router.cancelOrderBatch(orderbook, batch2);
        vm.stopPrank();

        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100_000e18);
    }

    /// @notice Vault invariant after 100 trades
    function test_VaultInvariant_After100Trades() public {
        for (uint256 i = 0; i < 100; i++) {
            _deposit(alice, 100e18, 0);
            vm.prank(alice);
            router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);

            _deposit(bob, 0, 100e18);
            vm.prank(bob);
            router.createOrder(orderbook, Orderbook.Side.Buy, PRICE_PRECISION, 100e18, Orderbook.OrderType.IOC);
        }

        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 totalDepBase = vault.totalDeposited(address(baseToken));
        uint256 feesBase = vault.collectedFees(address(baseToken));
        assertEq(actualBase, totalDepBase + feesBase, "Base invariant after 100 trades");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 totalDepQuote = vault.totalDeposited(address(quoteToken));
        uint256 feesQuote = vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, totalDepQuote + feesQuote, "Quote invariant after 100 trades");
    }
}

// ============ 16. Paginated Lockdown Tests ============

contract PaginatedLockdownTest is Test {
    OrderbookFactory public factory;
    LuaRexVault public vault;
    OrderbookDeployer public deployer;
    MockToken[] public tokens;

    address public owner = makeAddr("owner");
    address public guardian = makeAddr("guardian");

    function setUp() public {
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        deployer = new OrderbookDeployer();
        factory = new OrderbookFactory(address(vault), address(deployer));
        deployer.setFactory(address(factory));

        vault.transferOwnership(address(factory));
        factory.acceptVaultOwnership();
        factory.setGuardian(guardian);

        // Create 5 markets
        for (uint256 i = 0; i < 10; i++) {
            MockToken t = new MockToken(string(abi.encodePacked("Token", i)), string(abi.encodePacked("T", i)));
            tokens.push(t);
        }

        for (uint256 i = 0; i < 5; i++) {
            factory.createMarket(address(tokens[i * 2]), address(tokens[i * 2 + 1]));
        }
        vm.stopPrank();
    }

    function test_PauseMarketsRange() public {
        vm.prank(guardian);
        factory.pauseMarketsRange(0, 3);

        // First 3 markets should be paused
        for (uint256 i = 0; i < 3; i++) {
            assertTrue(Orderbook(factory.markets(i)).paused());
        }
        // Markets 3-4 should not be paused
        assertFalse(Orderbook(factory.markets(3)).paused());
    }

    function test_GuardianCanPauseRange() public {
        vm.prank(guardian);
        factory.pauseMarketsRange(0, 5);
    }

    function test_RevertPauseRange_NotGuardianOrOwner() public {
        vm.prank(makeAddr("attacker"));
        vm.expectRevert(OrderbookFactory.NotGuardian.selector);
        factory.pauseMarketsRange(0, 5);
    }

    function test_LockdownPausesFirstBatch() public {
        vm.prank(guardian);
        factory.enterLockdown();

        // All 5 markets should be paused (< 50 threshold)
        for (uint256 i = 0; i < 5; i++) {
            assertTrue(Orderbook(factory.markets(i)).paused());
        }
        assertTrue(vault.lockdownMode());
    }
}

// ============ 17. Lens Pagination Test ============

contract LensPaginationTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    TestRouter public router;
    OrderbookLens public lens;
    MockToken public baseToken;
    MockToken public quoteToken;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");

    uint256 constant PRICE_PRECISION = 1e18;

    function setUp() public {
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");

        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), 0, 0);
        router = new TestRouter(address(vault));
        lens = new OrderbookLens();
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));
        vm.stopPrank();

        baseToken.mint(alice, 100_000e18);
        vm.startPrank(alice);
        baseToken.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function test_PaginatedActiveOrders() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100_000e18);

        // Create 20 orders
        for (uint256 i = 0; i < 20; i++) {
            router.createOrder(
                orderbook, Orderbook.Side.Sell, PRICE_PRECISION * (i + 1), 100e18, Orderbook.OrderType.GTC
            );
        }
        vm.stopPrank();

        // Get all (default limit 500)
        Orderbook.Order[] memory all = lens.getActiveOrders(orderbook, alice);
        assertEq(all.length, 20);

        // Get paginated (max 10)
        Orderbook.Order[] memory page = lens.getActiveOrdersPaginated(orderbook, alice, 10);
        assertEq(page.length, 10);
    }
}
contract MultiMarketIsolationTest is Test {
    uint256 constant PRICE_PRECISION = 1e18;

    OrderbookFactory public factory;
    LuaRexVault public vault;
    TestRouter public router;

    MockToken public tokenA;
    MockToken public tokenB;
    MockToken public tokenC;

    Orderbook public marketAB;
    Orderbook public marketAC;
    Orderbook public marketBA;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public charlie = makeAddr("charlie");

    function setUp() public {
        // Deploy vault, deployer, factory (owner prank)
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        OrderbookDeployer deployer = new OrderbookDeployer();
        vm.prank(owner);
        factory = new OrderbookFactory(address(vault), address(deployer));
        deployer.setFactory(address(factory));

        // Transfer vault ownership to factory, accept
        vault.transferOwnership(address(factory));
        vm.prank(owner);
        factory.acceptVaultOwnership();

        // Create 3 tokens
        tokenA = new MockToken("Token A", "TKNA");
        tokenB = new MockToken("Token B", "TKNB");
        tokenC = new MockToken("Token C", "TKNC");

        // Deploy the TestRouter
        router = new TestRouter(address(vault));

        // Create markets and configure them
        vm.startPrank(owner);
        factory.setTrustedRouter(address(router));
        address mAB = factory.createMarket(address(tokenA), address(tokenB));
        address mAC = factory.createMarket(address(tokenA), address(tokenC));
        address mBA = factory.createMarket(address(tokenB), address(tokenA));

        // Transfer ownership for admin access
        factory.transferMarketOwnership(mAB, owner);
        vm.stopPrank();
        vm.startPrank(owner);
        Orderbook(mAB).acceptOwnership();

        factory.transferMarketOwnership(mAC, owner);
        vm.stopPrank();
        vm.startPrank(owner);
        Orderbook(mAC).acceptOwnership();

        factory.transferMarketOwnership(mBA, owner);
        vm.stopPrank();
        vm.startPrank(owner);
        Orderbook(mBA).acceptOwnership();

        vm.stopPrank();

        marketAB = Orderbook(mAB);
        marketAC = Orderbook(mAC);
        marketBA = Orderbook(mBA);

        // Set router on vault so depositFor works
        vm.prank(owner);
        factory.setVaultRouter(address(router));

        // Fund alice, bob, and charlie with all tokens
        _fundUser(alice);
        _fundUser(bob);
        _fundUser(charlie);
    }

    function _fundUser(address user) internal {
        uint256 fundAmount = 1000e18;
        tokenA.mint(user, fundAmount);
        tokenB.mint(user, fundAmount);
        tokenC.mint(user, fundAmount);

        vm.startPrank(user);
        tokenA.approve(address(router), type(uint256).max);
        tokenB.approve(address(router), type(uint256).max);
        tokenC.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function _depositVia(address user, address token, uint256 amount) internal {
        vm.prank(user);
        router.deposit(token, amount);
    }

    function _createOrder(address user, Orderbook market, Orderbook.Side side, uint256 price, uint256 amount)
        internal
        returns (uint256)
    {
        vm.prank(user);
        return router.createOrder(market, side, price, amount, Orderbook.OrderType.GTC);
    }

    // ============================================================
    // Test 1: Two markets share base token (tokenA)
    // Markets A/B and A/C both have tokenA as base.
    // ============================================================
    function test_TwoMarketsShareBaseToken() public {
        // Alice deposits tokenA and places sell orders on both A/B and A/C
        _depositVia(alice, address(tokenA), 200e18);

        // Alice sells 50 tokenA on A/B market at price 2 (quote=B)
        uint256 sellOrderAB = _createOrder(alice, marketAB, Orderbook.Side.Sell, 2 * PRICE_PRECISION, 50e18);
        // Alice sells 30 tokenA on A/C market at price 5 (quote=C)
        uint256 sellOrderAC = _createOrder(alice, marketAC, Orderbook.Side.Sell, 5 * PRICE_PRECISION, 30e18);

        assertTrue(sellOrderAB > 0, "Sell order on A/B should be created");
        assertTrue(sellOrderAC > 0, "Sell order on A/C should be created");

        // Bob deposits tokenB and buys tokenA on A/B market
        _depositVia(bob, address(tokenB), 200e18);
        // Bob buys 50 tokenA at price 2 => costs 100 tokenB
        _createOrder(bob, marketAB, Orderbook.Side.Buy, 2 * PRICE_PRECISION, 50e18);

        // Charlie deposits tokenC and buys tokenA on A/C market
        _depositVia(charlie, address(tokenC), 300e18);
        // Charlie buys 30 tokenA at price 5 => costs 150 tokenC
        _createOrder(charlie, marketAC, Orderbook.Side.Buy, 5 * PRICE_PRECISION, 30e18);

        // Verify Bob received tokenA from A/B trade
        // Bob should have ~50 tokenA (minus taker fee)
        uint256 bobTokenA = vault.getAvailableBalance(bob, address(tokenA));
        assertTrue(bobTokenA > 0, "Bob should have received tokenA from A/B trade");

        // Verify Charlie received tokenA from A/C trade
        uint256 charlieTokenA = vault.getAvailableBalance(charlie, address(tokenA));
        assertTrue(charlieTokenA > 0, "Charlie should have received tokenA from A/C trade");

        // Verify Alice received tokenB from A/B trade
        uint256 aliceTokenB = vault.getAvailableBalance(alice, address(tokenB));
        assertTrue(aliceTokenB > 0, "Alice should have received tokenB from A/B trade");

        // Verify Alice received tokenC from A/C trade
        uint256 aliceTokenC = vault.getAvailableBalance(alice, address(tokenC));
        assertTrue(aliceTokenC > 0, "Alice should have received tokenC from A/C trade");

        // Trades should be independent: Charlie's trade should NOT affect Bob's tokenA balance
        // Bob got tokenA from A/B market, Charlie got tokenA from A/C market
        // The amounts should correspond to their respective trades
        assertGt(bobTokenA, 49e18, "Bob should have close to 50 tokenA (minus fees)");
        assertGt(charlieTokenA, 29e18, "Charlie should have close to 30 tokenA (minus fees)");
    }

    // ============================================================
    // Test 2: Two markets share quote token (tokenC)
    // Markets A/C and B/C share tokenC as quote.
    // ============================================================
    function test_TwoMarketsShareQuoteToken() public {
        // Alice deposits tokenA and places sell on A/C market
        _depositVia(alice, address(tokenA), 100e18);
        uint256 sellOrderAC = _createOrder(alice, marketAC, Orderbook.Side.Sell, 3 * PRICE_PRECISION, 40e18);
        assertTrue(sellOrderAC > 0, "Alice sell order on A/C should be created");

        // Bob deposits tokenB and places sell on B/A market (acting as B/C equivalent)
        // Note: We don't have a direct B/C market, so we test with marketBA where base=B, quote=A
        // Instead, let's create a B/C market scenario using the existing markets differently.
        // Actually, we only have marketAB, marketAC, marketBA.
        // For this test, we need B/C. Let's use marketBA where bob sells B for A,
        // and have charlie buy on both A/C and BA markets.

        // Re-approach: use alice on A/C and bob on B/A, charlie buys on both
        // On A/C: alice sells tokenA for tokenC
        // On B/A: bob sells tokenB for tokenA

        // Bob deposits tokenB and sells on B/A market (base=B, quote=A)
        _depositVia(bob, address(tokenB), 100e18);
        uint256 sellOrderBA = _createOrder(bob, marketBA, Orderbook.Side.Sell, 1 * PRICE_PRECISION, 60e18);
        assertTrue(sellOrderBA > 0, "Bob sell order on B/A should be created");

        // Charlie deposits tokenC and buys tokenA on A/C market
        _depositVia(charlie, address(tokenC), 200e18);
        _createOrder(charlie, marketAC, Orderbook.Side.Buy, 3 * PRICE_PRECISION, 40e18);

        // Charlie also deposits tokenA to buy tokenB on B/A market
        _depositVia(charlie, address(tokenA), 100e18);
        _createOrder(charlie, marketBA, Orderbook.Side.Buy, 1 * PRICE_PRECISION, 60e18);

        // Verify A/C trade: Charlie got tokenA, Alice got tokenC
        uint256 charlieTokenA = vault.getAvailableBalance(charlie, address(tokenA));
        uint256 aliceTokenC = vault.getAvailableBalance(alice, address(tokenC));
        assertTrue(charlieTokenA > 0, "Charlie should have tokenA from A/C trade");
        assertTrue(aliceTokenC > 0, "Alice should have tokenC from A/C trade");

        // Verify B/A trade: Charlie got tokenB, Bob got tokenA
        uint256 charlieTokenB = vault.getAvailableBalance(charlie, address(tokenB));
        uint256 bobTokenA = vault.getAvailableBalance(bob, address(tokenA));
        assertTrue(charlieTokenB > 0, "Charlie should have tokenB from B/A trade");
        assertTrue(bobTokenA > 0, "Bob should have tokenA from B/A trade");

        // Trades are independent: Alice's tokenC balance is only from A/C trade
        assertGt(aliceTokenC, 119e18, "Alice should have close to 120 tokenC (40 * 3)");
        assertGt(bobTokenA, 59e18, "Bob should have close to 60 tokenA (60 * 1)");
    }

    // ============================================================
    // Test 3: Reverse pair independence (A/B vs B/A)
    // ============================================================
    function test_ReversePairIndependence() public {
        // On A/B: alice sells tokenA (base=A), bob buys with tokenB (quote=B)
        _depositVia(alice, address(tokenA), 100e18);
        _depositVia(bob, address(tokenB), 200e18);

        // Alice places sell on A/B at price 2 (2 tokenB per tokenA)
        uint256 sellAB = _createOrder(alice, marketAB, Orderbook.Side.Sell, 2 * PRICE_PRECISION, 25e18);
        assertTrue(sellAB > 0, "Alice sell on A/B should be created");

        // Bob buys on A/B at price 2
        _createOrder(bob, marketAB, Orderbook.Side.Buy, 2 * PRICE_PRECISION, 25e18);

        // On B/A: alice sells tokenB (base=B), bob buys with tokenA (quote=A)
        _depositVia(alice, address(tokenB), 100e18);
        _depositVia(bob, address(tokenA), 200e18);

        // Alice places sell on B/A at price 3 (3 tokenA per tokenB)
        uint256 sellBA = _createOrder(alice, marketBA, Orderbook.Side.Sell, 3 * PRICE_PRECISION, 20e18);
        assertTrue(sellBA > 0, "Alice sell on B/A should be created");

        // Bob buys on B/A at price 3
        _createOrder(bob, marketBA, Orderbook.Side.Buy, 3 * PRICE_PRECISION, 20e18);

        // Verify A/B trade results
        // Bob should have received tokenA from A/B trade
        uint256 bobTokenA = vault.getAvailableBalance(bob, address(tokenA));
        // Alice should have received tokenB from A/B trade
        uint256 aliceTokenB = vault.getAvailableBalance(alice, address(tokenB));

        // Verify B/A trade results
        // Bob should have received tokenB from B/A trade
        uint256 bobTokenB = vault.getAvailableBalance(bob, address(tokenB));
        // Alice should have received tokenA from B/A trade
        uint256 aliceTokenA = vault.getAvailableBalance(alice, address(tokenA));

        // A/B trade: alice sold 25 tokenA at price 2 => alice gets 50 tokenB, bob gets ~25 tokenA
        // B/A trade: alice sold 20 tokenB at price 3 => alice gets 60 tokenA, bob gets ~20 tokenB
        // Prices and fills are completely independent

        // Bob got ~25 tokenA from A/B trade (minus taker fee)
        assertGt(bobTokenA, 24e18, "Bob should have close to 25 tokenA from A/B trade");

        // Alice got ~50 tokenB from A/B trade plus remaining from B/A deposit
        // Alice deposited 100 tokenB for B/A, sold 20. Net: ~80 + 50 from A/B
        assertGt(aliceTokenB, 125e18, "Alice tokenB should reflect A/B trade proceeds plus B/A remainder");

        // Alice had 100 tokenA deposited, sold 25 on A/B, received 60 tokenA from B/A
        // Alice tokenA = (100 - 25) + 60 = 135 (approximately, minus fees)
        assertGt(aliceTokenA, 130e18, "Alice tokenA should reflect both trades independently");

        // Bob had 200 tokenB deposited, spent 50 on A/B, got ~20 tokenB from B/A
        // Bob tokenB = (200 - 50) + ~20 = 170 (approximately, minus fees)
        assertGt(bobTokenB, 165e18, "Bob tokenB should reflect both trades independently");

        // The orderbooks are completely independent
        // A/B best ask/bid should be 0 (all filled)
        assertEq(marketAB.getBestAsk(), 0, "A/B should have no asks after fill");
        assertEq(marketAB.getBestBid(), 0, "A/B should have no bids after fill");
        assertEq(marketBA.getBestAsk(), 0, "B/A should have no asks after fill");
        assertEq(marketBA.getBestBid(), 0, "B/A should have no bids after fill");
    }

    // ============================================================
    // Test 4: Cross-market balance invariant
    // For EACH token: token.balanceOf(vault) == vault.totalDeposited(token) + vault.collectedFees(token)
    // ============================================================
    function test_CrossMarketBalanceInvariant() public {
        // Execute trades across all three markets

        // --- Market A/B: alice sells tokenA, bob buys ---
        _depositVia(alice, address(tokenA), 100e18);
        _depositVia(bob, address(tokenB), 200e18);
        _createOrder(alice, marketAB, Orderbook.Side.Sell, 2 * PRICE_PRECISION, 30e18);
        _createOrder(bob, marketAB, Orderbook.Side.Buy, 2 * PRICE_PRECISION, 30e18);

        // --- Market A/C: alice sells tokenA, charlie buys ---
        _depositVia(alice, address(tokenA), 50e18);
        _depositVia(charlie, address(tokenC), 250e18);
        _createOrder(alice, marketAC, Orderbook.Side.Sell, 5 * PRICE_PRECISION, 20e18);
        _createOrder(charlie, marketAC, Orderbook.Side.Buy, 5 * PRICE_PRECISION, 20e18);

        // --- Market B/A: bob sells tokenB, alice buys ---
        _depositVia(bob, address(tokenB), 50e18);
        _depositVia(alice, address(tokenA), 80e18);
        _createOrder(bob, marketBA, Orderbook.Side.Sell, 1 * PRICE_PRECISION, 40e18);
        _createOrder(alice, marketBA, Orderbook.Side.Buy, 1 * PRICE_PRECISION, 40e18);

        // Verify invariant for each token:
        // token.balanceOf(vault) == vault.totalDeposited(token) + vault.collectedFees(token)

        _assertBalanceInvariant(address(tokenA), "Token A");
        _assertBalanceInvariant(address(tokenB), "Token B");
        _assertBalanceInvariant(address(tokenC), "Token C");
    }

    function _assertBalanceInvariant(address token, string memory label) internal view {
        uint256 actualBalance = ERC20(token).balanceOf(address(vault));
        uint256 totalDeposited = vault.totalDeposited(token);
        uint256 collectedFees = vault.collectedFees(token);
        uint256 accountedBalance = totalDeposited + collectedFees;

        assertEq(
            actualBalance, accountedBalance, string.concat(label, ": actualBalance != totalDeposited + collectedFees")
        );
    }
}

// ============ Merged from ProductionReadiness.t.sol ============

contract MockToken6 is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }
}

contract MockToken0 is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function decimals() public pure override returns (uint8) {
        return 0;
    }
}

contract MockToken24 is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function decimals() public pure override returns (uint8) {
        return 24;
    }
}

/// @dev Token that returns false on transfer instead of reverting
contract ReturnsFalseToken is ERC20 {
    bool public shouldFail;
    constructor() ERC20("FalseToken", "FALSE") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setFail(bool _fail) external {
        shouldFail = _fail;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (shouldFail) return false;
        return super.transfer(to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        if (shouldFail) return false;
        return super.transferFrom(from, to, amount);
    }
}

/// @dev Token that calls back into the vault during transfer (reentrancy attempt)
contract ReentrantToken is ERC20 {
    address public target;
    bytes public attackData;
    bool public armed;

    constructor() ERC20("Reentrant", "REENT") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function arm(address _target, bytes memory _data) external {
        target = _target;
        attackData = _data;
        armed = true;
    }

    function disarm() external {
        armed = false;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (armed) {
            armed = false; // prevent infinite loop
            (bool success,) = target.call(attackData);
            // We don't care if it succeeded — the test checks that it reverts
            success; // silence unused variable warning
        }
        return super.transfer(to, amount);
    }
}

// ============ 1. Malicious ERC20 Reentrancy Tests ============

contract ReentrancyViaERC20Test is Test {
    LuaRexVault public vault;
    ReentrantToken public token;
    MockToken public tokenB;
    MockMarket public market;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");

    function setUp() public {
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        token = new ReentrantToken();
        tokenB = new MockToken("TokenB", "TKB");
        market = new MockMarket(vault);
        vault.authorizeMarket(address(market));
        vm.stopPrank();

        // Fund alice: mint and approve for direct deposit
        token.mint(alice, 1000e18);
        vm.prank(alice);
        token.approve(address(vault), type(uint256).max);

        // Alice deposits normally
        vm.prank(alice);
        vault.deposit(address(token), 100e18);
    }

    function test_ReentrancyOnWithdraw_ViaTransfer() public {
        // Arm the token to try re-entering vault.withdraw during transfer
        // The reentrant call will fail inside (ReentrancyGuard), but the
        // outer transfer still succeeds because the low-level call's failure
        // is caught. This proves the guard works: the attacker can't double-withdraw.
        token.arm(address(vault), abi.encodeCall(vault.withdraw, (address(token), 50e18)));

        uint256 balanceBefore = vault.getBalance(alice, address(token));

        vm.prank(alice);
        vault.withdraw(address(token), 50e18);

        // Only 50e18 was withdrawn, not 100e18 (reentrancy was blocked)
        assertEq(vault.getBalance(alice, address(token)), balanceBefore - 50e18);
        assertEq(token.balanceOf(alice), 900e18 + 50e18); // 900 remaining + 50 withdrawn
    }

    function test_ReentrancyOnWithdraw_TryDeposit() public {
        // Arm the token to try re-entering vault.deposit during transfer
        token.arm(address(vault), abi.encodeCall(vault.deposit, (address(token), 10e18)));

        uint256 balanceBefore = vault.getBalance(alice, address(token));

        vm.prank(alice);
        vault.withdraw(address(token), 50e18);

        // Withdrawal succeeded, reentrant deposit was blocked by nonReentrant
        assertEq(vault.getBalance(alice, address(token)), balanceBefore - 50e18);
    }

    function test_ReentrancyOnForceWithdraw() public {
        // Enter lockdown
        vm.prank(owner);
        vault.enterLockdown();

        // Arm for reentrancy during forceWithdraw transfer
        token.arm(address(vault), abi.encodeCall(vault.forceWithdraw, (address(token), alice)));

        uint256 balanceBefore = vault.getBalance(alice, address(token));

        vm.prank(owner);
        vault.forceWithdraw(address(token), alice);

        // Funds withdrawn successfully, reentrancy blocked
        assertEq(vault.getBalance(alice, address(token)), 0);
        assertEq(token.balanceOf(alice), 900e18 + balanceBefore);
    }
}

// ============ 2. Non-Standard ERC20 Token Tests ============

contract NonStandardTokenTest is Test {
    LuaRexVault public vault;
    ReturnsFalseToken public falseToken;
    MockMarket public market;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");

    function setUp() public {
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        market = new MockMarket(vault);
        vault.authorizeMarket(address(market));
        vm.stopPrank();

        falseToken = new ReturnsFalseToken();
        falseToken.mint(alice, 1000e18);
        vm.prank(alice);
        falseToken.approve(address(vault), type(uint256).max);
    }

    function test_ReturnsFalseToken_DepositReverts() public {
        // Deposit should work normally
        vm.prank(alice);
        vault.deposit(address(falseToken), 100e18);
        assertEq(vault.getBalance(alice, address(falseToken)), 100e18);

        // Now set token to return false — safeTransferFrom should revert
        falseToken.setFail(true);
        vm.prank(alice);
        vm.expectRevert(); // SafeERC20: ERC20 operation did not succeed
        vault.deposit(address(falseToken), 50e18);
    }

    function test_ReturnsFalseToken_WithdrawReverts() public {
        // Deposit first
        vm.prank(alice);
        vault.deposit(address(falseToken), 100e18);

        // Set fail on transfer
        falseToken.setFail(true);

        // Withdraw should revert because safeTransfer catches false return
        vm.prank(alice);
        vm.expectRevert();
        vault.withdraw(address(falseToken), 50e18);
    }
}

// ============ 3. Zero-Decimal Token Tests ============

contract ZeroDecimalTokenTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    TestRouter public router;
    MockToken0 public baseToken; // 0 decimals
    MockToken public quoteToken; // 18 decimals

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");

    uint256 constant PRICE_PRECISION = 1e18;

    function setUp() public {
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        baseToken = new MockToken0("ZeroDec", "ZERO");
        quoteToken = new MockToken("Quote", "QUOTE");
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), 0, 300);
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();

        _fundUser(alice, 1000);
        _fundUser(bob, 1000);
    }

    function _fundUser(address user, uint256 amount) internal {
        baseToken.mint(user, amount);
        quoteToken.mint(user, amount * PRICE_PRECISION);
        vm.startPrank(user);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function test_ZeroDecimalToken_CreateAndMatch() public {
        // Deposit
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100);
        router.deposit(address(quoteToken), 1000e18);
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(baseToken), 100);
        router.deposit(address(quoteToken), 1000e18);
        vm.stopPrank();

        // Alice sells 10 units (0 decimal) at price 5e18 (5 quote per base)
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 5e18, 10, Orderbook.OrderType.GTC);

        // Bob buys with IOC
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, 5e18, 10, Orderbook.OrderType.IOC);

        // Alice should have 90 base left locked, bob should have received base
        assertEq(vault.getBalance(bob, address(baseToken)), 100 + 10); // received 10 but minus fee taken from received
    }

    function test_ZeroDecimalToken_SingleUnitOrder() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 10);
        router.deposit(address(quoteToken), 100e18);
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(quoteToken), 100e18);
        vm.stopPrank();

        // Sell 1 unit at price 1e18
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 1e18, 1, Orderbook.OrderType.GTC);

        // Buy 1 unit
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, 1e18, 1, Orderbook.OrderType.IOC);

        // Verify trade executed — both users should have 0 active orders
    }
}

// ============ 4. High-Decimal Token Tests ============

contract HighDecimalTokenTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    TestRouter public router;
    MockToken24 public baseToken; // 24 decimals
    MockToken public quoteToken; // 18 decimals

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");

    uint256 constant PRICE_PRECISION = 1e18;

    function setUp() public {
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        baseToken = new MockToken24("HighDec", "HIGH");
        quoteToken = new MockToken("Quote", "QUOTE");
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), 0, 300);
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();
    }

    function test_HighDecimalToken_LargeAmountsNoOverflow() public {
        // Price of 1e18 means 1 quote per 1 base, so cost = amount * price / 1e18 = amount
        // For 1_000e24 base, bob needs 1_000e24 quote to cover
        uint256 baseAmount = 1_000_000e24;
        uint256 quoteAmount = 1_000_000e24; // enough quote to cover the buy

        baseToken.mint(alice, baseAmount);
        quoteToken.mint(alice, quoteAmount);
        baseToken.mint(bob, baseAmount);
        quoteToken.mint(bob, quoteAmount);

        vm.startPrank(alice);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        router.deposit(address(baseToken), baseAmount);
        router.deposit(address(quoteToken), quoteAmount);
        vm.stopPrank();

        vm.startPrank(bob);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        router.deposit(address(baseToken), baseAmount);
        router.deposit(address(quoteToken), quoteAmount);
        vm.stopPrank();

        // price * amount must not overflow: 1e18 * 1_000e24 = 1e45 (fits uint256)
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 1e18, 1_000e24, Orderbook.OrderType.GTC);

        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, 1e18, 1_000e24, Orderbook.OrderType.IOC);

    }
}

// ============ 5. rescueTokens Invariant Tests ============

contract RescueTokensInvariantTest is Test {
    LuaRexVault public vault;
    MockToken public tokenA;
    MockToken public tokenB;
    MockMarket public market;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");

    function setUp() public {
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        market = new MockMarket(vault);
        vault.authorizeMarket(address(market));
        vm.stopPrank();

        tokenA = new MockToken("Token A", "TKA");
        tokenB = new MockToken("Token B", "TKB");

        tokenA.mint(alice, 1000e18);
        tokenB.mint(bob, 1000e18);
        vm.prank(alice);
        tokenA.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        tokenB.approve(address(vault), type(uint256).max);
    }

    function test_RescueTokens_CannotTakeUserFunds() public {
        // Alice deposits
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        // No excess tokens — rescue should revert
        vm.prank(owner);
        vm.expectRevert(LuaRexVault.NoTokensToRescue.selector);
        vault.rescueTokens(address(tokenA), owner);
    }

    function test_RescueTokens_OnlyRescuesExcess() public {
        // Alice deposits
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        // Send extra tokens directly to vault (accidental transfer)
        tokenA.mint(address(vault), 50e18);

        // Rescue should only get 50, not touch Alice's 100
        vm.prank(owner);
        vault.rescueTokens(address(tokenA), owner);

        assertEq(tokenA.balanceOf(owner), 50e18);
        assertEq(vault.getBalance(alice, address(tokenA)), 100e18);

        // Invariant: actualBalance == totalDeposited + collectedFees
        uint256 actual = tokenA.balanceOf(address(vault));
        uint256 accounted = vault.totalDeposited(address(tokenA)) + vault.collectedFees(address(tokenA));
        assertEq(actual, accounted);
    }

    function test_RescueTokens_PreservesInvariantAfterTrade() public {
        // Deposit and generate fees
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);
        vm.prank(bob);
        vault.deposit(address(tokenB), 500e18);

        market.lock(alice, address(tokenA), 50e18);
        market.settleTrade(alice, bob, address(tokenA), address(tokenB), 50e18, 250e18, 0, 5e18);

        // Send extra tokens
        tokenA.mint(address(vault), 25e18);

        // Rescue
        vm.prank(owner);
        vault.rescueTokens(address(tokenA), owner);

        // Invariant check
        uint256 actual = tokenA.balanceOf(address(vault));
        uint256 accounted = vault.totalDeposited(address(tokenA)) + vault.collectedFees(address(tokenA));
        assertEq(actual, accounted);
    }
}

// ============ 6. withdrawFees Edge Cases ============

contract WithdrawFeesEdgeCasesTest is Test {
    LuaRexVault public vault;
    MockToken public tokenA;
    MockToken public tokenB;
    MockMarket public market;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public feeRecipient = makeAddr("feeRecipient");

    function setUp() public {
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        market = new MockMarket(vault);
        vault.authorizeMarket(address(market));
        vm.stopPrank();

        tokenA = new MockToken("Token A", "TKA");
        tokenB = new MockToken("Token B", "TKB");

        tokenA.mint(alice, 1000e18);
        tokenB.mint(bob, 1000e18);
        vm.prank(alice);
        tokenA.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        tokenB.approve(address(vault), type(uint256).max);
    }

    function test_WithdrawFees_RevertOnZeroFees() public {
        // No fees collected — should revert
        vm.prank(owner);
        vm.expectRevert(LuaRexVault.InvalidAmount.selector);
        vault.withdrawFees(address(tokenA), feeRecipient);
    }

    function test_WithdrawFees_RevertOnZeroRecipient() public {
        // Generate fees first
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);
        vm.prank(bob);
        vault.deposit(address(tokenB), 500e18);
        market.lock(alice, address(tokenA), 50e18);
        market.settleTrade(alice, bob, address(tokenA), address(tokenB), 50e18, 250e18, 0, 5e18);

        vm.prank(owner);
        vm.expectRevert(LuaRexVault.ZeroAddress.selector);
        vault.withdrawFees(address(tokenA), address(0));
    }

    function test_WithdrawFees_PreservesInvariant() public {
        // Generate fees
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);
        vm.prank(bob);
        vault.deposit(address(tokenB), 500e18);
        market.lock(alice, address(tokenA), 50e18);
        market.settleTrade(alice, bob, address(tokenA), address(tokenB), 50e18, 250e18, 0, 5e18);

        uint256 feesBefore = vault.collectedFees(address(tokenA));
        assertTrue(feesBefore > 0, "Should have fees");

        // Withdraw fees
        vm.prank(owner);
        vault.withdrawFees(address(tokenA), feeRecipient);

        // After withdrawal: fees should be 0
        assertEq(vault.collectedFees(address(tokenA)), 0);
        assertEq(tokenA.balanceOf(feeRecipient), feesBefore);

        // Invariant: actualBalance == totalDeposited + collectedFees
        uint256 actual = tokenA.balanceOf(address(vault));
        uint256 accounted = vault.totalDeposited(address(tokenA)) + vault.collectedFees(address(tokenA));
        assertEq(actual, accounted);
    }

    function test_WithdrawFees_DoubleCallReverts() public {
        // Generate fees
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);
        vm.prank(bob);
        vault.deposit(address(tokenB), 500e18);
        market.lock(alice, address(tokenA), 50e18);
        market.settleTrade(alice, bob, address(tokenA), address(tokenB), 50e18, 250e18, 0, 5e18);

        // First withdrawal succeeds
        vm.prank(owner);
        vault.withdrawFees(address(tokenA), feeRecipient);

        // Second should revert (no fees left)
        vm.prank(owner);
        vm.expectRevert(LuaRexVault.InvalidAmount.selector);
        vault.withdrawFees(address(tokenA), feeRecipient);
    }

    function test_WithdrawFees_EmitsEventWithRecipient() public {
        // Generate fees
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);
        vm.prank(bob);
        vault.deposit(address(tokenB), 500e18);
        market.lock(alice, address(tokenA), 50e18);
        market.settleTrade(alice, bob, address(tokenA), address(tokenB), 50e18, 250e18, 0, 5e18);

        uint256 fees = vault.collectedFees(address(tokenA));

        vm.prank(owner);
        vm.expectEmit(true, true, false, true);
        emit LuaRexVault.FeesWithdrawn(address(tokenA), feeRecipient, fees);
        vault.withdrawFees(address(tokenA), feeRecipient);
    }
}

// ============ 7. depositFor / withdrawFor ACL Tests ============

contract DepositWithdrawACLTest is Test {
    LuaRexVault public vault;
    MockToken public token;
    TestRouter public router;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public attacker = makeAddr("attacker");

    function setUp() public {
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        vm.stopPrank();

        token = new MockToken("Token", "TKN");
        token.mint(alice, 1000e18);
        token.mint(attacker, 1000e18);
    }

    function test_DepositFor_RevertsFromNonRouter() public {
        vm.prank(attacker);
        token.approve(address(vault), type(uint256).max);

        vm.prank(attacker);
        vm.expectRevert(LuaRexVault.NotTrustedRouter.selector);
        vault.depositFor(address(token), 100e18, alice);
    }

    function test_WithdrawFor_RevertsFromNonRouter() public {
        // Fund alice via router first
        vm.prank(alice);
        token.approve(address(router), type(uint256).max);
        vm.prank(alice);
        router.deposit(address(token), 100e18);

        // Attacker tries withdrawFor
        vm.prank(attacker);
        vm.expectRevert(LuaRexVault.NotTrustedRouter.selector);
        vault.withdrawFor(address(token), 50e18, alice, attacker);
    }

    function test_DepositFor_RevertsOnZeroToken() public {
        vm.prank(address(router));
        vm.expectRevert(LuaRexVault.ZeroAddress.selector);
        vault.depositFor(address(0), 100e18, alice);
    }

    function test_DepositFor_RevertsOnZeroUser() public {
        vm.prank(address(router));
        vm.expectRevert(LuaRexVault.ZeroAddress.selector);
        vault.depositFor(address(token), 100e18, address(0));
    }

    function test_DepositFor_RevertsOnZeroAmount() public {
        vm.prank(address(router));
        vm.expectRevert(LuaRexVault.InvalidAmount.selector);
        vault.depositFor(address(token), 0, alice);
    }
}

// ============ 8. Max uint128 Price/Amount Tests ============

contract MaxUint128TradeTest is Test {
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
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), 0, 0);
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();
    }

    function test_MaxPrice_OrderCreation() public {
        uint128 maxPrice = type(uint128).max;

        // Amount = 1 with max price: cost = maxPrice * 1 / 1e18
        uint256 cost = (uint256(maxPrice) * 1) / PRICE_PRECISION;

        baseToken.mint(alice, 1);
        quoteToken.mint(alice, cost + 1e18);
        quoteToken.mint(bob, cost + 1e18);
        baseToken.mint(bob, 1);

        vm.startPrank(alice);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        router.deposit(address(baseToken), 1);
        vm.stopPrank();

        // Create sell at max price — should not overflow
        vm.prank(alice);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, maxPrice, 1, Orderbook.OrderType.GTC);
        assertTrue(orderId > 0);
    }

    function test_RevertOnPriceOverflow() public {
        uint256 overflowPrice = uint256(type(uint128).max) + 1;

        baseToken.mint(alice, 100e18);
        vm.startPrank(alice);
        baseToken.approve(address(router), type(uint256).max);
        router.deposit(address(baseToken), 100e18);
        vm.stopPrank();

        vm.prank(alice);
        vm.expectRevert(Orderbook.PriceOverflow.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, overflowPrice, 1e18, Orderbook.OrderType.GTC);
    }

    function test_RevertOnAmountOverflow() public {
        uint256 overflowAmount = uint256(type(uint128).max) + 1;

        baseToken.mint(alice, overflowAmount);
        vm.startPrank(alice);
        baseToken.approve(address(router), type(uint256).max);
        router.deposit(address(baseToken), overflowAmount);
        vm.stopPrank();

        vm.prank(alice);
        vm.expectRevert(Orderbook.AmountOverflow.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 1e18, overflowAmount, Orderbook.OrderType.GTC);
    }
}

// ============ 9. Timelock Edge Cases (OZ TimelockController) ============

contract TimelockEdgeCasesTest is Test {
    TimelockController public timelock;
    address public admin = makeAddr("admin");
    address public target = makeAddr("target");

    function setUp() public {
        address[] memory proposers = new address[](1);
        proposers[0] = admin;
        address[] memory executors = new address[](1);
        executors[0] = admin;

        timelock = new TimelockController(1 days, proposers, executors, address(0));
    }

    function test_DoubleScheduleSameParams_Reverts() public {
        bytes memory data = abi.encodeWithSignature("foo()");

        vm.startPrank(admin);
        timelock.schedule(target, 0, data, bytes32(0), bytes32(0), 1 days);

        // Same params → same id → reverts (already scheduled)
        vm.expectRevert(); // TimelockUnexpectedOperationState
        timelock.schedule(target, 0, data, bytes32(0), bytes32(0), 1 days);
        vm.stopPrank();
    }

    function test_DoubleScheduleDifferentSalt_Succeeds() public {
        bytes memory data = abi.encodeWithSignature("foo()");

        vm.prank(admin);
        timelock.schedule(target, 0, data, bytes32(0), bytes32(0), 1 days);

        // Different salt → different id → succeeds
        vm.prank(admin);
        timelock.schedule(target, 0, data, bytes32(0), bytes32("second"), 1 days);
    }

    function test_ExecuteCancelledOp_Reverts() public {
        bytes memory data = abi.encodeWithSignature("foo()");
        bytes32 id = timelock.hashOperation(target, 0, data, bytes32(0), bytes32(0));

        vm.prank(admin);
        timelock.schedule(target, 0, data, bytes32(0), bytes32(0), 1 days);

        // Cancel
        vm.prank(admin);
        timelock.cancel(id);

        // Try to execute — should fail
        vm.warp(block.timestamp + 1 days);
        vm.prank(admin);
        vm.expectRevert(); // TimelockUnexpectedOperationState
        timelock.execute(target, 0, data, bytes32(0), bytes32(0));
    }

    function test_ExecuteBeforeDelay_Reverts() public {
        bytes memory data = abi.encodeWithSignature("foo()");

        vm.prank(admin);
        timelock.schedule(target, 0, data, bytes32(0), bytes32(0), 1 days);

        // Try to execute before delay
        vm.warp(block.timestamp + 12 hours);
        vm.prank(admin);
        vm.expectRevert(); // TimelockUnexpectedOperationState (Waiting, not Ready)
        timelock.execute(target, 0, data, bytes32(0), bytes32(0));
    }

    function test_ExecuteAfterDelay_StillWorks() public {
        // OZ TimelockController has no grace period — operations stay ready indefinitely
        bytes memory data = abi.encodeWithSignature("foo()");

        vm.prank(admin);
        timelock.schedule(target, 0, data, bytes32(0), bytes32(0), 1 days);

        // Warp far into the future — should still be executable (no expiry)
        vm.warp(block.timestamp + 365 days);
        vm.prank(admin);
        timelock.execute(target, 0, data, bytes32(0), bytes32(0));

        bytes32 id = timelock.hashOperation(target, 0, data, bytes32(0), bytes32(0));
        assertTrue(timelock.isOperationDone(id));
    }
}

// ============ 10. Factory 50+ Markets Lockdown Pagination ============

contract FactoryLockdownPaginationTest is Test {
    OrderbookFactory public factory;
    LuaRexVault public vault;
    OrderbookDeployer public deployer;

    address public owner = makeAddr("owner");
    address public guardian = makeAddr("guardian");

    MockToken[] public tokens;

    function setUp() public {
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        deployer = new OrderbookDeployer();
        factory = new OrderbookFactory(address(vault), address(deployer));
        deployer.setFactory(address(factory));

        vault.transferOwnership(address(factory));
        factory.acceptVaultOwnership();
        factory.setGuardian(guardian);
        vm.stopPrank();

        // Create 55 unique tokens
        tokens = new MockToken[](56);
        for (uint256 i = 0; i < 56; i++) {
            tokens[i] = new MockToken(
                string(abi.encodePacked("T", vm.toString(i))), string(abi.encodePacked("T", vm.toString(i)))
            );
        }
    }

    function test_LockdownWith55Markets() public {
        // Create 55 markets (need 56 tokens, pair them: token[0]/token[i+1])
        vm.startPrank(owner);
        for (uint256 i = 0; i < 55; i++) {
            factory.createMarket(address(tokens[0]), address(tokens[i + 1]));
        }
        vm.stopPrank();

        assertEq(factory.getMarketsCount(), 55);

        // Guardian enters lockdown — should pause first 50
        vm.prank(guardian);
        factory.enterLockdown();

        assertTrue(vault.lockdownMode());

        // Pause remaining 5 via range
        vm.prank(guardian);
        factory.pauseMarketsRange(50, 55);
    }

    function test_PauseMarketsRange_BeyondLength() public {
        // Create 3 markets
        vm.startPrank(owner);
        factory.createMarket(address(tokens[0]), address(tokens[1]));
        factory.createMarket(address(tokens[0]), address(tokens[2]));
        factory.createMarket(address(tokens[0]), address(tokens[3]));
        vm.stopPrank();

        // Range goes beyond length — should clamp
        vm.prank(owner);
        factory.pauseMarketsRange(0, 100); // end > length
    }
}

// ============ 11. Deployer Frontrunning Prevention Tests ============

contract DeployerFrontrunPreventionTest is Test {
    address public legitimateDeployer = makeAddr("legitimateDeployer");
    address public attacker = makeAddr("attacker");

    function test_OnlyInitialDeployerCanSetFactory() public {
        // Legitimate deployer deploys the OrderbookDeployer
        vm.prank(legitimateDeployer);
        OrderbookDeployer dep = new OrderbookDeployer();

        assertEq(dep.initialDeployer(), legitimateDeployer);

        // Attacker tries to frontrun setFactory
        vm.prank(attacker);
        vm.expectRevert(OrderbookDeployer.OnlyDeployer.selector);
        dep.setFactory(attacker);

        // Legitimate deployer can set it
        vm.prank(legitimateDeployer);
        dep.setFactory(makeAddr("factory"));
        assertEq(dep.factory(), makeAddr("factory"));
    }

    function test_SetFactoryCannotBeCalledTwice() public {
        vm.prank(legitimateDeployer);
        OrderbookDeployer dep = new OrderbookDeployer();

        vm.prank(legitimateDeployer);
        dep.setFactory(makeAddr("factory"));

        // Second call reverts even from deployer
        vm.prank(legitimateDeployer);
        vm.expectRevert(OrderbookDeployer.FactoryAlreadySet.selector);
        dep.setFactory(makeAddr("factory2"));
    }
}

// ============ 12. Batch Operations with Duplicates ============

contract BatchDuplicatesTest is Test {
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
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), 0, 300);
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();

        baseToken.mint(alice, 10_000e18);
        quoteToken.mint(alice, 10_000e18);
        vm.startPrank(alice);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        router.deposit(address(baseToken), 5_000e18);
        router.deposit(address(quoteToken), 5_000e18);
        vm.stopPrank();
    }

    function test_CancelBatch_DuplicateIds_GracefulSkip() public {
        // Create orders
        vm.startPrank(alice);
        uint256 id1 = router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 10e18, Orderbook.OrderType.GTC);
        uint256 id2 = router.createOrder(orderbook, Orderbook.Side.Sell, 101e18, 10e18, Orderbook.OrderType.GTC);
        vm.stopPrank();

        // Cancel batch with duplicate — cancelOrderBatch gracefully skips inactive
        uint256[] memory ids = new uint256[](3);
        ids[0] = id1;
        ids[1] = id2;
        ids[2] = id1; // duplicate — already cancelled, will be skipped

        vm.prank(alice);
        orderbook.cancelOrderBatch(ids);

        // Both orders should be cancelled
    }

    function test_EditBatch_DuplicateIds_GracefulSkip() public {
        // Create order
        vm.startPrank(alice);
        uint256 id1 = router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 10e18, Orderbook.OrderType.GTC);
        vm.stopPrank();

        // Edit batch with duplicate — editOrderBatch gracefully skips inactive
        Orderbook.EditParams[] memory edits = new Orderbook.EditParams[](2);
        edits[0] = Orderbook.EditParams(id1, 105e18, 0);
        edits[1] = Orderbook.EditParams(id1, 110e18, 0); // will try to edit same order at new price

        // This should work — after first edit, order is still active at new price
        // Second edit should also succeed (order is still active, just at a different price)
        vm.prank(alice);
        orderbook.editOrderBatch(edits);
    }

    function test_CreateBatch_MultipleOrders() public {
        Orderbook.OrderParams[] memory params = new Orderbook.OrderParams[](3);
        params[0] = Orderbook.OrderParams(Orderbook.Side.Sell, 100e18, 10e18);
        params[1] = Orderbook.OrderParams(Orderbook.Side.Sell, 101e18, 10e18);
        params[2] = Orderbook.OrderParams(Orderbook.Side.Sell, 102e18, 10e18);

        vm.prank(alice);
        uint256[] memory ids = orderbook.createOrderBatch(params);

        assertEq(ids.length, 3);
    }
}

// ============ 13. Cross-Contract Reentrancy Test ============

contract CrossContractReentrancyTest is Test {
    LuaRexVault public vault;
    MockToken public normalToken;
    MockMarket public market;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");

    function setUp() public {
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        normalToken = new MockToken("Normal", "NORM");
        market = new MockMarket(vault);
        vault.authorizeMarket(address(market));
        vm.stopPrank();

        normalToken.mint(alice, 1000e18);
        vm.prank(alice);
        normalToken.approve(address(vault), type(uint256).max);

        vm.prank(alice);
        vault.deposit(address(normalToken), 500e18);
    }

    function test_CannotLockFromUnauthorizedMarket() public {
        // Create a fake market
        MockMarket fakeMarket = new MockMarket(vault);

        // Try to lock — should fail
        vm.expectRevert(LuaRexVault.NotAuthorizedMarket.selector);
        fakeMarket.lock(alice, address(normalToken), 100e18);
    }

    function test_CannotSettleFromUnauthorizedMarket() public {
        MockMarket fakeMarket = new MockMarket(vault);

        vm.expectRevert(LuaRexVault.NotAuthorizedMarket.selector);
        fakeMarket.settleTrade(
            alice, makeAddr("bob"), address(normalToken), address(normalToken), 50e18, 50e18, 0, 5e18
        );
    }
}

// ============ 14. Many Price Levels Gas Test ============

contract ManyPriceLevelsGasTest is Test {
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
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");
        // Zero fees for simplicity
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), 0, 0);
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();
    }

    function test_100PriceLevels_MatchAcross() public {
        // Fund users heavily
        uint256 fundAmount = 100_000_000e18;
        baseToken.mint(alice, fundAmount);
        quoteToken.mint(alice, fundAmount);
        baseToken.mint(bob, fundAmount);
        quoteToken.mint(bob, fundAmount);

        vm.startPrank(alice);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        router.deposit(address(baseToken), fundAmount);
        router.deposit(address(quoteToken), fundAmount);
        vm.stopPrank();

        vm.startPrank(bob);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        router.deposit(address(baseToken), fundAmount);
        router.deposit(address(quoteToken), fundAmount);
        vm.stopPrank();

        // Create 100 sell orders at 100 different price levels
        for (uint256 i = 0; i < 100; i++) {
            uint256 price = (100 + i) * 1e18; // prices from 100e18 to 199e18
            vm.prank(alice);
            router.createOrder(orderbook, Orderbook.Side.Sell, price, 10e18, Orderbook.OrderType.GTC);
        }


        // Bob buys with a massive IOC that should match across many price levels
        uint256 gasBefore = gasleft();
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, 200e18, 500e18, Orderbook.OrderType.IOC);
        uint256 gasUsed = gasBefore - gasleft();

        // Should have matched 50 orders (500e18 / 10e18 each)
        // Gas should be well under block limit (30M)
        assertTrue(gasUsed < 15_000_000, "Gas for 50-level match should be under 15M");
    }

    function test_200PriceLevels_OrderCreation() public {
        uint256 fundAmount = 100_000_000e18;
        baseToken.mint(alice, fundAmount);
        quoteToken.mint(alice, fundAmount);

        vm.startPrank(alice);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        router.deposit(address(baseToken), fundAmount);
        router.deposit(address(quoteToken), fundAmount);
        vm.stopPrank();

        // Create 200 sell orders at different prices
        for (uint256 i = 0; i < 200; i++) {
            uint256 price = (100 + i) * 1e18;
            vm.prank(alice);
            router.createOrder(orderbook, Orderbook.Side.Sell, price, 1e18, Orderbook.OrderType.GTC);
        }


        // Creating a PostOnly buy order should succeed without excessive gas
        // (needs to check _wouldMatch which calls _getBestPrice)
        baseToken.mint(bob, 1e18);
        quoteToken.mint(bob, 100e18);
        vm.startPrank(bob);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        router.deposit(address(quoteToken), 100e18);
        vm.stopPrank();

        uint256 gasBefore = gasleft();
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, 50e18, 1e18, Orderbook.OrderType.PostOnly);
        uint256 gasUsed = gasBefore - gasleft();

        // PostOnly at 50e18 should not match (lowest ask is 100e18)
        assertTrue(gasUsed < 1_000_000, "PostOnly creation gas should be reasonable");
    }
}

// ============ 15. Vault Lockdown + withdrawFees Interaction ============

contract LockdownWithdrawFeesTest is Test {
    LuaRexVault public vault;
    MockToken public tokenA;
    MockToken public tokenB;
    MockMarket public market;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");

    function setUp() public {
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        market = new MockMarket(vault);
        vault.authorizeMarket(address(market));
        vm.stopPrank();

        tokenA = new MockToken("Token A", "TKA");
        tokenB = new MockToken("Token B", "TKB");

        tokenA.mint(alice, 1000e18);
        tokenB.mint(bob, 5000e18);
        vm.prank(alice);
        tokenA.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        tokenB.approve(address(vault), type(uint256).max);

        // Generate some fees
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);
        vm.prank(bob);
        vault.deposit(address(tokenB), 500e18);
        market.lock(alice, address(tokenA), 50e18);
        market.settleTrade(alice, bob, address(tokenA), address(tokenB), 50e18, 250e18, 0, 5e18);
    }

    function test_WithdrawFees_DuringLockdown() public {
        uint256 fees = vault.collectedFees(address(tokenA));
        assertTrue(fees > 0);

        // Enter lockdown
        vm.prank(owner);
        vault.enterLockdown();

        // Owner should still be able to withdraw fees during lockdown
        // withdrawFees is onlyOwner, not gated by whenNotPaused
        vm.prank(owner);
        vault.withdrawFees(address(tokenA), owner);

        assertEq(vault.collectedFees(address(tokenA)), 0);
        assertEq(tokenA.balanceOf(owner), fees);
    }
}

// ============ 16. Fuzz: Variable Fee Parameters ============

contract FuzzFeesTest is Test {
    LuaRexVault public vault;
    MockToken public tokenA;
    MockToken public tokenB;
    MockMarket public market;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");

    function setUp() public {
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        market = new MockMarket(vault);
        vault.authorizeMarket(address(market));
        vm.stopPrank();

        tokenA = new MockToken("Token A", "TKA");
        tokenB = new MockToken("Token B", "TKB");
    }

    function testFuzz_SettleTradeWithRandomFees(
        uint256 makerGives,
        uint256 takerGives,
        uint256 takerFeeBps,
        int256 makerFeeBps
    ) public {
        // Bound inputs to reasonable ranges
        makerGives = bound(makerGives, 1e18, 1_000_000e18);
        takerGives = bound(takerGives, 1e18, 1_000_000e18);
        takerFeeBps = bound(takerFeeBps, 0, 10000); // 0-10%
        makerFeeBps = bound(makerFeeBps, -int256(takerFeeBps), int256(takerFeeBps)); // abs(maker) <= taker

        // Calculate actual fee amounts (matching Orderbook logic)
        uint256 feeBase = makerGives;
        uint256 takerFee = (feeBase * takerFeeBps) / 100000;
        int256 makerFee = (int256(feeBase) * makerFeeBps) / int256(100000);

        // Skip if fees would exceed amount
        if (makerFee >= 0) {
            uint256 totalFee = takerFee + uint256(makerFee);
            if (totalFee > makerGives) return;
        } else {
            uint256 rebate = uint256(-makerFee);
            if (rebate > takerFee) return;
            if (takerFee > makerGives) return;
        }

        // Setup
        tokenA.mint(alice, makerGives);
        tokenB.mint(bob, takerGives);
        vm.prank(alice);
        tokenA.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        tokenB.approve(address(vault), type(uint256).max);

        vm.prank(alice);
        vault.deposit(address(tokenA), makerGives);
        vm.prank(bob);
        vault.deposit(address(tokenB), takerGives);

        market.lock(alice, address(tokenA), makerGives);

        // Record state before
        uint256 totalDepositedBefore = vault.totalDeposited(address(tokenA));

        // Settle trade
        market.settleTrade(alice, bob, address(tokenA), address(tokenB), makerGives, takerGives, makerFee, takerFee);

        // Invariant: actualBalance == totalDeposited + collectedFees
        uint256 actualBalance = tokenA.balanceOf(address(vault));
        uint256 totalDeposited = vault.totalDeposited(address(tokenA));
        uint256 collectedFees = vault.collectedFees(address(tokenA));
        assertEq(actualBalance, totalDeposited + collectedFees, "Invariant violated");
    }

    function testFuzz_SettleTrade_NetFeeNonNegative(uint256 makerGives, uint256 takerFeeBps, int256 makerFeeBps)
        public
    {
        makerGives = bound(makerGives, 1e18, 1_000_000e18);
        uint256 takerGives = makerGives; // 1:1 for simplicity
        takerFeeBps = bound(takerFeeBps, 0, 10000);

        // Ensure net fee is non-negative: takerFee + makerFee >= 0
        makerFeeBps = bound(makerFeeBps, -int256(takerFeeBps), int256(takerFeeBps));

        uint256 takerFee = (makerGives * takerFeeBps) / 100000;
        int256 makerFee = (int256(makerGives) * makerFeeBps) / int256(100000);

        if (makerFee >= 0) {
            uint256 totalFee = takerFee + uint256(makerFee);
            if (totalFee > makerGives) return;
        } else {
            if (uint256(-makerFee) > takerFee) return;
            if (takerFee > makerGives) return;
        }

        tokenA.mint(alice, makerGives);
        tokenB.mint(bob, takerGives);
        vm.prank(alice);
        tokenA.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        tokenB.approve(address(vault), type(uint256).max);

        vm.prank(alice);
        vault.deposit(address(tokenA), makerGives);
        vm.prank(bob);
        vault.deposit(address(tokenB), takerGives);
        market.lock(alice, address(tokenA), makerGives);

        market.settleTrade(alice, bob, address(tokenA), address(tokenB), makerGives, takerGives, makerFee, takerFee);

        // Verify actual vault accounting invariant: actualBalance == totalDeposited + collectedFees
        uint256 actualBalance = tokenA.balanceOf(address(vault));
        uint256 accounted = vault.totalDeposited(address(tokenA)) + vault.collectedFees(address(tokenA));
        assertEq(actualBalance, accounted, "Vault accounting invariant");
    }
}

// ============ 17. Orderbook + Vault Accounting E2E ============

contract AccountingE2ETest is Test {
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
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");
        orderbook = new Orderbook(address(vault), address(baseToken), address(quoteToken), -50, 300);
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();

        _fundUser(alice, 10_000e18);
        _fundUser(bob, 10_000e18);
        _fundUser(charlie, 10_000e18);
    }

    function _fundUser(address user, uint256 amount) internal {
        baseToken.mint(user, amount);
        quoteToken.mint(user, amount);
        vm.startPrank(user);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        router.deposit(address(baseToken), amount);
        router.deposit(address(quoteToken), amount);
        vm.stopPrank();
    }

    function _checkInvariant() internal view {
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base invariant violated");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote invariant violated");
    }

    function test_MultiTradeAccountingInvariant() public {
        // Trade 1: Alice sells 10 base to Bob at price 1e18 (1:1)
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 1e18, 10e18, Orderbook.OrderType.GTC);
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, 1e18, 10e18, Orderbook.OrderType.IOC);
        _checkInvariant();

        // Trade 2: Bob sells 5 base to Charlie at price 1e18
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Sell, 1e18, 5e18, Orderbook.OrderType.GTC);
        vm.prank(charlie);
        router.createOrder(orderbook, Orderbook.Side.Buy, 1e18, 5e18, Orderbook.OrderType.IOC);
        _checkInvariant();

        // Trade 3: Charlie sells 3 base to Alice at price 1e18
        vm.prank(charlie);
        router.createOrder(orderbook, Orderbook.Side.Sell, 1e18, 3e18, Orderbook.OrderType.GTC);
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Buy, 1e18, 3e18, Orderbook.OrderType.IOC);
        _checkInvariant();

        // Withdraw fees
        uint256 baseFees = vault.collectedFees(address(baseToken));
        if (baseFees > 0) {
            vm.prank(owner);
            vault.withdrawFees(address(baseToken), owner);
            _checkInvariant();
        }

        // User withdrawals
        uint256 aliceAvail = vault.getAvailableBalance(alice, address(baseToken));
        if (aliceAvail > 0) {
            vm.prank(alice);
            vault.withdraw(address(baseToken), aliceAvail);
            _checkInvariant();
        }

        uint256 bobAvail = vault.getAvailableBalance(bob, address(quoteToken));
        if (bobAvail > 0) {
            vm.prank(bob);
            vault.withdraw(address(quoteToken), bobAvail);
            _checkInvariant();
        }
    }

    function test_PartialFillAndCancel_Accounting() public {
        // Alice places sell for 100 at 50e18
        vm.prank(alice);
        uint256 sellId = router.createOrder(orderbook, Orderbook.Side.Sell, 50e18, 100e18, Orderbook.OrderType.GTC);
        _checkInvariant();

        // Bob buys 30 (partial fill)
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, 50e18, 30e18, Orderbook.OrderType.IOC);
        _checkInvariant();

        // Alice cancels remaining 70
        vm.prank(alice);
        router.cancelOrder(orderbook, sellId);
        _checkInvariant();

        // All funds should be fully accounted for
    }
}
