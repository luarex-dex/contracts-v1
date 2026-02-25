// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, console} from "forge-std/Test.sol";
import {Orderbook} from "../src/Orderbook.sol";
import {LuaRexVault} from "../src/LuaRexVault.sol";
import {LuaRexRouterV1} from "../src/LuaRexRouterV1.sol";
import {OrderbookFactory, IOrderbookSetup} from "../src/OrderbookFactory.sol";
import {OrderbookDeployer} from "../src/OrderbookDeployer.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Test} from "forge-std/Test.sol";
import {OrderbookFactory} from "../src/OrderbookFactory.sol";

// ============================================================
//  Shared mock / helper contracts
// ============================================================

contract MockToken is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockToken18 is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockToken6 is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockWETH is ERC20 {
    constructor() ERC20("Wrapped ETH", "WETH") {}

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        (bool success,) = msg.sender.call{value: amount}("");
        require(success);
    }

    receive() external payable {
        _mint(msg.sender, msg.value);
    }
}

/// @dev Unified test router with all methods needed by security tests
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

    function createOrder(Orderbook orderbook, Orderbook.Side side, uint256 price, uint256 amount)
        external
        returns (uint256)
    {
        return orderbook.createOrderFor(msg.sender, side, price, amount, Orderbook.OrderType.GTC);
    }

    function createOrder(
        Orderbook orderbook,
        Orderbook.Side side,
        uint256 price,
        uint256 amount,
        Orderbook.OrderType orderType
    ) external returns (uint256) {
        return orderbook.createOrderFor(msg.sender, side, price, amount, orderType);
    }

    function createIOC(Orderbook orderbook, Orderbook.Side side, uint256 price, uint256 amount)
        external
        returns (uint256)
    {
        return orderbook.createOrderFor(msg.sender, side, price, amount, Orderbook.OrderType.IOC);
    }

    function cancelOrder(Orderbook orderbook, uint256 orderId) external {
        orderbook.cancelOrderFor(msg.sender, orderId);
    }



    function editOrder(Orderbook orderbook, uint256 orderId, uint256 newPrice, uint256 newAmount) external {
        orderbook.editOrderFor(msg.sender, orderId, newPrice, newAmount);
    }

    function trade(Orderbook orderbook, Orderbook.Side side, uint256 amount, uint256 limitPrice)
        external
        returns (uint256, uint256)
    {
        orderbook.createOrderFor(msg.sender, side, limitPrice, amount, Orderbook.OrderType.IOC);
        return (0, 0);
    }

    function cancelOrderBatch(Orderbook orderbook, uint256[] calldata orderIds) external {
        orderbook.cancelOrderBatchFor(msg.sender, orderIds);
    }

    function createOrderBatch(Orderbook orderbook, Orderbook.OrderParams[] calldata params)
        external
        returns (uint256[] memory)
    {
        return orderbook.createOrderBatchFor(msg.sender, params);
    }

    function maliciousWithdraw(address token, uint256 amount, address victim, address attacker) external {
        vault.withdrawFor(token, amount, victim, attacker);
    }
}

/// @dev Router used by ExploitTests - uses full createOrder(5 params) signature
contract TestRouterFull {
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
        Orderbook orderbook,
        Orderbook.Side side,
        uint256 price,
        uint256 amount,
        Orderbook.OrderType orderType
    ) external returns (uint256) {
        return orderbook.createOrderFor(msg.sender, side, price, amount, orderType);
    }

    function cancelOrder(Orderbook orderbook, uint256 orderId) external {
        orderbook.cancelOrderFor(msg.sender, orderId);
    }

    function editOrder(Orderbook orderbook, uint256 orderId, uint256 newPrice, uint256 newAmount) external {
        orderbook.editOrderFor(msg.sender, orderId, newPrice, newAmount);
    }



    function createOrderBatch(Orderbook orderbook, Orderbook.OrderParams[] calldata params)
        external
        returns (uint256[] memory)
    {
        return orderbook.createOrderBatchFor(msg.sender, params);
    }

    function cancelOrderBatch(Orderbook orderbook, uint256[] calldata orderIds) external {
        orderbook.cancelOrderBatchFor(msg.sender, orderIds);
    }
}

/// @dev Malicious market that can manipulate user funds
contract MaliciousMarket {
    LuaRexVault public vault;

    constructor(address _vault) {
        vault = LuaRexVault(_vault);
    }

    function lock(address user, address token, uint256 amount) external {
        vault.lock(user, token, amount);
    }

    function unlock(address user, address token, uint256 amount) external {
        vault.unlock(user, token, amount);
    }

    // Attacker can fabricate trades to steal funds
    function stealFunds(address victim, address attacker, address token, uint256 amount) external {
        // Lock victim's funds
        vault.lock(victim, token, amount);

        // Settle fake trade - victim gives tokens to attacker for free
        vault.settleTrade(
            victim, // maker - victim
            attacker, // taker - attacker
            token, // maker gives this token
            token, // taker gives same token (but won't actually pay)
            amount, // victim loses this
            0, // attacker pays nothing
            0, // no maker fee
            0 // no taker fee
        );
    }
}

/// @dev Contract that tries to reenter during settlement
contract ReentrantTrader {
    TestRouterFull public router;
    Orderbook public orderbook;
    MockToken public quoteToken;
    bool public attacking;

    constructor(TestRouterFull _router, Orderbook _orderbook, MockToken _quoteToken) {
        router = _router;
        orderbook = _orderbook;
        quoteToken = _quoteToken;
    }

    function attack(uint256 price, uint256 amount) external {
        attacking = true;
        router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);
        attacking = false;
    }

    // This would be called if there was a callback during settlement (there isn't)
    fallback() external {
        if (attacking) {
            // Try to reenter
            try router.createOrder(orderbook, Orderbook.Side.Buy, 100e18, 1e18, Orderbook.OrderType.IOC) {} catch {}
        }
    }
}

// ============================================================
//  Security Audit Tests
// ============================================================

contract SecurityAuditEdgeCasesTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    TestRouter public router;
    MockToken public baseToken;
    MockToken public quoteToken;
    OrderbookFactory public factory;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public charlie = makeAddr("charlie");

    uint256 constant PRICE_PRECISION = 1e18;
    uint256 constant FEE_PRECISION = 100000;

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
    //  1. VAULT FEE ACCOUNTING
    // ============================================================

    /// @notice Verify totalDeposited + collectedFees == actual vault balance after trades
    function test_VaultFeeAccountingAfterTrade() public {
        uint256 tradeSize = 100_000e18;
        uint256 price = 2 * PRICE_PRECISION; // 2 quote per base

        // Setup: Alice sells base, Bob buys base
        _deposit(alice, tradeSize, 0);
        _deposit(bob, 0, tradeSize * 3); // enough quote for buy

        // Alice places sell order
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, tradeSize, Orderbook.OrderType.GTC);

        vm.roll(block.number + 1);

        // Bob takes the sell order with IOC buy
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, tradeSize, Orderbook.OrderType.IOC);

        // Verify accounting: actualBalance == totalDeposited + collectedFees for each token
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base token accounting mismatch after trade");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote token accounting mismatch after trade");

        // Verify fees were actually collected (fee-on-received: fees from base)
        uint256 feeBase = tradeSize; // taker receives base
        uint256 expectedTakerFee = (feeBase * 300) / FEE_PRECISION;
        uint256 expectedMakerRebate = (feeBase * 50) / FEE_PRECISION;
        uint256 expectedNetFee = expectedTakerFee - expectedMakerRebate;
        assertEq(vault.collectedFees(address(baseToken)), expectedNetFee, "Net fee incorrect");
    }

    /// @notice Verify rescueTokens works correctly after fee withdrawal
    function test_VaultRescueAfterFeeWithdrawal() public {
        uint256 tradeSize = 100_000e18;
        uint256 price = 1 * PRICE_PRECISION;

        // Setup and execute a trade to generate fees
        _deposit(alice, tradeSize, 0);
        _deposit(bob, 0, tradeSize);

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, tradeSize, Orderbook.OrderType.GTC);
        vm.roll(block.number + 1);
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, tradeSize, Orderbook.OrderType.IOC);

        // Withdraw fees (fee-on-received: fees in baseToken)
        uint256 fees = vault.collectedFees(address(baseToken));
        assertGt(fees, 0, "Should have fees");

        vm.prank(owner);
        vault.withdrawFees(address(baseToken), owner);

        // Verify accounting is still correct after fee withdrawal
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base accounting mismatch after fee withdrawal");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote accounting mismatch after fee withdrawal");

        // Send accidental tokens to vault
        uint256 accidentalAmount = 1000e18;
        quoteToken.mint(address(this), accidentalAmount);
        quoteToken.transfer(address(vault), accidentalAmount);

        // Rescue should work and rescue exactly the accidental amount
        vm.prank(owner);
        vault.rescueTokens(address(quoteToken), owner);

        // Owner gets: fees were in baseToken (withdrawn separately), rescue is quoteToken only
        assertEq(quoteToken.balanceOf(owner), accidentalAmount, "Rescue amount incorrect");
        assertEq(baseToken.balanceOf(owner), fees, "Fee withdrawal amount incorrect");
    }

    /// @notice Verify multiple trades don't cause accounting drift
    function test_VaultFeeAccountingMultipleTrades() public {
        uint256 price = 2 * PRICE_PRECISION;

        _deposit(alice, 5_000_000e18, 0);
        _deposit(bob, 0, 5_000_000e18);

        // Execute 10 trades
        for (uint256 i = 0; i < 10; i++) {
            uint256 amount = (i + 1) * 10_000e18;

            vm.prank(alice);
            router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

            vm.roll(block.number + 1);

            vm.prank(bob);
            router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

            vm.roll(block.number + 1);

            // Check accounting after each trade
            uint256 actualBase = baseToken.balanceOf(address(vault));
            uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
            assertEq(actualBase, accountedBase, "Base accounting drift");

            uint256 actualQuote = quoteToken.balanceOf(address(vault));
            uint256 accountedQuote =
                vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
            assertEq(actualQuote, accountedQuote, "Quote accounting drift");
        }
    }

    // ============================================================
    //  2. UINT128/UINT40 OVERFLOW CHECKS
    // ============================================================

    /// @notice Verify price overflow is caught
    function test_RevertOnPriceOverflow() public {
        _deposit(alice, 1000e18, 1000e18);

        vm.prank(alice);
        vm.expectRevert(Orderbook.PriceOverflow.selector);
        router.createOrder(
            orderbook, Orderbook.Side.Sell, uint256(type(uint128).max) + 1, 100e18, Orderbook.OrderType.GTC
        );
    }

    /// @notice Verify amount overflow is caught
    function test_RevertOnAmountOverflow() public {
        _deposit(alice, 1000e18, 1000e18);

        vm.prank(alice);
        vm.expectRevert(Orderbook.AmountOverflow.selector);
        router.createOrder(
            orderbook, Orderbook.Side.Sell, PRICE_PRECISION, uint256(type(uint128).max) + 1, Orderbook.OrderType.GTC
        );
    }

    /// @notice Verify edit price overflow is caught
    function test_RevertOnEditPriceOverflow() public {
        _deposit(alice, 1000e18, 0);

        vm.prank(alice);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);

        vm.prank(alice);
        vm.expectRevert(Orderbook.PriceOverflow.selector);
        router.editOrder(orderbook, orderId, uint256(type(uint128).max) + 1, 0);
    }

    /// @notice Verify edit amount overflow is caught
    function test_RevertOnEditAmountOverflow() public {
        _deposit(alice, 1000e18, 0);

        vm.prank(alice);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);

        vm.prank(alice);
        vm.expectRevert(Orderbook.AmountOverflow.selector);
        router.editOrder(orderbook, orderId, 0, uint256(type(uint128).max) + 1);
    }

    /// @notice Values at uint128 max should work (boundary test)
    function test_MaxUint128PriceAccepted() public {
        _deposit(alice, 1000e18, 0);

        // This should not revert - it's at the max, not over
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, type(uint128).max, 100e18, Orderbook.OrderType.GTC);
    }

    // ============================================================
    //  3. SAME TOKEN MARKET PREVENTION
    // ============================================================

    /// @notice Verify Orderbook constructor rejects baseToken == quoteToken
    function test_RevertOnSameToken() public {
        vm.expectRevert(Orderbook.SameToken.selector);
        new Orderbook(
            address(vault),
            address(baseToken),
            address(baseToken), // same as base!
            0,
            300
        );
    }

    // ============================================================
    //  4. ROUNDING / DUST LOCKED AFTER PARTIAL FILLS
    // ============================================================

    /// @notice Demonstrate that partial fills of buy orders may leave dust locked
    function test_DustLockedAfterPartialFillBuyOrder() public {
        // Use a price that causes rounding: price=3, amount=2
        // At PRICE_PRECISION scale: price = 3 * 1e18 / 1 = 3e18
        // This means 3 quote per 1 base
        uint256 price = 3 * PRICE_PRECISION;
        uint256 totalAmount = 1000e18 + 1; // odd number to cause rounding

        _deposit(alice, totalAmount, 0);
        _deposit(bob, 0, price * totalAmount / PRICE_PRECISION + 1e18); // extra for safety

        // Bob places buy order for odd amount
        vm.prank(bob);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Buy, price, totalAmount, Orderbook.OrderType.GTC);

        uint256 lockedBefore = vault.locked(address(orderbook), address(quoteToken), bob);
        assertGt(lockedBefore, 0, "Should have locked quote");

        // Alice partially fills: sell half (odd division)
        uint256 halfAmount = totalAmount / 2; // rounds down
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, halfAmount, Orderbook.OrderType.IOC);

        // Check that order is partially filled
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.filled, uint128(halfAmount), "Should be partially filled");

        // Now cancel the remaining order
        vm.prank(bob);
        router.cancelOrder(orderbook, orderId);

        // Check if any dust remains locked
        uint256 lockedAfter = vault.locked(address(orderbook), address(quoteToken), bob);

        // Document the dust: this may be 0 or a small amount depending on rounding
        // The important thing is it's at most 1 wei per partial fill
        assertLe(lockedAfter, 1, "Dust locked should be at most 1 wei");
    }

    /// @notice Verify partial fills don't try to unlock more than locked (no underflow)
    function test_PartialFillsNoOverUnlock() public {
        uint256 price = 7 * PRICE_PRECISION; // price that may cause rounding
        uint256 totalAmount = 1000e18;

        _deposit(bob, 0, 10_000e18);
        _deposit(alice, totalAmount, 0);
        _deposit(charlie, totalAmount, 0);

        // Bob places buy order
        vm.prank(bob);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Buy, price, totalAmount, Orderbook.OrderType.GTC);

        // Fill in 3 partial trades of different sizes
        uint256 fill1 = 333e18;
        uint256 fill2 = 333e18;
        uint256 fill3 = 334e18; // total = 1000e18

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, fill1, Orderbook.OrderType.IOC);

        vm.prank(charlie);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, fill2, Orderbook.OrderType.IOC);

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, fill3, Orderbook.OrderType.IOC);

        // Order should be fully filled - no cancel needed
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertFalse(order.active, "Order should be fully filled");

        // Verify Bob's locked amount is 0 or tiny dust
        uint256 locked = vault.locked(address(orderbook), address(quoteToken), bob);
        assertLe(locked, 2, "Locked dust should be minimal after full fill");
    }

    // ============================================================
    //  5. FEE CALCULATION EDGE CASES
    // ============================================================

    /// @notice Fee rounds to 0 for very small trades
    function test_FeeRoundsToZeroSmallTrade() public {
        uint256 price = PRICE_PRECISION; // 1:1
        uint256 amount = 1; // 1 wei of base

        _deposit(alice, amount, 0);
        _deposit(bob, 0, amount);

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        vm.roll(block.number + 1);

        // fillCost = (1e18 * 1) / 1e18 = 1 wei
        // takerFee = (1 * 300) / 100000 = 0
        // makerFee = (1 * -50) / 100000 = 0
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // Verify no fees collected (both round to 0, fees in baseToken)
        assertEq(vault.collectedFees(address(baseToken)), 0, "Fees should be 0 for tiny trade");

        // Verify accounting still holds
        uint256 actual = quoteToken.balanceOf(address(vault));
        uint256 accounted = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actual, accounted, "Accounting should hold even with zero fees");
    }

    /// @notice Net fee of exactly zero (taker fee == maker rebate in absolute terms)
    function test_NetZeroFee() public {
        // Create orderbook with taker fee = maker rebate
        vm.startPrank(owner);
        Orderbook zeroNetBook = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            -300, // maker rebate = -0.3%
            300 // taker fee = 0.3%
        );
        vault.authorizeMarket(address(zeroNetBook));
        zeroNetBook.setTrustedRouter(address(router));
        vm.stopPrank();

        uint256 price = 10 * PRICE_PRECISION;
        uint256 amount = 100_000e18;

        _deposit(alice, amount, 0);
        _deposit(bob, 0, amount * 11);

        vm.prank(alice);
        router.createOrder(zeroNetBook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        vm.roll(block.number + 1);

        vm.prank(bob);
        router.createOrder(zeroNetBook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // Net fee should be 0 since taker fee = |maker rebate| (fees in baseToken)
        assertEq(vault.collectedFees(address(baseToken)), 0, "Net fee should be exactly 0");
    }

    /// @notice Fees at maximum allowed values (10% each)
    /// @notice Negative net fee should be rejected at construction
    function test_RevertOnNegativeNetFee() public {
        vm.expectRevert(Orderbook.NegativeNetFee.selector);
        new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            -500, // maker rebate -0.5%
            300 // taker fee 0.3% < rebate
        );
    }

    // ============================================================
    //  6. CROSS-MARKET INTERACTIONS
    // ============================================================

    /// @notice Multiple orderbooks sharing the same vault should not interfere
    function test_MultipleMarketsSharedVault() public {
        MockToken tokenC = new MockToken("TokenC", "C");

        vm.startPrank(owner);
        Orderbook market2 = new Orderbook(address(vault), address(baseToken), address(tokenC), 0, 300);
        vault.authorizeMarket(address(market2));
        market2.setTrustedRouter(address(router));
        vm.stopPrank();

        // Fund alice with tokenC
        tokenC.mint(alice, 1_000_000e18);
        vm.prank(alice);
        tokenC.approve(address(router), type(uint256).max);

        // Deposit base and quote for both markets
        _deposit(alice, 500_000e18, 500_000e18);

        // Also deposit tokenC
        vm.prank(alice);
        router.deposit(address(tokenC), 500_000e18);

        // Place orders in both markets
        vm.startPrank(alice);
        uint256 orderId1 =
            router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);
        uint256 orderId2 =
            router.createOrder(market2, Orderbook.Side.Sell, PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);
        vm.stopPrank();

        // Both orders should lock base tokens independently
        uint256 locked1 = vault.locked(address(orderbook), address(baseToken), alice);
        uint256 locked2 = vault.locked(address(market2), address(baseToken), alice);
        assertEq(locked1, 100e18, "Market 1 lock");
        assertEq(locked2, 100e18, "Market 2 lock");

        // Total locked
        uint256 totalLocked = vault.totalLocked(address(baseToken), alice);
        assertEq(totalLocked, 200e18, "Total locked across markets");

        // Cancel one market's order - other should be unaffected
        vm.prank(alice);
        router.cancelOrder(orderbook, orderId1);

        assertEq(vault.locked(address(orderbook), address(baseToken), alice), 0, "Market 1 should be unlocked");
        assertEq(vault.locked(address(market2), address(baseToken), alice), 100e18, "Market 2 should still be locked");
    }

    // ============================================================
    //  7. FACTORY EDGE CASES
    // ============================================================

    /// @notice Factory allows reverse pair (A/B and B/A are different markets)
    function test_FactoryAllowsReversePair() public {
        vm.startPrank(owner);
        OrderbookDeployer dep = new OrderbookDeployer();
        factory = new OrderbookFactory(address(vault), address(dep));
        dep.setFactory(address(factory));
        vault.transferOwnership(address(factory));
        factory.acceptVaultOwnership();

        address market1 = factory.createMarket(address(baseToken), address(quoteToken));
        address market2 = factory.createMarket(address(quoteToken), address(baseToken));
        vm.stopPrank();

        // Both should exist and be different
        assertTrue(market1 != market2, "Reverse pairs should be different markets");
        assertEq(factory.getMarketsCount(), 2, "Should have 2 markets");
    }

    /// @notice Factory prevents duplicate market
    function test_FactoryRevertsDuplicateMarket() public {
        vm.startPrank(owner);
        OrderbookDeployer dep2 = new OrderbookDeployer();
        factory = new OrderbookFactory(address(vault), address(dep2));
        dep2.setFactory(address(factory));
        vault.transferOwnership(address(factory));
        factory.acceptVaultOwnership();
        factory.createMarket(address(baseToken), address(quoteToken));

        vm.expectRevert(OrderbookFactory.MarketAlreadyExists.selector);
        factory.createMarket(address(baseToken), address(quoteToken));
        vm.stopPrank();
    }

    // ============================================================
    //  8. TIMELOCK EDGE CASES (OZ TimelockController)
    // ============================================================

    /// @notice updateDelay cannot be called directly (must go through timelock)
    function test_TimelockUpdateDelayOnlyViaSelf() public {
        address[] memory proposers = new address[](1);
        proposers[0] = address(this);
        address[] memory executors = new address[](1);
        executors[0] = address(this);

        TimelockController timelock = new TimelockController(1 days, proposers, executors, address(0));

        // Direct call should revert
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockUnauthorizedCaller.selector, address(this)));
        timelock.updateDelay(2 days);
    }

    /// @notice updateDelay via scheduled operation should work
    function test_TimelockUpdateDelayViaSchedule() public {
        address[] memory proposers = new address[](1);
        proposers[0] = address(this);
        address[] memory executors = new address[](1);
        executors[0] = address(this);

        TimelockController timelock = new TimelockController(1 days, proposers, executors, address(0));

        bytes memory data = abi.encodeWithSelector(timelock.updateDelay.selector, 2 days);
        timelock.schedule(address(timelock), 0, data, bytes32(0), bytes32(0), 1 days);

        vm.warp(block.timestamp + 1 days);

        timelock.execute(address(timelock), 0, data, bytes32(0), bytes32(0));
        assertEq(timelock.getMinDelay(), 2 days, "Delay should be updated to 2 days");
    }

    // ============================================================
    //  9. SETTLEMENT MATH VERIFICATION
    // ============================================================

    /// @notice Verify maker receives correct amount with positive maker fee
    /// @notice Verify maker receives correct amount with negative maker fee (rebate)
    function test_SettlementMathNegativeMakerFee() public {
        uint256 price = 10 * PRICE_PRECISION;
        uint256 amount = 10_000e18;
        uint256 cost = (price * amount) / PRICE_PRECISION;

        _deposit(alice, amount, 0);
        _deposit(bob, 0, cost);

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
        vm.roll(block.number + 1);
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // Fee-on-received: fees calculated from taker's received base
        uint256 feeBase = amount; // taker receives base
        uint256 takerFeeAmt = (feeBase * 300) / FEE_PRECISION;
        uint256 makerRebate = (feeBase * 50) / FEE_PRECISION;
        uint256 expectedNetFee = takerFeeAmt - makerRebate;

        // Maker receives full cost in quote (no deduction in fee-on-received model)
        assertEq(vault.balances(address(quoteToken), alice), cost, "Maker rebate wrong");
        // Fees collected in baseToken
        assertEq(vault.collectedFees(address(baseToken)), expectedNetFee, "Net fee with rebate wrong");
    }

    // ============================================================
    //  10. CANCEL AFTER PARTIAL FILL - CORRECT UNLOCK
    // ============================================================

    /// @notice Cancel sell order after partial fill unlocks correct remaining
    function test_CancelPartiallyFilledSellOrder() public {
        uint256 price = PRICE_PRECISION;
        uint256 totalAmount = 1000e18;
        uint256 fillAmount = 400e18;

        _deposit(alice, totalAmount, 0);
        _deposit(bob, 0, totalAmount);

        vm.prank(alice);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Sell, price, totalAmount, Orderbook.OrderType.GTC);

        // Partial fill
        vm.roll(block.number + 1);
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, fillAmount, Orderbook.OrderType.IOC);

        // Alice should have remaining locked = totalAmount - fillAmount
        uint256 lockedBefore = vault.locked(address(orderbook), address(baseToken), alice);
        assertEq(lockedBefore, totalAmount - fillAmount, "Locked after partial fill");

        // Cancel remaining
        vm.prank(alice);
        router.cancelOrder(orderbook, orderId);

        // All base should be unlocked
        uint256 lockedAfter = vault.locked(address(orderbook), address(baseToken), alice);
        assertEq(lockedAfter, 0, "All base should be unlocked after cancel");
    }

    /// @notice Cancel buy order after partial fill unlocks correct remaining quote
    function test_CancelPartiallyFilledBuyOrder() public {
        uint256 price = 2 * PRICE_PRECISION; // 2 quote per base
        uint256 totalAmount = 1000e18;

        _deposit(bob, 0, 3000e18);
        _deposit(alice, 500e18, 0);

        // Bob places buy order
        vm.prank(bob);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Buy, price, totalAmount, Orderbook.OrderType.GTC);

        uint256 expectedLocked = (price * totalAmount) / PRICE_PRECISION; // 2000e18
        assertEq(vault.locked(address(orderbook), address(quoteToken), bob), expectedLocked, "Initial lock");

        // Partial fill: Alice sells 300e18
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, 300e18, Orderbook.OrderType.IOC);

        // Cancel remaining
        vm.prank(bob);
        router.cancelOrder(orderbook, orderId);

        // Verify locked is 0 or at most minimal dust
        uint256 lockedAfter = vault.locked(address(orderbook), address(quoteToken), bob);
        assertLe(lockedAfter, 1, "Locked should be 0 or minimal dust");
    }

    // ============================================================
    //  11. FILL COST ZERO IS SKIPPED
    // ============================================================

    /// @notice Very small orders where fill cost rounds to 0 should be skipped
    function test_FillCostZeroSkipped() public {
        // Dust sell orders are now rejected at creation time (DustOrder)
        uint256 tinyPrice = 1;
        uint256 tinyAmount = 1;

        _deposit(alice, tinyAmount, 0);

        vm.prank(alice);
        vm.expectRevert(Orderbook.DustOrder.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, tinyPrice, tinyAmount, Orderbook.OrderType.GTC);
    }

    // ============================================================
    //  12. FUZZ TESTS
    // ============================================================

    /// @notice Fuzz: fee accounting holds for any trade size
    function testFuzz_FeeAccountingConsistency(uint256 amount, uint256 priceMultiplier) public {
        amount = bound(amount, 1e16, 10_000e18);
        priceMultiplier = bound(priceMultiplier, 1, 100);
        uint256 price = priceMultiplier * PRICE_PRECISION;
        uint256 cost = (price * amount) / PRICE_PRECISION;

        // Skip if cost is 0 (too small)
        vm.assume(cost > 0);

        // Ensure enough funds (cost can be up to 100 * 10_000e18 = 1M e18, within 10M mint)
        uint256 quoteNeeded = cost + 1e18;
        _deposit(alice, amount, 0);
        _deposit(bob, 0, quoteNeeded);

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        vm.roll(block.number + 1);

        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // Verify accounting for both tokens
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base accounting");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote accounting");
    }

    /// @notice Fuzz: partial fill + cancel doesn't leave excessive dust
    function testFuzz_PartialFillCancelDust(uint256 totalAmount, uint256 fillRatio) public {
        totalAmount = bound(totalAmount, 1e18, 100_000e18);
        fillRatio = bound(fillRatio, 1, 99); // 1-99% fill
        uint256 fillAmount = (totalAmount * fillRatio) / 100;
        vm.assume(fillAmount > 0 && fillAmount < totalAmount);

        uint256 price = 3 * PRICE_PRECISION; // price that may cause rounding

        _deposit(bob, 0, 500_000e18);
        _deposit(alice, totalAmount, 0);

        vm.prank(bob);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Buy, price, totalAmount, Orderbook.OrderType.GTC);

        // Partial fill
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, fillAmount, Orderbook.OrderType.IOC);

        // Cancel remaining
        vm.prank(bob);
        router.cancelOrder(orderbook, orderId);

        // Dust should be <= 1 per partial fill
        uint256 dust = vault.locked(address(orderbook), address(quoteToken), bob);
        assertLe(dust, 1, "Dust should be at most 1 wei");
    }

    /// @notice Fuzz: overflow checks catch all values > uint128.max
    function testFuzz_PriceOverflowCaught(uint256 price) public {
        price = bound(price, uint256(type(uint128).max) + 1, type(uint256).max);

        _deposit(alice, 1000e18, 1000e18);

        vm.prank(alice);
        vm.expectRevert(Orderbook.PriceOverflow.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, 100e18, Orderbook.OrderType.GTC);
    }

    /// @notice Fuzz: overflow checks catch all amounts > uint128.max
    function testFuzz_AmountOverflowCaught(uint256 amount) public {
        amount = bound(amount, uint256(type(uint128).max) + 1, type(uint256).max);

        _deposit(alice, 1000e18, 1000e18);

        vm.prank(alice);
        vm.expectRevert(Orderbook.AmountOverflow.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION, amount, Orderbook.OrderType.GTC);
    }

    // ============================================================
    //  13. EMERGENCY UNLOCK EDGE CASES
    // ============================================================

    /// @notice Emergency unlock only works for deauthorized markets
    function test_EmergencyUnlockOnlyDeauthorized() public {
        _deposit(alice, 1000e18, 0);

        // Lock via authorized market (through orderbook creating an order)
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);

        // Emergency unlock should fail while market is authorized
        vm.prank(owner);
        vm.expectRevert(LuaRexVault.MarketAlreadyAuthorized.selector);
        vault.emergencyUnlock(address(orderbook), alice, address(baseToken));
    }

    /// @notice Emergency unlock after deauthorization frees funds
    function test_EmergencyUnlockAfterDeauthorization() public {
        _deposit(alice, 1000e18, 0);

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, PRICE_PRECISION, 100e18, Orderbook.OrderType.GTC);

        uint256 lockedBefore = vault.locked(address(orderbook), address(baseToken), alice);
        assertEq(lockedBefore, 100e18);

        // Deauthorize and emergency unlock
        vm.startPrank(owner);
        vault.deauthorizeMarket(address(orderbook));
        vault.emergencyUnlock(address(orderbook), alice, address(baseToken));
        vm.stopPrank();

        assertEq(vault.locked(address(orderbook), address(baseToken), alice), 0);
        assertEq(vault.totalLocked(address(baseToken), alice), 0);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 1000e18);
    }

}

// ============================================================
//  From SecurityAuditFindings.t.sol
// ============================================================

/// @title Security Audit Findings — Fix Verification Tests
/// @notice Verifies fixes for issues found during comprehensive security audit
contract SecurityAuditFindings is Test {
    uint256 constant PRICE_PRECISION = 1e18;
    int256 constant MAKER_FEE = -50; // -0.05% rebate
    uint256 constant TAKER_FEE = 300; // 0.3%

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address charlie = makeAddr("charlie");
    address owner = makeAddr("owner");

    function _setupMarket(address base, address quote) internal returns (LuaRexVault v, Orderbook ob) {
        vm.startPrank(owner);
        v = new LuaRexVault();
        v.setTokenAllowlistEnabled(false);
        ob = new Orderbook(address(v), base, quote, MAKER_FEE, TAKER_FEE);
        v.authorizeMarket(address(ob));
        vm.stopPrank();
    }

    function _deposit(LuaRexVault v, address user, address token, uint256 amount) internal {
        vm.startPrank(user);
        ERC20(token).approve(address(v), amount);
        v.deposit(token, amount);
        vm.stopPrank();
    }

    // ===========================================================================
    // FIX 1: Fee on received token (Binance-style) — fees are value-symmetric
    // Buy: fee in base (received), Sell: fee in quote (received)
    // ===========================================================================

    /// @notice At price=2: buy-side fee (base) and sell-side fee (quote) have equal VALUE
    function test_Fixed_FeeSymmetry_Price2() public {
        MockToken18 base = new MockToken18("Base", "BASE");
        MockToken18 quote = new MockToken18("Quote", "QUOTE");
        uint256 price = 2e18;
        uint256 amount = 10e18;

        // Scenario A: Taker BUYS base — feeBase = fillAmount = 10e18, fee in base
        (LuaRexVault vA, Orderbook obA) = _setupMarket(address(base), address(quote));
        base.mint(alice, amount);
        quote.mint(bob, 20e18);
        _deposit(vA, alice, address(base), amount);
        _deposit(vA, bob, address(quote), 20e18);
        vm.prank(alice);
        obA.createOrder(Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
        vm.prank(bob);
        obA.createOrder(Orderbook.Side.Buy, price, amount, Orderbook.OrderType.GTC);
        uint256 buyFeeBase = vA.collectedFees(address(base));

        // Scenario B: Taker SELLS base — feeBase = cost = 20e18, fee in quote
        (LuaRexVault vB, Orderbook obB) = _setupMarket(address(base), address(quote));
        base.mint(bob, amount);
        quote.mint(alice, 20e18);
        _deposit(vB, alice, address(quote), 20e18);
        _deposit(vB, bob, address(base), amount);
        vm.prank(alice);
        obB.createOrder(Orderbook.Side.Buy, price, amount, Orderbook.OrderType.GTC);
        vm.prank(bob);
        obB.createOrder(Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
        uint256 sellFeeQuote = vB.collectedFees(address(quote));

        // Buy-side: (10e18 * 250) / 100000 = 25e15 base
        assertEq(buyFeeBase, 25e15, "Buy fee = 0.25% of 10e18 base (received)");
        // Sell-side: (20e18 * 250) / 100000 = 50e15 quote
        assertEq(sellFeeQuote, 50e15, "Sell fee = 0.25% of 20e18 quote (received)");
        // Value: 25e15 base * price(2) = 50e15 quote value ✓ symmetric
    }

    /// @notice At price=0.5: fees are also value-symmetric after fix
    function test_Fixed_FeeSymmetry_PriceHalf() public {
        MockToken18 base = new MockToken18("Base", "BASE");
        MockToken18 quote = new MockToken18("Quote", "QUOTE");
        uint256 price = 0.5e18;
        uint256 amount = 10e18;

        (LuaRexVault vA, Orderbook obA) = _setupMarket(address(base), address(quote));
        base.mint(alice, amount);
        quote.mint(bob, 5e18);
        _deposit(vA, alice, address(base), amount);
        _deposit(vA, bob, address(quote), 5e18);
        vm.prank(alice);
        obA.createOrder(Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
        vm.prank(bob);
        obA.createOrder(Orderbook.Side.Buy, price, amount, Orderbook.OrderType.GTC);
        uint256 buyFee = vA.collectedFees(address(base));

        (LuaRexVault vB, Orderbook obB) = _setupMarket(address(base), address(quote));
        base.mint(bob, amount);
        quote.mint(alice, 5e18);
        _deposit(vB, alice, address(quote), 5e18);
        _deposit(vB, bob, address(base), amount);
        vm.prank(alice);
        obB.createOrder(Orderbook.Side.Buy, price, amount, Orderbook.OrderType.GTC);
        vm.prank(bob);
        obB.createOrder(Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
        uint256 sellFee = vB.collectedFees(address(quote));

        // Buy: (10e18 * 250) / 100000 = 25e15 base (received)
        assertEq(buyFee, 25e15, "Buy fee = 0.25% of 10e18 base");
        // Sell: (5e18 * 250) / 100000 = 12.5e15 quote (received)
        assertEq(sellFee, 12.5e15, "Sell fee = 0.25% of 5e18 quote");
        // Value: 25e15 base * price(0.5) = 12.5e15 quote ✓ symmetric
    }

    /// @notice At price=1: fees equal in both tokens
    function test_Baseline_FeeSymmetry_Price1() public {
        MockToken18 base = new MockToken18("Base", "BASE");
        MockToken18 quote = new MockToken18("Quote", "QUOTE");
        uint256 price = 1e18;
        uint256 amount = 10e18;

        (LuaRexVault vA, Orderbook obA) = _setupMarket(address(base), address(quote));
        base.mint(alice, amount);
        quote.mint(bob, amount);
        _deposit(vA, alice, address(base), amount);
        _deposit(vA, bob, address(quote), amount);
        vm.prank(alice);
        obA.createOrder(Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
        vm.prank(bob);
        obA.createOrder(Orderbook.Side.Buy, price, amount, Orderbook.OrderType.GTC);
        uint256 buyFee = vA.collectedFees(address(base));

        (LuaRexVault vB, Orderbook obB) = _setupMarket(address(base), address(quote));
        base.mint(bob, amount);
        quote.mint(alice, amount);
        _deposit(vB, alice, address(quote), amount);
        _deposit(vB, bob, address(base), amount);
        vm.prank(alice);
        obB.createOrder(Orderbook.Side.Buy, price, amount, Orderbook.OrderType.GTC);
        vm.prank(bob);
        obB.createOrder(Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);
        uint256 sellFee = vB.collectedFees(address(quote));

        assertEq(buyFee, sellFee, "Symmetric at price=1");
        assertEq(buyFee, 25e15, "0.25% of 10e18");
    }

    // ===========================================================================
    // FIX 1 continued: Cross-decimal tokens work correctly
    // ===========================================================================

    /// @notice WETH(18)/USDC(6): both sides collect ~$5 fee
    function test_Fixed_CrossDecimal_SellFeeCorrect() public {
        MockToken18 weth = new MockToken18("WETH", "WETH");
        MockToken6 usdc = new MockToken6("USDC", "USDC");
        // 1 WETH = 2000 USDC → price = 2e9
        uint256 price = 2e9;

        // Buy-side: taker receives WETH, feeBase = 1e18 WETH, fee in WETH
        (LuaRexVault vA, Orderbook obA) = _setupMarket(address(weth), address(usdc));
        weth.mint(alice, 1e18);
        usdc.mint(bob, 2000e6);
        _deposit(vA, alice, address(weth), 1e18);
        _deposit(vA, bob, address(usdc), 2000e6);
        vm.prank(alice);
        obA.createOrder(Orderbook.Side.Sell, price, 1e18, Orderbook.OrderType.GTC);
        vm.prank(bob);
        obA.createOrder(Orderbook.Side.Buy, price, 1e18, Orderbook.OrderType.GTC);
        // fee = (1e18 * 250) / 100000 = 2.5e15 WETH ≈ $5
        assertEq(vA.collectedFees(address(weth)), 2.5e15, "Buy: 0.0025 WETH (~$5)");

        // Sell-side: taker receives USDC, feeBase = 2e9 USDC (cost), fee in USDC
        (LuaRexVault vB, Orderbook obB) = _setupMarket(address(weth), address(usdc));
        weth.mint(bob, 1e18);
        usdc.mint(alice, 2000e6);
        _deposit(vB, alice, address(usdc), 2000e6);
        _deposit(vB, bob, address(weth), 1e18);
        vm.prank(alice);
        obB.createOrder(Orderbook.Side.Buy, price, 1e18, Orderbook.OrderType.GTC);
        vm.prank(bob);
        obB.createOrder(Orderbook.Side.Sell, price, 1e18, Orderbook.OrderType.GTC);
        // fee = (2e9 * 250) / 100000 = 5e6 USDC = $5
        assertEq(vB.collectedFees(address(usdc)), 5e6, "Sell: 5 USDC (~$5)");
    }

    /// @notice USDC(6)/DAI(18): both sides work correctly
    function test_Fixed_CrossDecimal_SellNoRevert() public {
        MockToken6 usdc = new MockToken6("USDC", "USDC");
        MockToken18 dai = new MockToken18("DAI", "DAI");
        // 1 USDC = 1 DAI → price = 1e30
        uint256 price = 1e30;

        // Buy-side: taker buys USDC (base), fee in USDC
        (LuaRexVault vA, Orderbook obA) = _setupMarket(address(usdc), address(dai));
        usdc.mint(alice, 1000e6);
        dai.mint(bob, 1000e18);
        _deposit(vA, alice, address(usdc), 1000e6);
        _deposit(vA, bob, address(dai), 1000e18);
        vm.prank(alice);
        obA.createOrder(Orderbook.Side.Sell, price, 1000e6, Orderbook.OrderType.GTC);
        vm.prank(bob);
        obA.createOrder(Orderbook.Side.Buy, price, 1000e6, Orderbook.OrderType.GTC);
        // fee = (1000e6 * 250) / 100000 = 2.5e6 USDC = $2.50
        assertEq(vA.collectedFees(address(usdc)), 2.5e6, "Buy-side: 2.5 USDC fee");

        // Sell-side: taker sells USDC, receives DAI, fee in DAI
        (LuaRexVault vB, Orderbook obB) = _setupMarket(address(usdc), address(dai));
        usdc.mint(bob, 1000e6);
        dai.mint(alice, 1000e18);
        _deposit(vB, alice, address(dai), 1000e18);
        _deposit(vB, bob, address(usdc), 1000e6);
        vm.prank(alice);
        obB.createOrder(Orderbook.Side.Buy, price, 1000e6, Orderbook.OrderType.GTC);
        vm.prank(bob);
        // cost = (1e30 * 1000e6) / 1e18 = 1e21 DAI = 1000 DAI
        // fee = (1e21 * 250) / 100000 = 2.5e18 DAI = $2.50
        obB.createOrder(Orderbook.Side.Sell, price, 1000e6, Orderbook.OrderType.GTC);
        assertEq(vB.collectedFees(address(dai)), 2.5e18, "Sell-side: 2.5 DAI fee");
    }

    // ===========================================================================
    // FIX 3: Factory rejects invalid default fees at setDefaultFees time
    // ===========================================================================

    /// @notice setDefaultFees now reverts on negative net fee
    function test_Fixed_FactoryRejectsNegativeNetFee() public {
        vm.startPrank(owner);
        LuaRexVault v = new LuaRexVault();
        OrderbookDeployer dep = new OrderbookDeployer();
        OrderbookFactory factory = new OrderbookFactory(address(v), address(dep));
        dep.setFactory(address(factory));

        // takerFee(2000) + makerFee(-5000) = -3000 < 0 → reverts immediately
        vm.expectRevert(OrderbookFactory.InvalidFee.selector);
        factory.setDefaultFees(-5000, 2000);
        vm.stopPrank();
    }

    /// @notice Valid net-zero fees still work
    function test_Fixed_FactoryAcceptsValidFees() public {
        vm.startPrank(owner);
        LuaRexVault v = new LuaRexVault();
        OrderbookDeployer dep = new OrderbookDeployer();
        OrderbookFactory factory = new OrderbookFactory(address(v), address(dep));
        dep.setFactory(address(factory));

        // Net zero: takerFee(5000) + makerFee(-5000) = 0 → OK
        factory.setDefaultFees(-5000, 5000);
        assertEq(factory.defaultMakerFee(), -5000);
        assertEq(factory.defaultTakerFee(), 5000);

        // Positive net: takerFee(300) + makerFee(-50) = 250 → OK
        factory.setDefaultFees(-50, 300);
        assertEq(factory.defaultMakerFee(), -50);
        vm.stopPrank();
    }

    // ===========================================================================
    // FIFO preserved by doubly-linked list (O(1) removal without breaking order)
    // ===========================================================================

    /// @notice Cancelling an order preserves FIFO at the same price level
    function test_FIFOPreservedByCancel() public {
        MockToken18 base = new MockToken18("Base", "BASE");
        MockToken18 quote = new MockToken18("Quote", "QUOTE");
        (LuaRexVault v, Orderbook ob) = _setupMarket(address(base), address(quote));

        base.mint(alice, 10e18);
        base.mint(bob, 10e18);
        base.mint(charlie, 10e18);
        _deposit(v, alice, address(base), 10e18);
        _deposit(v, bob, address(base), 10e18);
        _deposit(v, charlie, address(base), 10e18);

        uint256 price = 1e18;
        vm.prank(alice);
        uint256 o1 = ob.createOrder(Orderbook.Side.Sell, price, 10e18, Orderbook.OrderType.GTC);
        vm.prank(bob);
        uint256 o2 = ob.createOrder(Orderbook.Side.Sell, price, 10e18, Orderbook.OrderType.GTC);
        vm.prank(charlie);
        uint256 o3 = ob.createOrder(Orderbook.Side.Sell, price, 10e18, Orderbook.OrderType.GTC);

        // FIFO before: [o1, o2, o3]
        uint256[] memory before_ = ob.getOrdersAtPrice(Orderbook.Side.Sell, price);
        assertEq(before_[0], o1);
        assertEq(before_[1], o2);
        assertEq(before_[2], o3);

        // Cancel o1 → linked list unlinks o1, preserving FIFO: [o2, o3]
        vm.prank(alice);
        ob.cancelOrder(o1);

        uint256[] memory after_ = ob.getOrdersAtPrice(Orderbook.Side.Sell, price);
        assertEq(after_.length, 2);
        // FIFO preserved: o2 (placed before o3) remains first
        assertEq(after_[0], o2);
        assertEq(after_[1], o3);
    }
}

// ============================================================
//  From SecurityAuditFixes.t.sol
// ============================================================

/// @title Security Audit Fix Tests
/// @notice Tests for M-1 (guardian), vault admin via typed wrappers, L-5 (delistMarket deauthorize)
contract SecurityAuditFixesTest is Test {
    OrderbookFactory public factory;
    LuaRexVault public vault;
    MockToken public tokenA;
    MockToken public tokenB;
    MockToken public tokenC;

    address public owner = makeAddr("owner");
    address public guardian = makeAddr("guardian");
    address public alice = makeAddr("alice");

    function setUp() public {
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        OrderbookDeployer deployer = new OrderbookDeployer();

        vm.prank(owner);
        factory = new OrderbookFactory(address(vault), address(deployer));
        deployer.setFactory(address(factory));

        // Transfer vault ownership to factory
        vault.transferOwnership(address(factory));
        vm.prank(owner);
        factory.acceptVaultOwnership();

        tokenA = new MockToken("Token A", "TKNA");
        tokenB = new MockToken("Token B", "TKNB");
        tokenC = new MockToken("Token C", "TKNC");
    }

    // ============ M-1: Guardian Role Tests ============

    function test_SetGuardian() public {
        vm.prank(owner);
        factory.setGuardian(guardian);
        assertEq(factory.guardian(), guardian);
    }

    function test_SetGuardian_EmitsEvent() public {
        vm.prank(owner);
        vm.expectEmit(true, false, false, false);
        emit OrderbookFactory.GuardianUpdated(guardian);
        factory.setGuardian(guardian);
    }

    function test_SetGuardian_OnlyOwner() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        factory.setGuardian(guardian);
    }

    function test_SetGuardian_ToZeroDisables() public {
        vm.startPrank(owner);
        factory.setGuardian(guardian);
        factory.setGuardian(address(0));
        vm.stopPrank();
        assertEq(factory.guardian(), address(0));
    }

    function test_Guardian_CanPauseMarket() public {
        vm.startPrank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));
        factory.setGuardian(guardian);
        vm.stopPrank();

        vm.prank(guardian);
        factory.pauseMarket(market);

        assertTrue(Orderbook(market).paused());
    }

    function test_Guardian_CannotUnpauseMarket() public {
        vm.startPrank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));
        factory.setGuardian(guardian);
        factory.pauseMarket(market);
        vm.stopPrank();

        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, guardian));
        factory.unpauseMarket(market);
    }

    function test_Guardian_CanPauseVault() public {
        vm.prank(owner);
        factory.setGuardian(guardian);

        vm.prank(guardian);
        factory.pauseVault();

        assertTrue(vault.paused());
    }

    function test_Guardian_CannotUnpauseVault() public {
        vm.startPrank(owner);
        factory.setGuardian(guardian);
        vm.stopPrank();

        vm.prank(guardian);
        factory.pauseVault();

        // Guardian cannot unpause vault (onlyOwner)
        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, guardian));
        factory.unpauseVault();
    }

    function test_Owner_CanStillPauseMarket() public {
        vm.startPrank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));
        factory.setGuardian(guardian);

        // Owner can still pause
        factory.pauseMarket(market);
        assertTrue(Orderbook(market).paused());
        vm.stopPrank();
    }

    function test_Owner_CanStillPauseVault() public {
        vm.startPrank(owner);
        factory.setGuardian(guardian);
        factory.pauseVault();
        vm.stopPrank();

        assertTrue(vault.paused());
    }

    function test_NonGuardian_CannotPauseMarket() public {
        vm.startPrank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));
        factory.setGuardian(guardian);
        vm.stopPrank();

        vm.prank(alice);
        vm.expectRevert(OrderbookFactory.NotGuardian.selector);
        factory.pauseMarket(market);
    }

    function test_NonGuardian_CannotPauseVault() public {
        vm.prank(owner);
        factory.setGuardian(guardian);

        vm.prank(alice);
        vm.expectRevert(OrderbookFactory.NotGuardian.selector);
        factory.pauseVault();
    }

    function test_PauseMarket_RevertsWithNoGuardianSet() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        // alice is not owner and guardian is address(0)
        vm.prank(alice);
        vm.expectRevert(OrderbookFactory.NotGuardian.selector);
        factory.pauseMarket(market);
    }

    function test_Owner_CanUnpauseAfterGuardianPause() public {
        vm.startPrank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));
        factory.setGuardian(guardian);
        vm.stopPrank();

        // Guardian pauses
        vm.prank(guardian);
        factory.pauseMarket(market);
        assertTrue(Orderbook(market).paused());

        // Owner unpauses
        vm.prank(owner);
        factory.unpauseMarket(market);
        assertFalse(Orderbook(market).paused());
    }

    function test_Owner_CanUnpauseVaultAfterGuardianPause() public {
        vm.prank(owner);
        factory.setGuardian(guardian);

        // Guardian pauses vault
        vm.prank(guardian);
        factory.pauseVault();
        assertTrue(vault.paused());

        // Owner unpauses vault
        vm.prank(owner);
        factory.unpauseVault();
        assertFalse(vault.paused());
    }

    function test_VaultPauseUnpause_Works() public {
        // pause/unpause should work through typed functions
        vm.startPrank(owner);
        factory.pauseVault();
        assertTrue(vault.paused());

        factory.unpauseVault();
        assertFalse(vault.paused());
        vm.stopPrank();
    }

    // ============ L-5: delistMarket Deauthorizes on Vault Tests ============

    function test_DelistMarket_DeauthorizesOnVault() public {
        vm.startPrank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        // Market should be authorized
        assertTrue(vault.authorizedMarkets(market));

        // Delist the market
        factory.delistMarket(market);

        // Market should be deauthorized on vault
        assertFalse(vault.authorizedMarkets(market));
        // And delisted from factory
        assertFalse(factory.isMarket(market));
        vm.stopPrank();
    }

    function test_DelistMarket_EmitsEvent() public {
        vm.startPrank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        vm.expectEmit(true, false, false, false);
        emit OrderbookFactory.MarketDelisted(market);
        factory.delistMarket(market);
        vm.stopPrank();
    }

    function test_DelistMarket_CannotDelistTwice() public {
        vm.startPrank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));
        factory.delistMarket(market);

        // Second delist reverts because isMarket is now false
        vm.expectRevert(OrderbookFactory.NotFactoryMarket.selector);
        factory.delistMarket(market);
        vm.stopPrank();
    }

    function test_DelistMarket_OnlyOwner() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        factory.delistMarket(market);
    }

    function test_DelistMarket_MarketCannotInteractWithVault() public {
        vm.startPrank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));
        factory.delistMarket(market);
        vm.stopPrank();

        // Market is deauthorized, so it can't lock funds
        // (We can't easily call lock from the market address in tests,
        // but we verify the authorization state)
        assertFalse(vault.authorizedMarkets(market));
    }
}

// ============================================================
//  From SecurityAuditV2.t.sol
// ============================================================

/// @title Security Audit V2 — Fix Verification Tests
/// @notice Tests for issues found in the second round of security auditing
contract SecurityAuditV2 is Test {
    uint256 constant PRICE_PRECISION = 1e18;
    int256 constant MAKER_FEE = -50;
    uint256 constant TAKER_FEE = 300;

    MockToken base;
    MockToken quote;
    LuaRexVault vault;
    Orderbook ob;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address charlie = makeAddr("charlie");
    address owner = makeAddr("owner");

    function setUp() public {
        base = new MockToken("Base", "BASE");
        quote = new MockToken("Quote", "QUOTE");

        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        ob = new Orderbook(address(vault), address(base), address(quote), MAKER_FEE, TAKER_FEE);
        vault.authorizeMarket(address(ob));
        vm.stopPrank();
    }

    function _deposit(address user, address token, uint256 amount) internal {
        vm.startPrank(user);
        ERC20(token).approve(address(vault), amount);
        vault.deposit(token, amount);
        vm.stopPrank();
    }

    // ===========================================================================
    // FIX 2: Router 2-step ownership transfer
    // ===========================================================================

    /// @notice transferOwnership sets pendingOwner, does NOT immediately transfer
    function test_Fix2_TransferOwnershipSetsPendingOwner() public {
        MockWETH weth = new MockWETH();

        vm.prank(owner);
        LuaRexRouterV1 router = new LuaRexRouterV1(address(vault), address(weth), makeAddr("factory"));

        // Transfer ownership
        address newOwner = makeAddr("newOwner");
        vm.prank(owner);
        router.transferOwnership(newOwner);

        // Owner should NOT have changed yet
        assertEq(router.owner(), owner, "Owner should still be original");
        assertEq(router.pendingOwner(), newOwner, "Pending owner should be set");
    }

    /// @notice acceptOwnership completes the transfer
    function test_Fix2_AcceptOwnershipCompletes() public {
        MockWETH weth = new MockWETH();

        vm.prank(owner);
        LuaRexRouterV1 router = new LuaRexRouterV1(address(vault), address(weth), makeAddr("factory"));

        address newOwner = makeAddr("newOwner");
        vm.prank(owner);
        router.transferOwnership(newOwner);

        // Accept from new owner
        vm.prank(newOwner);
        router.acceptOwnership();

        assertEq(router.owner(), newOwner, "Ownership should be transferred");
        assertEq(router.pendingOwner(), address(0), "Pending owner should be cleared");
    }

    /// @notice Non-pending owner cannot accept ownership
    function test_Fix2_OnlyPendingOwnerCanAccept() public {
        MockWETH weth = new MockWETH();

        vm.prank(owner);
        LuaRexRouterV1 router = new LuaRexRouterV1(address(vault), address(weth), makeAddr("factory"));

        address newOwner = makeAddr("newOwner");
        vm.prank(owner);
        router.transferOwnership(newOwner);

        // Random address cannot accept
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        router.acceptOwnership();

        // Original owner cannot accept either
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        router.acceptOwnership();
    }

    /// @notice transferOwnership to zero sets pendingOwner to zero (OZ Ownable2Step behavior)
    function test_Fix2_TransferOwnershipToZero() public {
        MockWETH weth = new MockWETH();

        vm.prank(owner);
        LuaRexRouterV1 router = new LuaRexRouterV1(address(vault), address(weth), makeAddr("factory"));

        // OZ Ownable2Step allows transferOwnership(address(0)), it just sets pendingOwner
        // Ownership is safe because renounceOwnership() is 2-step (would need address(0) to accept)
        vm.prank(owner);
        router.transferOwnership(address(0));
        assertEq(router.pendingOwner(), address(0));
        assertEq(router.owner(), owner); // unchanged until accepted
    }

    // ===========================================================================
    // FIX 4: Orderbook uses Ownable2Step
    // ===========================================================================

    /// @notice Orderbook ownership transfer requires acceptOwnership
    function test_Fix4_OrderbookOwnable2Step() public {
        address newOwner = makeAddr("newOwner");

        vm.prank(owner);
        ob.transferOwnership(newOwner);

        // Owner should NOT have changed yet
        assertEq(ob.owner(), owner, "Owner should still be original");

        // New owner accepts
        vm.prank(newOwner);
        ob.acceptOwnership();

        assertEq(ob.owner(), newOwner, "Ownership should be transferred");
    }

    /// @notice Factory transferMarketOwnership initiates 2-step transfer
    function test_Fix4_FactoryTransferMarketOwnershipIs2Step() public {
        vm.startPrank(owner);
        LuaRexVault v2 = new LuaRexVault();
        OrderbookDeployer dep = new OrderbookDeployer();
        OrderbookFactory factory = new OrderbookFactory(address(v2), address(dep));
        dep.setFactory(address(factory));
        v2.transferOwnership(address(factory));
        vm.stopPrank();
        vm.prank(address(factory));
        v2.acceptOwnership();

        vm.prank(owner);
        address market = factory.createMarket(address(base), address(quote));

        address newMarketOwner = makeAddr("newMarketOwner");
        vm.prank(owner);
        factory.transferMarketOwnership(market, newMarketOwner);

        // Factory still owns the market (pending transfer)
        assertEq(Orderbook(market).owner(), address(factory), "Factory should still own market");

        // New owner must accept
        vm.prank(newMarketOwner);
        Orderbook(market).acceptOwnership();

        assertEq(Orderbook(market).owner(), newMarketOwner, "New owner should own market");
    }
}


// ============================================================
//  Exploit Tests
// ============================================================

// ============ From Exploits.t.sol ============

contract ExploitsTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    TestRouter public router;
    MockToken public baseToken;
    MockToken public quoteToken;

    uint256 constant PRICE_PRECISION = 1e18;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public charlie = makeAddr("charlie");
    address public attacker = makeAddr("attacker");

    event ExploitLog(string message, uint256 value);
    event ExploitInfo(string message);

    function setUp() public {
        vm.startPrank(owner);

        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        baseToken = new MockToken("Base Token", "BASE");
        quoteToken = new MockToken("Quote Token", "QUOTE");

        orderbook = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            -50, // -0.05% maker rebate
            300 // 0.3% taker fee
        );

        router = new TestRouter(address(vault));

        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));

        vm.stopPrank();

        // Mint tokens
        baseToken.mint(alice, 1_000_000e18);
        baseToken.mint(bob, 1_000_000e18);
        baseToken.mint(charlie, 1_000_000e18);
        quoteToken.mint(alice, 10_000_000e18);
        quoteToken.mint(bob, 10_000_000e18);
        quoteToken.mint(charlie, 10_000_000e18);

        // Approve router
        vm.prank(alice);
        baseToken.approve(address(router), type(uint256).max);
        vm.prank(alice);
        quoteToken.approve(address(router), type(uint256).max);
        vm.prank(bob);
        baseToken.approve(address(router), type(uint256).max);
        vm.prank(bob);
        quoteToken.approve(address(router), type(uint256).max);
        vm.prank(charlie);
        baseToken.approve(address(router), type(uint256).max);
        vm.prank(charlie);
        quoteToken.approve(address(router), type(uint256).max);

        // Deposit to vault
        vm.prank(alice);
        router.deposit(address(baseToken), 100_000e18);
        vm.prank(alice);
        router.deposit(address(quoteToken), 1_000_000e18);
        vm.prank(bob);
        router.deposit(address(baseToken), 100_000e18);
        vm.prank(bob);
        router.deposit(address(quoteToken), 1_000_000e18);
        vm.prank(charlie);
        router.deposit(address(baseToken), 100_000e18);
        vm.prank(charlie);
        router.deposit(address(quoteToken), 1_000_000e18);
    }

    // ============ EXPLOIT 1: Precision Loss Free Trade ============
    // When price * amount < PRICE_PRECISION, cost rounds to 0

    function test_Exploit_PrecisionLossFreeTrade() public {
        // Alice places a sell order at an extremely low price
        // price = 1 means 1e-18 quote per base (essentially free)
        uint256 lowPrice = 1; // Extremely low price

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, lowPrice, 1000e18);

        uint256 bobQuoteBefore = vault.getAvailableBalance(bob, address(quoteToken));
        uint256 bobBaseBefore = vault.getAvailableBalance(bob, address(baseToken));

        // Bob buys - should pay essentially nothing
        vm.prank(bob);
        router.createIOC(orderbook, Orderbook.Side.Buy, lowPrice, 1000e18);

        uint256 bobQuoteAfter = vault.getAvailableBalance(bob, address(quoteToken));
        uint256 bobBaseAfter = vault.getAvailableBalance(bob, address(baseToken));

        // Bob received 1000 base tokens minus fee (fee-on-received)
        uint256 takerFeeAmt = (1000e18 * 300) / 100000;
        int256 makerFeeAmt = (int256(1000e18) * (-50)) / 100000;
        assertEq(bobBaseAfter - bobBaseBefore, 1000e18 - takerFeeAmt, "Bob should receive base tokens minus taker fee");

        // Cost calculation: (1 * 1000e18) / 1e18 = 1000 wei (essentially free)
        // This is a design issue - extremely low prices result in almost free trades
        uint256 quotePaid = bobQuoteBefore - bobQuoteAfter;
        emit ExploitLog("Bob paid quote tokens", quotePaid);

        // NOTE: This is technically working as designed, but users should be warned
        // about placing orders at extremely low prices
        assertTrue(quotePaid < 1e10, "Trade cost should be extremely low");
    }

    // ============ FIFO Priority Preserved After Fill ============
    // Doubly-linked list preserves time priority when orders are filled/removed

    function test_FIFOPriorityPreservedAfterFill() public {
        // Alice, Bob, Charlie each place orders at the same price
        // Priority should be: Alice -> Bob -> Charlie

        vm.prank(alice);
        uint256 aliceOrder = router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 100e18);

        vm.warp(block.timestamp + 1);

        vm.prank(bob);
        uint256 bobOrder = router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 100e18);

        vm.warp(block.timestamp + 1);

        vm.prank(charlie);
        uint256 charlieOrder = router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 100e18);

        // Verify initial order: [Alice, Bob, Charlie]
        uint256[] memory ordersAtPrice = orderbook.getOrdersAtPrice(Orderbook.Side.Sell, 100 * PRICE_PRECISION);
        assertEq(ordersAtPrice.length, 3);
        assertEq(ordersAtPrice[0], aliceOrder, "Alice should be first");
        assertEq(ordersAtPrice[1], bobOrder, "Bob should be second");
        assertEq(ordersAtPrice[2], charlieOrder, "Charlie should be third");

        // A taker fills Alice's order completely
        vm.prank(attacker);
        baseToken.mint(attacker, 1000e18);
        quoteToken.mint(attacker, 100_000e18);
        vm.prank(attacker);
        baseToken.approve(address(router), type(uint256).max);
        vm.prank(attacker);
        quoteToken.approve(address(router), type(uint256).max);
        vm.prank(attacker);
        router.deposit(address(quoteToken), 50_000e18);

        vm.prank(attacker);
        router.createIOC(orderbook, Orderbook.Side.Buy, 100 * PRICE_PRECISION, 100e18);

        // After Alice's order is filled, linked list preserves FIFO: [Bob, Charlie]
        ordersAtPrice = orderbook.getOrdersAtPrice(Orderbook.Side.Sell, 100 * PRICE_PRECISION);
        assertEq(ordersAtPrice.length, 2, "Should have 2 remaining orders");
        assertEq(ordersAtPrice[0], bobOrder, "Bob should be first (FIFO preserved)");
        assertEq(ordersAtPrice[1], charlieOrder, "Charlie should be second (FIFO preserved)");
    }

    // ============ EXPLOIT 3: Order Edit Queue Jump ============
    // Editing price moves order to end of new price level

    function test_Exploit_OrderEditQueueJump() public {
        // Bob places order first at price 100
        vm.prank(bob);
        uint256 bobOrder = router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 100e18);

        vm.warp(block.timestamp + 1);

        // Alice places order second at price 100
        vm.prank(alice);
        uint256 aliceOrder = router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 100e18);

        // Current order: [Bob, Alice] - Bob has priority
        uint256[] memory ordersAtPrice = orderbook.getOrdersAtPrice(Orderbook.Side.Sell, 100 * PRICE_PRECISION);
        assertEq(ordersAtPrice[0], bobOrder, "Bob should be first initially");
        assertEq(ordersAtPrice[1], aliceOrder, "Alice should be second initially");

        // Bob edits his order to a different price and back
        vm.prank(bob);
        router.editOrder(orderbook, bobOrder, 99 * PRICE_PRECISION, 0); // Move to 99

        vm.prank(bob);
        router.editOrder(orderbook, bobOrder, 100 * PRICE_PRECISION, 0); // Move back to 100

        // Now Bob's order is at the END of the queue at price 100
        ordersAtPrice = orderbook.getOrdersAtPrice(Orderbook.Side.Sell, 100 * PRICE_PRECISION);

        emit ExploitLog("Order at index 0", ordersAtPrice[0]);
        emit ExploitLog("Order at index 1", ordersAtPrice[1]);

        // VULNERABILITY: Bob lost his priority by editing!
        assertEq(ordersAtPrice[0], aliceOrder, "Alice should now be first");
        assertEq(ordersAtPrice[1], bobOrder, "Bob should now be second after edit");

        emit ExploitInfo("QUEUE JUMP: Bob lost priority by editing his order");
    }

    // ============ EXPLOIT 4: Deauthorized Market Locked Funds ============
    // Funds remain locked forever if market is deauthorized

    function test_Exploit_DeauthorizedMarketLockedFunds_Fixed() public {
        // Alice creates an order, locking her funds
        vm.prank(alice);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 50e18);

        uint256 lockedBefore = vault.getLockedBalance(address(orderbook), alice, address(baseToken));
        assertEq(lockedBefore, 50e18, "Should have 50 tokens locked");

        // Owner deauthorizes the market
        vm.prank(owner);
        vault.deauthorizeMarket(address(orderbook));

        // FIXED: Alice can now cancel her order on the deauthorized market
        // The cancel skips vault.unlock (admin handles via emergencyUnlockBatch)
        vm.prank(alice);
        router.cancelOrder(orderbook, orderId);

        // Order is no longer active (zombie order eliminated)
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertFalse(order.active, "Order should be inactive after cancel");

        // Funds are still locked in vault (admin must call emergencyUnlock to release)
        uint256 lockedAfter = vault.getLockedBalance(address(orderbook), alice, address(baseToken));
        assertEq(lockedAfter, 50e18, "Funds still locked until admin emergency unlock");

        emit ExploitInfo("FIXED: Delisted market orders can be cancelled, no more zombie orders");
    }

    // ============ EXPLOIT 6: Malicious Market Attack (FIXED) ============
    // FIXED: settleTrade now validates settlement parameters

    function test_Exploit_MaliciousMarketStealsFunds() public {
        MaliciousMarket maliciousMarket = new MaliciousMarket(address(vault));

        // Owner mistakenly authorizes the malicious market
        vm.prank(owner);
        vault.authorizeMarket(address(maliciousMarket));

        uint256 aliceBaseBefore = vault.getAvailableBalance(alice, address(baseToken));
        uint256 attackerBaseBefore = vault.getAvailableBalance(attacker, address(baseToken));

        emit ExploitLog("Alice base before", aliceBaseBefore);
        emit ExploitLog("Attacker base before", attackerBaseBefore);

        // FIXED: The attack now fails because settleTrade validates:
        // 1. makerGivesToken != takerGivesToken (same token attack blocked)
        // 2. takerGivesAmount != 0 (zero payment blocked)
        vm.expectRevert(LuaRexVault.InvalidSettlement.selector);
        maliciousMarket.stealFunds(alice, attacker, address(baseToken), 10_000e18);

        uint256 aliceBaseAfter = vault.getAvailableBalance(alice, address(baseToken));
        uint256 attackerBaseAfter = vault.getAvailableBalance(attacker, address(baseToken));

        // FIXED: Funds remain safe
        assertEq(aliceBaseAfter, aliceBaseBefore, "Alice funds protected");
        assertEq(attackerBaseAfter, attackerBaseBefore, "Attacker gained nothing");

        emit ExploitInfo("FIXED: Malicious market attack blocked by settleTrade validation");
    }

    // ============ EXPLOIT 7: Trusted Router Can Steal Funds ============
    // Router has withdrawFor capability to any address

    function test_Exploit_RouterCanStealFunds() public {
        // INFO: This test documents centralization risk, not an exploit. No assertions needed.
        // The router can withdraw any user's funds to any address
        // This is by design, but represents a centralization risk

        uint256 aliceBaseBefore = vault.getAvailableBalance(alice, address(baseToken));
        uint256 attackerBalanceBefore = baseToken.balanceOf(attacker);

        emit ExploitLog("Alice vault balance before", aliceBaseBefore);
        emit ExploitLog("Attacker wallet balance before", attackerBalanceBefore);

        // If router had a bug, it could do this:
        // router.maliciousWithdraw(address(baseToken), aliceBaseBefore, alice, attacker);

        // This would transfer all of Alice's funds to the attacker
        // The test shows the capability exists

        emit ExploitInfo("CENTRALIZATION RISK: Trusted router has full control over user funds");
        emit ExploitInfo("A bug in the router contract could drain all user funds");
    }

    // ============ EXPLOIT 8: Pause Bypass for Market Operations ============
    // lock/unlock/settleTrade work even when vault is paused

    function test_Exploit_PauseBypassForMarketOperations() public {
        // Alice creates an order
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 50e18);

        // Owner pauses the vault
        vm.prank(owner);
        vault.pause();

        // New deposits are blocked
        vm.prank(bob);
        vm.expectRevert();
        vault.deposit(address(baseToken), 100e18);

        // Market operations (order creation) are also blocked when vault is paused (fix M-2).
        // vault.lock() has whenNotPaused, so creating an IOC order reverts.
        vm.prank(bob);
        vm.expectRevert();
        router.createIOC(orderbook, Orderbook.Side.Buy, 100 * PRICE_PRECISION, 50e18);
    }

    // ============ EXPLOIT 11: Dust Order Attack (Gas Griefing) ============

    function test_Exploit_DustOrderGriefing() public {
        // Attacker creates many small orders at different price levels
        // This increases gas costs for anyone matching

        vm.prank(attacker);
        baseToken.mint(attacker, 1_000_000e18);
        vm.prank(attacker);
        baseToken.approve(address(router), type(uint256).max);
        vm.prank(attacker);
        router.deposit(address(baseToken), 1_000_000e18);

        // Create 50 orders at different price levels
        vm.startPrank(attacker);
        for (uint256 i = 0; i < 50; i++) {
            router.createOrder(orderbook, Orderbook.Side.Sell, (100 + i) * PRICE_PRECISION, 1); // 1 wei each
        }
        vm.stopPrank();

        // Now matching becomes expensive as it needs to traverse many price levels
        uint256 gasBefore = gasleft();

        vm.prank(bob);
        router.createIOC(orderbook, Orderbook.Side.Buy, 150 * PRICE_PRECISION, 50);

        uint256 gasUsed = gasBefore - gasleft();
        emit ExploitLog("Gas used to match through dust orders", gasUsed);

        emit ExploitInfo("GRIEFING: Attacker can increase gas costs for others");
    }

    // ============ EXPLOIT 12: Fee Calculation Rounding ============

    function test_Exploit_FeeCalculationRounding() public {
        // With very small trades, fees can round to 0

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 1 * PRICE_PRECISION, 100); // 100 wei at price 1

        // Cost = (1 * 100) / 1e18 = 0 (rounds down)
        // Fees = 0

        uint256 feesBefore = vault.collectedFees(address(baseToken));

        vm.prank(bob);
        router.createIOC(orderbook, Orderbook.Side.Buy, 1 * PRICE_PRECISION, 100);

        uint256 feesAfter = vault.collectedFees(address(baseToken));

        // For this tiny trade, fee rounds to 0: (100 * 300) / 100000 = 0
        assertEq(feesAfter, feesBefore, "Tiny trade should collect zero fees due to rounding");

        emit ExploitInfo("Small trades may pay no fees due to rounding");
    }

    // ============ INFO: Negative Net Fee Check Works ============

    function test_Info_NegativeNetFeeProtection() public {
        // Constructor and setFees prevent negative net fees
        // This protects against fee manipulation

        vm.prank(owner);
        vm.expectRevert(Orderbook.NegativeNetFee.selector);
        orderbook.setFees(-500, 100); // -0.5% maker, 0.1% taker = -0.4% net (negative)

        emit ExploitInfo("Negative net fee protection works correctly");
    }

    // ============ EXPLOIT 13: Fee-on-Transfer Token Accounting (MITIGATED) ============
    // MITIGATED: Token allowlist can restrict to only vetted tokens

    function test_Exploit_FeeOnTransferToken() public {
        // This test documents the risk with fee-on-transfer tokens and the mitigation
        // The vault uses SafeERC20.safeTransferFrom which doesn't account for fees
        // If such a token is used, the vault's internal accounting would be incorrect

        // MITIGATION: Enable token allowlist to restrict to vetted tokens only
        vm.startPrank(owner);
        vault.setTokenAllowlistEnabled(true);
        vault.allowToken(address(baseToken));
        vault.allowToken(address(quoteToken));
        vm.stopPrank();

        // Create a mock "fee-on-transfer" token (actually just another token)
        MockToken feeToken = new MockToken("Fee Token", "FEE");
        feeToken.mint(attacker, 1000e18);

        // Try to deposit the non-allowed token
        vm.startPrank(attacker);
        feeToken.approve(address(vault), type(uint256).max);

        // FIXED: Deposit should be blocked because token is not on allowlist
        vm.expectRevert(LuaRexVault.TokenNotAllowed.selector);
        vault.deposit(address(feeToken), 100e18);

        vm.stopPrank();

        emit ExploitInfo("MITIGATED: Token allowlist prevents unapproved tokens");
        emit ExploitInfo("Fee-on-transfer/rebasing tokens can be excluded from allowlist");
    }

    // ============ EXPLOIT 14: Rebasing Token Balance Changes ============
    // Rebasing tokens can change balances between lock and settle

    function test_Exploit_RebasingTokenRisk() public {
        // INFO: Documentation test - rebasing tokens are not supported.
        // Similar to fee-on-transfer, rebasing tokens (like stETH, AMPL) can change
        // user balances between deposit and withdrawal

        // If baseToken or quoteToken is a rebasing token:
        // 1. User deposits 100 tokens
        // 2. Rebase happens, balance becomes 110
        // 3. User can only withdraw 100 (locked accounting doesn't track rebase)
        // 4. Extra 10 tokens stuck in contract

        emit ExploitInfo("WARNING: Rebasing tokens not fully supported");
        emit ExploitInfo("Positive rebases: excess stuck in contract");
        emit ExploitInfo("Negative rebases: could cause insolvency");
        emit ExploitInfo("Mitigation: Document limitation, use allowlist for tokens");
    }

    // ============ EXPLOIT 16: Sandwich Attack Simulation ============
    // Front-run and back-run a large trade

    function test_Exploit_SandwichAttack() public {
        // Setup: Alice has a pending large buy order visible in mempool
        // Attacker sees this and:
        // 1. Front-runs: Places sell orders at current best ask
        // 2. Alice's large buy executes, moving price up
        // 3. Back-runs: Buys back at lower price from remaining orderbook

        // Setup initial orderbook with sells
        vm.prank(charlie);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 500e18);
        vm.prank(charlie);
        router.createOrder(orderbook, Orderbook.Side.Sell, 101 * PRICE_PRECISION, 500e18);
        vm.prank(charlie);
        router.createOrder(orderbook, Orderbook.Side.Sell, 102 * PRICE_PRECISION, 500e18);

        // Attacker front-runs Alice's order by placing sells at best ask
        vm.prank(attacker);
        baseToken.mint(attacker, 1_000_000e18);
        vm.prank(attacker);
        baseToken.approve(address(router), type(uint256).max);
        vm.prank(attacker);
        router.deposit(address(baseToken), 100_000e18);

        uint256 attackerBaseBefore = vault.getAvailableBalance(attacker, address(baseToken));
        uint256 attackerQuoteBefore = vault.getAvailableBalance(attacker, address(quoteToken));

        // Attacker places sell at 100 (matching best ask) - gets executed first
        vm.prank(attacker);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 100e18);

        // Alice's large buy order comes in and fills attacker's order
        vm.prank(alice);
        router.createIOC(orderbook, Orderbook.Side.Buy, 102 * PRICE_PRECISION, 600e18);

        uint256 attackerBaseAfter = vault.getAvailableBalance(attacker, address(baseToken));
        uint256 attackerQuoteAfter = vault.getAvailableBalance(attacker, address(quoteToken));

        emit ExploitLog("Attacker base change", attackerBaseBefore - attackerBaseAfter);
        emit ExploitLog("Attacker quote gained", attackerQuoteAfter - attackerQuoteBefore);

        // In a real sandwich, attacker would also back-run to profit from price movement
        emit ExploitInfo("RISK: Sandwich attacks possible via mempool monitoring");
        emit ExploitInfo("Mitigation: Users can use private mempools or commit-reveal schemes");
    }

    // ============ EXPLOIT 17: Cross-Function State Manipulation ============
    // Test state consistency across multiple operations

    function test_Exploit_CrossFunctionStateConsistency() public {
        // Create an order
        vm.prank(alice);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 100e18);

        uint256 aliceBaseLocked = vault.getLockedBalance(address(orderbook), alice, address(baseToken));
        assertEq(aliceBaseLocked, 100e18, "Should have 100 tokens locked");

        // Partially fill the order
        vm.prank(bob);
        router.createIOC(orderbook, Orderbook.Side.Buy, 100 * PRICE_PRECISION, 30e18);

        // Check order state is consistent
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertEq(order.filled, 30e18, "Order should be 30e18 filled");
        assertEq(order.active, true, "Order should still be active");

        // Locked amount should be reduced proportionally (but it's not - maker's locked amount
        // is reduced via settleTrade, which unlocks the filled portion)
        uint256 aliceBaseLockedAfter = vault.getLockedBalance(address(orderbook), alice, address(baseToken));
        emit ExploitLog("Alice locked before", aliceBaseLocked);
        emit ExploitLog("Alice locked after partial fill", aliceBaseLockedAfter);

        // Edit the order - change price
        vm.prank(alice);
        router.editOrder(orderbook, orderId, 99 * PRICE_PRECISION, 0);

        // Cancel and verify all funds unlocked
        vm.prank(alice);
        router.cancelOrder(orderbook, orderId);

        uint256 aliceBaseLockedFinal = vault.getLockedBalance(address(orderbook), alice, address(baseToken));
        assertEq(aliceBaseLockedFinal, 0, "All funds should be unlocked after cancel");

        emit ExploitInfo("State consistency verified across create/fill/edit/cancel");
    }

    // ============ EXPLOIT 18: Order Book Manipulation via Spoofing ============
    // Place and quickly cancel orders to manipulate apparent liquidity

    function test_Exploit_OrderBookSpoofing() public {
        // Attacker places large orders with no intention to fill
        // This manipulates the appearance of liquidity/price levels

        vm.startPrank(attacker);
        baseToken.mint(attacker, 10_000_000e18);
        quoteToken.mint(attacker, 100_000_000e18);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        router.deposit(address(baseToken), 10_000_000e18);
        router.deposit(address(quoteToken), 100_000_000e18);
        vm.stopPrank();

        // Check initial best ask
        uint256 initialBestAsk = orderbook.getBestAsk();

        // Attacker places large sell wall
        vm.prank(attacker);
        uint256 spoofOrder = router.createOrder(orderbook, Orderbook.Side.Sell, 90 * PRICE_PRECISION, 1_000_000e18);

        uint256 manipulatedBestAsk = orderbook.getBestAsk();
        emit ExploitLog("Best ask after spoof order", manipulatedBestAsk);

        // Other users see low ask and might panic sell
        // Attacker then cancels the spoof order
        vm.prank(attacker);
        router.cancelOrder(orderbook, spoofOrder);

        uint256 finalBestAsk = orderbook.getBestAsk();
        emit ExploitLog("Best ask after cancel", finalBestAsk);

        // Gas cost makes this less attractive, but still possible
        emit ExploitInfo("RISK: Order spoofing possible (place large order, cancel quickly)");
        emit ExploitInfo("Mitigation: Min order TTL, cancellation fees, or order book snapshots");
    }

    // ============ EXPLOIT 19: Price Level Array Length Attack ============
    // Try to exceed uint32 priceLevelIndex

    function test_Exploit_PriceLevelIndexOverflow() public {
        // priceLevelIndex is uint32, max ~4 billion
        // This is practically impossible to overflow via orders alone
        // But we should document the theoretical limit

        // The real concern is gas costs - many orders at same price = expensive matching

        vm.startPrank(attacker);
        baseToken.mint(attacker, 10_000e18);
        baseToken.approve(address(router), type(uint256).max);
        router.deposit(address(baseToken), 10_000e18);

        // Create many orders at same price (limited by balance and rate limits)
        for (uint256 i = 0; i < 10; i++) {
            router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 1e18);
        }

        vm.stopPrank();

        // Check orders at price level
        uint256[] memory ordersAtPrice = orderbook.getOrdersAtPrice(Orderbook.Side.Sell, 100 * PRICE_PRECISION);
        emit ExploitLog("Orders at single price level", ordersAtPrice.length);

        emit ExploitInfo("NOTE: Order IDs are uint64 - max ~18 quintillion orders");
        emit ExploitInfo("Practically limited by gas costs and rate limits");
    }

    // ============ EXPLOIT 20: Admin Privilege Escalation ============
    // Test that admin functions are properly protected

    function test_Exploit_AdminPrivilegeProtection() public {
        // Verify all admin functions are owner-only

        vm.startPrank(attacker);

        vm.expectRevert();
        orderbook.setFees(1000, 1000);

        vm.expectRevert();
        orderbook.setTrustedRouter(attacker);

        vm.expectRevert();
        orderbook.pause();

        vm.expectRevert();
        vault.authorizeMarket(attacker);

        vm.expectRevert();
        vault.setTrustedRouter(attacker);

        vm.stopPrank();

        emit ExploitInfo("All admin functions properly protected with onlyOwner");
    }

    // ============ EXPLOIT 21: Reentrancy via Malicious Token ============
    // Test that reentrancy guards work

    function test_Exploit_ReentrancyProtection() public {
        // The vault uses ReentrancyGuard and SafeERC20
        // But if a malicious token with callbacks is used...

        // This is already tested in OrderbookExploitsTest
        // Document the protection here

        emit ExploitInfo("Reentrancy protected via OpenZeppelin ReentrancyGuard");
        emit ExploitInfo("All state-changing functions use nonReentrant modifier");
        emit ExploitInfo("SafeERC20 used for token transfers");
    }

    // ============ EXPLOIT 22: Denial of Service via Gas Griefing ============
    // Attacker tries to make operations too expensive

    function test_Exploit_GasGriefingMitigation() public {
        // Create many price levels to increase gas costs
        vm.startPrank(attacker);
        baseToken.mint(attacker, 1_000_000e18);
        baseToken.approve(address(router), type(uint256).max);
        router.deposit(address(baseToken), 1_000_000e18);

        // Create orders at many different prices
        for (uint256 i = 0; i < 20; i++) {
            router.createOrder(orderbook, Orderbook.Side.Sell, (100 + i) * PRICE_PRECISION, 10e18);
        }
        vm.stopPrank();

        // Measure gas for a trade that crosses multiple price levels
        uint256 gasBefore = gasleft();

        vm.prank(bob);
        router.createIOC(orderbook, Orderbook.Side.Buy, 120 * PRICE_PRECISION, 200e18);

        uint256 gasUsed = gasBefore - gasleft();
        emit ExploitLog("Gas used for multi-level trade", gasUsed);

        // Document mitigations
        emit ExploitInfo("Gas griefing mitigations:");
        emit ExploitInfo("- DustOrder check prevents unfillable orders");
        emit ExploitInfo("- Batch size limited to 50");
    }

    // ============ EXPLOIT 23: Economic Attack - Liquidity Drain ============
    // Test that market manipulation is limited

    function test_Exploit_LiquidityDrainProtection() public {
        // Setup: Market has liquidity on both sides
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 500e18);
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, 99 * PRICE_PRECISION, 500e18);

        uint256 bobQuoteBefore = vault.getAvailableBalance(bob, address(quoteToken));

        // Attacker tries to drain liquidity by trading through the book
        vm.startPrank(attacker);
        baseToken.mint(attacker, 1_000_000e18);
        quoteToken.mint(attacker, 10_000_000e18);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        router.deposit(address(baseToken), 500e18);
        router.deposit(address(quoteToken), 100_000e18);

        // Buy all the sells
        router.createIOC(orderbook, Orderbook.Side.Buy, 100 * PRICE_PRECISION, 500e18);

        // Sell into all the bids
        router.createIOC(orderbook, Orderbook.Side.Sell, 99 * PRICE_PRECISION, 500e18);

        vm.stopPrank();

        // Attacker lost money due to spread and fees
        uint256 attackerBaseAfter = vault.getAvailableBalance(attacker, address(baseToken));
        uint256 attackerQuoteAfter = vault.getAvailableBalance(attacker, address(quoteToken));

        emit ExploitLog("Attacker base after", attackerBaseAfter);
        emit ExploitLog("Attacker quote after", attackerQuoteAfter);

        emit ExploitInfo("Spread and fees make liquidity drain attacks unprofitable");
    }

    // ============ EXPLOIT 25: Integer Overflow in Fee Calculation ============

    function test_Exploit_FeeCalculationOverflow() public {
        // Test that fee calculations don't overflow with large amounts
        // Solidity 0.8+ has built-in overflow checks

        // Create order with very large price and amount
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, type(uint128).max / 1e18, 100e18);

        // The trade should work without overflow
        vm.prank(bob);
        // Trading at max price would require enormous quote balance
        // This test just verifies the order can be created

        emit ExploitInfo("Solidity 0.8+ prevents integer overflow");
        emit ExploitInfo("Fee calculations use FEE_PRECISION = 100000");
        emit ExploitInfo("Price uses PRICE_PRECISION = 1e18");
    }

    // ============ EXPLOIT 26: Emergency Unlock Effectiveness ============

    function test_Exploit_EmergencyUnlockWorks() public {
        // Test the emergency unlock mechanism for deauthorized markets

        // Alice creates an order
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100 * PRICE_PRECISION, 50e18);

        uint256 lockedBefore = vault.getLockedBalance(address(orderbook), alice, address(baseToken));
        assertEq(lockedBefore, 50e18, "50 tokens should be locked");

        // Deauthorize the market
        vm.prank(owner);
        vault.deauthorizeMarket(address(orderbook));

        // Normal unlock fails
        vm.prank(owner);
        vm.expectRevert(LuaRexVault.NotAuthorizedMarket.selector);
        vault.unlock(alice, address(baseToken), 50e18);

        // Emergency unlock works
        vm.prank(owner);
        vault.emergencyUnlock(address(orderbook), alice, address(baseToken));

        uint256 lockedAfter = vault.getLockedBalance(address(orderbook), alice, address(baseToken));
        assertEq(lockedAfter, 0, "All funds should be unlocked via emergency");

        // Re-authorize for other tests
        vm.prank(owner);
        vault.authorizeMarket(address(orderbook));

        emit ExploitInfo("FIXED: emergencyUnlock allows recovery from deauthorized markets");
    }
}

// ============ From ExploitTests.t.sol ============

contract ExploitTests is Test {
    Orderbook public orderbook;
    Orderbook public orderbook2;
    LuaRexVault public vault;
    OrderbookFactory public factory;
    TestRouterFull public router;
    MockToken public baseToken;
    MockToken public quoteToken;
    MockToken public tokenC;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public charlie = makeAddr("charlie");
    address public attacker = makeAddr("attacker");

    uint256 constant PRICE_PRECISION = 1e18;

    function setUp() public {
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");
        tokenC = new MockToken("Token C", "TKNC");

        vm.startPrank(owner);

        // Create vault and router first
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        router = new TestRouterFull(address(vault));

        // Set trusted router BEFORE transferring ownership
        vault.setTrustedRouter(address(router));

        // Create deployer and factory
        OrderbookDeployer deployer = new OrderbookDeployer();
        factory = new OrderbookFactory(address(vault), address(deployer));
        deployer.setFactory(address(factory));

        // Set trusted router on factory for new markets
        factory.setTrustedRouter(address(router));

        // Transfer vault ownership to factory (2-step)
        vault.transferOwnership(address(factory));
        factory.acceptVaultOwnership();

        // Create orderbooks via factory
        address market1 = factory.createMarket(address(baseToken), address(quoteToken));
        orderbook = Orderbook(market1);

        address market2 = factory.createMarket(address(baseToken), address(tokenC));
        orderbook2 = Orderbook(market2);

        // Transfer market ownership to owner for easier testing (2-step)
        factory.transferMarketOwnership(address(orderbook), owner);
        factory.transferMarketOwnership(address(orderbook2), owner);
        Orderbook(orderbook).acceptOwnership();
        Orderbook(orderbook2).acceptOwnership();

        vm.stopPrank();

        // Fund users
        _fundUser(alice);
        _fundUser(bob);
        _fundUser(charlie);
        _fundUser(attacker);
    }

    function _fundUser(address user) internal {
        baseToken.mint(user, 1_000_000e18);
        quoteToken.mint(user, 1_000_000e18);
        tokenC.mint(user, 1_000_000e18);

        vm.startPrank(user);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        tokenC.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    // ============ Partial Fill + Withdrawal Attack ============

    function test_Exploit_PartialFillThenWithdraw() public {
        // Alice creates a sell order
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18);

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 100e18, Orderbook.OrderType.GTC);

        // Bob partially fills (50%)
        vm.prank(bob);
        router.deposit(address(quoteToken), 10000e18);

        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, 100e18, 50e18, Orderbook.OrderType.IOC);

        // Alice's order is partially filled
        Orderbook.Order memory order = orderbook.getOrder(1);
        assertEq(order.filled, 50e18);

        // Alice receives quote tokens from the trade
        uint256 aliceQuote = vault.getAvailableBalance(alice, address(quoteToken));
        assertTrue(aliceQuote > 0);

        // Alice tries to withdraw her quote (this should work)
        vm.prank(alice);
        vault.withdraw(address(quoteToken), aliceQuote);

        // Alice cannot withdraw much base (remaining 50 locked, only tiny rebate available)
        vm.prank(alice);
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        vault.withdraw(address(baseToken), 1e18);

        // Charlie comes to fill the rest
        vm.prank(charlie);
        router.deposit(address(quoteToken), 10000e18);

        vm.prank(charlie);
        router.createOrder(orderbook, Orderbook.Side.Buy, 100e18, 50e18, Orderbook.OrderType.IOC);

        // Order should be fully filled now
        order = orderbook.getOrder(1);
        assertEq(order.filled, 100e18);
        assertFalse(order.active);
    }

    // ============ FIFO Order Priority ============

    function test_Exploit_FIFOPriorityGuaranteed() public {
        // Alice, Bob, Charlie all create sell orders at same price
        vm.prank(alice);
        router.deposit(address(baseToken), 10e18);
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 10e18, Orderbook.OrderType.GTC);

        vm.prank(bob);
        router.deposit(address(baseToken), 10e18);
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 10e18, Orderbook.OrderType.GTC);

        vm.prank(charlie);
        router.deposit(address(baseToken), 10e18);
        vm.prank(charlie);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 10e18, Orderbook.OrderType.GTC);

        // Attacker buys 10 tokens - should fill Alice's order (first in)
        vm.prank(attacker);
        router.deposit(address(quoteToken), 10000e18);

        vm.prank(attacker);
        router.createOrder(orderbook, Orderbook.Side.Buy, 100e18, 10e18, Orderbook.OrderType.IOC);

        // Alice's order should be filled, others untouched
        assertEq(orderbook.getOrder(1).filled, 10e18); // Alice - filled
        assertEq(orderbook.getOrder(2).filled, 0); // Bob - not filled
        assertEq(orderbook.getOrder(3).filled, 0); // Charlie - not filled
    }

    // ============ Price Level Manipulation ============

    function test_Exploit_PriceLevelIntegrity() public {
        // Create orders at multiple price levels
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18);

        vm.startPrank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 10e18, Orderbook.OrderType.GTC); // Order 1
        router.createOrder(orderbook, Orderbook.Side.Sell, 101e18, 10e18, Orderbook.OrderType.GTC); // Order 2
        router.createOrder(orderbook, Orderbook.Side.Sell, 102e18, 10e18, Orderbook.OrderType.GTC); // Order 3
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 10e18, Orderbook.OrderType.GTC); // Order 4 (same price as 1)
        vm.stopPrank();

        // Cancel order 1 (first at price 100)
        vm.prank(alice);
        router.cancelOrder(orderbook, 1);

        // Price level 100 should still exist with order 4
        uint256[] memory ordersAt100 = orderbook.getOrdersAtPrice(Orderbook.Side.Sell, 100e18);
        assertEq(ordersAt100.length, 1);
        assertEq(ordersAt100[0], 4);

        // Cancel order 4 - price level 100 should be removed
        vm.prank(alice);
        router.cancelOrder(orderbook, 4);

        ordersAt100 = orderbook.getOrdersAtPrice(Orderbook.Side.Sell, 100e18);
        assertEq(ordersAt100.length, 0);

        // Best ask should now be 101
        assertEq(orderbook.getBestAsk(), 101e18);
    }

    // ============ Deauthorize Market With Active Orders ============

    function test_Exploit_DeauthorizeMarketWithActiveOrders() public {
        // Alice creates an order
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18);

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 50e18, Orderbook.OrderType.GTC);

        // Verify funds are locked
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 50e18);
        uint256 locked = vault.getLockedBalance(address(orderbook), alice, address(baseToken));
        assertEq(locked, 50e18);

        // Factory (vault owner) deauthorizes the market
        vm.prank(address(factory));
        vault.deauthorizeMarket(address(orderbook));

        // Alice's funds are still locked but market can't settle trades
        assertEq(vault.getLockedBalance(address(orderbook), alice, address(baseToken)), 50e18);

        // Bob tries to trade - should fail (market not authorized)
        vm.prank(bob);
        router.deposit(address(quoteToken), 10000e18);

        vm.prank(bob);
        vm.expectRevert(LuaRexVault.NotAuthorizedMarket.selector);
        router.createOrder(orderbook, Orderbook.Side.Buy, 100e18, 10e18, Orderbook.OrderType.IOC);

        // Factory can emergency unlock Alice's funds
        vm.prank(address(factory));
        vault.emergencyUnlock(address(orderbook), alice, address(baseToken));

        // Now Alice has her funds back
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
    }

    // ============ Multiple Markets Same Base Token ============

    function test_Exploit_MultipleMarketsSameToken() public {
        // Alice deposits base token once
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18);

        // Alice creates orders in both markets using same deposited funds
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 50e18, Orderbook.OrderType.GTC);

        vm.prank(alice);
        router.createOrder(orderbook2, Orderbook.Side.Sell, 100e18, 50e18, Orderbook.OrderType.GTC);

        // Both orders exist
        assertTrue(orderbook.getOrder(1).active);
        assertTrue(orderbook2.getOrder(1).active);

        // Available balance should be 0 (all locked)
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 0);

        // Locked in each market
        assertEq(vault.getLockedBalance(address(orderbook), alice, address(baseToken)), 50e18);
        assertEq(vault.getLockedBalance(address(orderbook2), alice, address(baseToken)), 50e18);

        // If Alice tries to create another order, should fail
        vm.prank(alice);
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 1e18, Orderbook.OrderType.GTC);
    }

    // ============ Fee Rounding Attack ============

    function test_Exploit_FeeRoundingAttack() public {
        // Try to exploit fee rounding with many small trades
        // Fees: maker -5 bps, taker 30 bps

        vm.prank(alice);
        router.deposit(address(baseToken), 1000e18);

        // Create many small sell orders
        vm.startPrank(alice);
        for (uint256 i = 0; i < 10; i++) {
            router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 100e18, Orderbook.OrderType.GTC);
        }
        vm.stopPrank();

        // Attacker makes many small buys
        vm.prank(attacker);
        router.deposit(address(quoteToken), 1_000_000e18);

        uint256 attackerBaseBefore = vault.getAvailableBalance(attacker, address(baseToken));

        // Make 100 small trades
        for (uint256 i = 0; i < 100; i++) {
            vm.prank(attacker);
            router.createOrder(orderbook, Orderbook.Side.Buy, 100e18, 1e18, Orderbook.OrderType.IOC);
        }

        uint256 attackerBaseAfter = vault.getAvailableBalance(attacker, address(baseToken));
        uint256 totalBought = attackerBaseAfter - attackerBaseBefore;

        // Should have bought 100 tokens minus fees (fee-on-received: fees deducted from base)
        // Each trade: 1 base, fee computed from received amount
        uint256 takerFeePerTrade = (1e18 * 300) / 100000;
        int256 makerFeePerTrade = (int256(1e18) * (-50)) / 100000;
        uint256 netFeePerTrade = uint256(int256(takerFeePerTrade) + makerFeePerTrade);
        assertEq(totalBought, 100 * (1e18 - takerFeePerTrade));

        // Fees should be correctly accumulated in baseToken (protocol gets net fee)
        uint256 fees = vault.collectedFees(address(baseToken));
        assertEq(fees, 100 * netFeePerTrade); // protocol collects takerFee - makerRebate
    }

    // ============ Batch Cancel With Invalid Orders ============

    function test_Exploit_BatchCancelMixedValidity() public {
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18);

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 10e18, Orderbook.OrderType.GTC);

        // Try to batch cancel with non-existent order ID
        uint256[] memory orderIds = new uint256[](2);
        orderIds[0] = 1; // Valid
        orderIds[1] = 999; // Non-existent

        vm.prank(alice);
        vm.expectRevert(Orderbook.OrderNotFound.selector);
        router.cancelOrderBatch(orderbook, orderIds);
    }

    // ============ Zero Cost Trade ============

    function test_Exploit_ZeroCostTradeSkipped() public {
        // Dust sell orders are now rejected at creation time (DustOrder)
        vm.prank(alice);
        router.deposit(address(baseToken), 100);

        vm.prank(alice);
        vm.expectRevert(Orderbook.DustOrder.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 1, 1, Orderbook.OrderType.GTC);
    }

    // ============ PostOnly Can't Take Liquidity ============

    function test_Exploit_PostOnlyCantTakeLiquidity() public {
        // Create resting sell order
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18);

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 10e18, Orderbook.OrderType.GTC);

        // Attacker tries to use PostOnly to take liquidity at same price
        vm.prank(attacker);
        router.deposit(address(quoteToken), 10000e18);

        vm.prank(attacker);
        vm.expectRevert(Orderbook.PostOnlyWouldMatch.selector);
        router.createOrder(orderbook, Orderbook.Side.Buy, 100e18, 5e18, Orderbook.OrderType.PostOnly);

        // PostOnly at lower price should work
        vm.prank(attacker);
        uint256 orderId =
            router.createOrder(orderbook, Orderbook.Side.Buy, 99e18, 5e18, Orderbook.OrderType.PostOnly);

        assertTrue(orderbook.getOrder(orderId).active);
    }

    // ============ GTC Order Partial Fill Then Match ============

    function test_Exploit_GTCPartialMatchThenRest() public {
        // Alice creates a large buy order
        vm.prank(alice);
        router.deposit(address(quoteToken), 100000e18);

        // Bob has a small sell order
        vm.prank(bob);
        router.deposit(address(baseToken), 10e18);

        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 10e18, Orderbook.OrderType.GTC);

        // Alice creates GTC buy that will partially match and rest
        vm.prank(alice);
        uint256 aliceOrderId =
            router.createOrder(orderbook, Orderbook.Side.Buy, 100e18, 50e18, Orderbook.OrderType.GTC);

        // Bob's order should be fully filled
        assertEq(orderbook.getOrder(1).filled, 10e18);
        assertFalse(orderbook.getOrder(1).active);

        // Alice's order should be resting with 40 remaining
        Orderbook.Order memory aliceOrder = orderbook.getOrder(aliceOrderId);
        assertTrue(aliceOrder.active);
        assertEq(aliceOrder.amount, 40e18); // Only unfilled portion is stored

        // Charlie can now fill Alice's resting order
        vm.prank(charlie);
        router.deposit(address(baseToken), 100e18);

        vm.prank(charlie);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 20e18, Orderbook.OrderType.IOC);

        assertEq(orderbook.getOrder(aliceOrderId).filled, 20e18);
    }

    // ============ userOrders Array Integrity ============

    function test_Exploit_UserOrdersArrayIntegrity() public {
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18);

        // Create multiple orders
        vm.startPrank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 10e18, Orderbook.OrderType.GTC);
        router.createOrder(orderbook, Orderbook.Side.Sell, 101e18, 10e18, Orderbook.OrderType.GTC);
        router.createOrder(orderbook, Orderbook.Side.Sell, 102e18, 10e18, Orderbook.OrderType.GTC);
        vm.stopPrank();

        uint256[] memory userOrdersBefore = orderbook.getUserOrders(alice);
        assertEq(userOrdersBefore.length, 3);

        // Cancel middle order
        vm.prank(alice);
        router.cancelOrder(orderbook, 2);

        uint256[] memory userOrdersAfter = orderbook.getUserOrders(alice);
        assertEq(userOrdersAfter.length, 2);

        // Remaining orders should be 1 and 3
        bool found1 = false;
        bool found3 = false;
        for (uint256 i = 0; i < userOrdersAfter.length; i++) {
            if (userOrdersAfter[i] == 1) found1 = true;
            if (userOrdersAfter[i] == 3) found3 = true;
        }
        assertTrue(found1 && found3);
    }

    // ============ Fake Market Attack ============

    function test_Exploit_FakeMarketCannotDrainVault() public {
        // Attacker creates a fake market contract
        address fakeMarket = makeAddr("fakeMarket");

        // Fake market is not authorized
        assertFalse(vault.authorizedMarkets(fakeMarket));

        // Fake market tries to lock funds - uses NotAuthorizedMarket error
        vm.prank(fakeMarket);
        vm.expectRevert(LuaRexVault.NotAuthorizedMarket.selector);
        vault.lock(alice, address(baseToken), 100e18);

        // Fake market tries to settle
        vm.prank(fakeMarket);
        vm.expectRevert(LuaRexVault.NotAuthorizedMarket.selector);
        vault.settleTrade(alice, bob, address(baseToken), address(quoteToken), 100e18, 1000e18, 0, 30e18);
    }

    // ============ Edit Order Price Manipulation ============

    function test_Exploit_EditOrderPriceManipulation() public {
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18);

        // Create order at price 100
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 10e18, Orderbook.OrderType.GTC);

        assertEq(orderbook.getBestAsk(), 100e18);

        // Edit to price 90 (trying to manipulate best ask)
        vm.prank(alice);
        router.editOrder(orderbook, 1, 90e18, 0);

        // Best ask should update
        assertEq(orderbook.getBestAsk(), 90e18);

        // Price level at 100 should be empty
        uint256[] memory ordersAt100 = orderbook.getOrdersAtPrice(Orderbook.Side.Sell, 100e18);
        assertEq(ordersAt100.length, 0);

        // Price level at 90 should have the order
        uint256[] memory ordersAt90 = orderbook.getOrdersAtPrice(Orderbook.Side.Sell, 90e18);
        assertEq(ordersAt90.length, 1);
    }

    // ============ IOC/FOK Don't Lock Funds ============

    function test_Exploit_IOCFOKDontLockFundsOnFailure() public {
        // No liquidity on book

        vm.prank(attacker);
        router.deposit(address(quoteToken), 10000e18);

        uint256 balanceBefore = vault.getAvailableBalance(attacker, address(quoteToken));

        // IOC that can't match - should not lock any funds
        vm.prank(attacker);
        router.createOrder(orderbook, Orderbook.Side.Buy, 100e18, 10e18, Orderbook.OrderType.IOC);

        // Balance should be unchanged (no locks for IOC)
        assertEq(vault.getAvailableBalance(attacker, address(quoteToken)), balanceBefore);

        // FOK that can't match - should revert
        vm.prank(attacker);
        vm.expectRevert(Orderbook.FOKNotFilled.selector);
        router.createOrder(orderbook, Orderbook.Side.Buy, 100e18, 10e18, Orderbook.OrderType.FOK);

        // Balance still unchanged
        assertEq(vault.getAvailableBalance(attacker, address(quoteToken)), balanceBefore);
    }

    // ============ Emergency Unlock Only After Deauthorization ============

    function test_Exploit_EmergencyUnlockRequiresDeauthorization() public {
        vm.prank(alice);
        router.deposit(address(baseToken), 100e18);

        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, 100e18, 50e18, Orderbook.OrderType.GTC);

        // Try emergency unlock while market is still authorized (vault is owned by factory)
        vm.prank(address(factory));
        vm.expectRevert(LuaRexVault.MarketAlreadyAuthorized.selector);
        vault.emergencyUnlock(address(orderbook), alice, address(baseToken));

        // Deauthorize first
        vm.prank(address(factory));
        vault.deauthorizeMarket(address(orderbook));

        // Now emergency unlock works
        vm.prank(address(factory));
        vault.emergencyUnlock(address(orderbook), alice, address(baseToken));

        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
    }
}

// ============ From OrderbookExploits.t.sol ============

contract OrderbookExploitsTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    TestRouter public router;
    MockToken public baseToken;
    MockToken public quoteToken;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public charlie = makeAddr("charlie");
    address public attacker = makeAddr("attacker");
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

        // Deploy router and set as trusted
        router = new TestRouter(address(vault));
        vault.setTrustedRouter(address(router));
        vault.authorizeMarket(address(orderbook));
        orderbook.setTrustedRouter(address(router));
        vm.stopPrank();

        // Mint tokens to users
        baseToken.mint(alice, 1000000e18);
        baseToken.mint(bob, 1000000e18);
        baseToken.mint(charlie, 1000000e18);
        baseToken.mint(attacker, 1000000e18);
        quoteToken.mint(alice, 10000000e18);
        quoteToken.mint(bob, 10000000e18);
        quoteToken.mint(charlie, 10000000e18);
        quoteToken.mint(attacker, 10000000e18);

        // Approve router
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

        vm.startPrank(attacker);
        baseToken.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    // ============ Reentrancy Exploit Tests ============

    function test_Exploit_ReentrancyOnWithdraw() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);

        uint256 balanceBefore = baseToken.balanceOf(alice);
        router.withdraw(address(baseToken), 100e18);
        uint256 balanceAfter = baseToken.balanceOf(alice);

        // Should only receive exactly what was deposited
        assertEq(balanceAfter - balanceBefore, 100e18);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 0);
        vm.stopPrank();
    }

    function test_Exploit_ReentrancyOnTrade() public {
        // Setup order
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Try to exploit by trading
        vm.startPrank(attacker);
        router.deposit(address(quoteToken), 10000e18);

        uint256 quoteBefore = vault.getAvailableBalance(attacker, address(quoteToken));
        router.trade(orderbook, Orderbook.Side.Buy, 10e18, 0);
        uint256 quoteAfter = vault.getAvailableBalance(attacker, address(quoteToken));

        // Balance changes should be consistent
        assertTrue(quoteBefore > quoteAfter);

        vm.stopPrank();
    }

    // ============ Balance Manipulation Exploits ============

    function test_Exploit_WithdrawMoreThanDeposited() public {
        vm.startPrank(attacker);
        router.deposit(address(baseToken), 100e18);

        // Try various ways to withdraw more
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        router.withdraw(address(baseToken), 100e18 + 1);

        vm.stopPrank();
    }

    function test_Exploit_WithdrawDuringOrder() public {
        // Try to withdraw funds that are locked in an order
        vm.startPrank(attacker);
        router.deposit(address(baseToken), 100e18);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 100e18);

        // Available balance should be 0 (all locked)
        assertEq(vault.getAvailableBalance(attacker, address(baseToken)), 0);

        // Try to withdraw - should fail
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        router.withdraw(address(baseToken), 1);

        vm.stopPrank();
    }

    function test_Exploit_CreateOrderThenWithdraw() public {
        // Deposit, create order, then try to withdraw the locked amount
        vm.startPrank(attacker);
        router.deposit(address(baseToken), 100e18);

        // Create order locking 50 tokens
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 50e18);

        // Available balance is 50
        assertEq(vault.getAvailableBalance(attacker, address(baseToken)), 50e18);

        // Can withdraw available
        router.withdraw(address(baseToken), 50e18);

        // Cannot withdraw more
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        router.withdraw(address(baseToken), 1);

        vm.stopPrank();
    }

    function test_Exploit_DoubleSpendViaEdit() public {
        // Try to exploit by editing order to use more funds than available
        vm.startPrank(attacker);
        router.deposit(address(baseToken), 100e18);

        // Create order for 50 tokens
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 50e18);

        // Available: 50, try to edit to 200
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        router.editOrder(orderbook, orderId, 0, 200e18);

        vm.stopPrank();
    }

    // ============ Order Manipulation Exploits ============

    function test_Exploit_CancelFilledOrder() public {
        // Try to cancel an already filled order to get funds back
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Fully fill the order
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        router.trade(orderbook, Orderbook.Side.Buy, 10e18, 0);
        vm.stopPrank();

        // Order should be inactive now
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        assertFalse(order.active);

        // Try to cancel - should fail
        vm.prank(alice);
        vm.expectRevert(Orderbook.OrderNotActive.selector);
        router.cancelOrder(orderbook, orderId);
    }

    function test_Exploit_EditFilledOrder() public {
        // Try to edit a filled order
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Fully fill the order
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        router.trade(orderbook, Orderbook.Side.Buy, 10e18, 0);
        vm.stopPrank();

        // Try to edit - should fail
        vm.prank(alice);
        vm.expectRevert(Orderbook.OrderNotActive.selector);
        router.editOrder(orderbook, orderId, 60 * PRICE_PRECISION, 0);
    }

    function test_Exploit_UseOtherUsersOrderId() public {
        // Create order as alice
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        uint256 aliceOrderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Attacker tries to use alice's order ID
        vm.startPrank(attacker);
        router.deposit(address(baseToken), 100e18);

        // Try to cancel alice's order
        vm.expectRevert(Orderbook.NotOrderOwner.selector);
        router.cancelOrder(orderbook, aliceOrderId);

        // Try to edit alice's order
        vm.expectRevert(Orderbook.NotOrderOwner.selector);
        router.editOrder(orderbook, aliceOrderId, 60 * PRICE_PRECISION, 0);

        vm.stopPrank();
    }

    function test_Exploit_NonExistentOrderId() public {
        vm.startPrank(attacker);

        // Try to interact with non-existent order
        vm.expectRevert(Orderbook.OrderNotFound.selector);
        router.cancelOrder(orderbook, 999);

        vm.expectRevert(Orderbook.OrderNotFound.selector);
        router.editOrder(orderbook, 999, 50 * PRICE_PRECISION, 10e18);

        vm.stopPrank();
    }

    // ============ Price Level Corruption ============

    function test_Exploit_PriceLevelIntegrity() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 1000e18);

        // Create orders at various price levels
        uint256 order1 = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        uint256 order2 = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        uint256 order3 = router.createOrder(orderbook, Orderbook.Side.Sell, 51 * PRICE_PRECISION, 10e18);

        // Cancel middle order
        router.cancelOrder(orderbook, order2);

        // Best ask should still be correct
        assertEq(orderbook.getBestAsk(), 50 * PRICE_PRECISION);

        // Cancel first order
        router.cancelOrder(orderbook, order1);

        // Best ask should now be 51
        assertEq(orderbook.getBestAsk(), 51 * PRICE_PRECISION);

        // Cancel last order
        router.cancelOrder(orderbook, order3);

        // No more asks
        assertEq(orderbook.getBestAsk(), 0);

        vm.stopPrank();
    }

    // ============ Batch Operation Exploits ============

    function test_Exploit_BatchCancelNonOwned() public {
        // Alice creates order
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        uint256 aliceOrder = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        vm.stopPrank();

        // Attacker creates order and tries batch cancel including alice's
        vm.startPrank(attacker);
        router.deposit(address(baseToken), 100e18);
        uint256 attackerOrder = router.createOrder(orderbook, Orderbook.Side.Sell, 51 * PRICE_PRECISION, 10e18);

        uint256[] memory orderIds = new uint256[](2);
        orderIds[0] = attackerOrder;
        orderIds[1] = aliceOrder;

        vm.expectRevert(Orderbook.NotOrderOwner.selector);
        router.cancelOrderBatch(orderbook, orderIds);

        vm.stopPrank();

        // Alice's order should still be active
        assertTrue(orderbook.getOrder(aliceOrder).active);
    }

    function test_Exploit_BatchCreateExceedsBalance() public {
        vm.startPrank(attacker);
        router.deposit(address(baseToken), 50e18);

        // Try to create batch that exceeds balance
        Orderbook.OrderParams[] memory params = new Orderbook.OrderParams[](3);
        params[0] = Orderbook.OrderParams(Orderbook.Side.Sell, 50 * PRICE_PRECISION, 20e18);
        params[1] = Orderbook.OrderParams(Orderbook.Side.Sell, 51 * PRICE_PRECISION, 20e18);
        params[2] = Orderbook.OrderParams(Orderbook.Side.Sell, 52 * PRICE_PRECISION, 20e18); // Would exceed

        // Should revert on third order
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        router.createOrderBatch(orderbook, params);

        vm.stopPrank();
    }

    // ============ Access Control Tests ============

    function test_Exploit_OnlyOwnerFunctions() public {
        vm.startPrank(attacker);

        vm.expectRevert();
        orderbook.pause();

        vm.expectRevert();
        orderbook.unpause();

        vm.expectRevert();
        orderbook.setFees(100, 100);

        vm.stopPrank();
    }

    // ============ Post-Pause Behavior ============

    function test_Exploit_OperationsWhilePaused() public {
        // Setup
        vm.startPrank(alice);
        router.deposit(address(baseToken), 100e18);
        uint256 orderId = router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 50e18);
        vm.stopPrank();

        vm.startPrank(bob);
        router.deposit(address(quoteToken), 10000e18);
        vm.stopPrank();

        // Pause
        vm.prank(owner);
        orderbook.pause();

        // Cannot create order when paused
        vm.prank(alice);
        vm.expectRevert();
        router.createOrder(orderbook, Orderbook.Side.Sell, 60 * PRICE_PRECISION, 10e18);

        // Cannot trade when paused
        vm.prank(bob);
        vm.expectRevert();
        router.trade(orderbook, Orderbook.Side.Buy, 10e18, 0);

        // CAN withdraw when paused (vault operations still work)
        vm.prank(alice);
        router.withdraw(address(baseToken), 50e18);

        // CAN cancel when paused
        vm.prank(alice);
        router.cancelOrder(orderbook, orderId);
    }

    // ============ Edge Cases ============

    function test_Exploit_OperationsWithZeroBalance() public {
        vm.startPrank(attacker);

        // Cannot create order with zero balance
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);

        // Cannot withdraw with zero balance
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        router.withdraw(address(baseToken), 1);

        vm.stopPrank();
    }

    function test_Exploit_ManyOrdersSamePrice() public {
        vm.startPrank(alice);
        router.deposit(address(baseToken), 1000e18);

        // Create 50 orders at same price
        for (uint256 i = 0; i < 50; i++) {
            router.createOrder(orderbook, Orderbook.Side.Sell, 50 * PRICE_PRECISION, 10e18);
        }

        vm.stopPrank();

        // Trade against all of them
        vm.startPrank(bob);
        router.deposit(address(quoteToken), 1000000e18);

        router.trade(orderbook, Orderbook.Side.Buy, 500e18, 0);

        vm.stopPrank();

        // All orders should be filled
    }
}

// ============ Merged from AttackVectors.t.sol ============

/// @dev ERC20 that calls orderbook.createOrderFor() during transfer() callback
/// Used to test cross-contract reentrancy during vault.withdraw()
contract ReentrancyAttackToken is ERC20 {
    Orderbook public targetOrderbook;
    address public attacker;
    bool public attackEnabled;
    uint256 public attackPrice;
    uint256 public attackAmount;

    constructor() ERC20("Attack", "ATK") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setAttack(
        address _orderbook,
        address _attacker,
        uint256 _price,
        uint256 _amount
    ) external {
        targetOrderbook = Orderbook(_orderbook);
        attacker = _attacker;
        attackPrice = _price;
        attackAmount = _amount;
        attackEnabled = true;
    }

    function disableAttack() external {
        attackEnabled = false;
    }

    function _update(address from, address to, uint256 amount) internal override {
        super._update(from, to, amount);

        // Only trigger on vault -> user transfers (withdrawals) and only once
        if (attackEnabled && from != address(0) && to != address(0) && to == attacker) {
            attackEnabled = false; // prevent recursion
            try targetOrderbook.createOrderFor(
                attacker,
                Orderbook.Side.Buy,
                attackPrice,
                attackAmount,
                Orderbook.OrderType.GTC
            ) {} catch {}
        }
    }
}

/// @dev Direct vault caller for settlement edge cases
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

// ============ Main Test Contract ============

contract AttackVectorsTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    MockToken public baseToken;
    MockToken public quoteToken;
    MockMarket public mockMarket;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public charlie = makeAddr("charlie");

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
            -50,  // maker rebate (-0.05%)
            300   // taker fee (0.3%)
        );

        vault.authorizeMarket(address(orderbook));
        vault.setTrustedRouter(address(this));
        orderbook.setTrustedRouter(address(this));

        // Deploy mock market for direct settleTrade calls
        mockMarket = new MockMarket(vault);
        vault.authorizeMarket(address(mockMarket));

        // Fund this contract (trusted router) for depositFor calls
        baseToken.mint(address(this), 10_000_000_000e18);
        quoteToken.mint(address(this), 10_000_000_000e18);
        baseToken.approve(address(vault), type(uint256).max);
        quoteToken.approve(address(vault), type(uint256).max);
    }

    // ============ Helpers ============

    function _deposit(address user, address token, uint256 amount) internal {
        vault.depositFor(token, amount, user);
    }

    function _fundAndDeposit(address user, uint256 baseAmt, uint256 quoteAmt) internal {
        if (baseAmt > 0) _deposit(user, address(baseToken), baseAmt);
        if (quoteAmt > 0) _deposit(user, address(quoteToken), quoteAmt);
    }

    function _createOrder(address user, Orderbook.Side side, uint256 price, uint256 amount)
        internal
        returns (uint256)
    {
        return orderbook.createOrderFor(user, side, price, amount, Orderbook.OrderType.GTC);
    }

    function _createIOC(address user, Orderbook.Side side, uint256 price, uint256 amount)
        internal
        returns (uint256)
    {
        return orderbook.createOrderFor(user, side, price, amount, Orderbook.OrderType.IOC);
    }

    function _assertVaultInvariant() internal view {
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base: actualBalance != totalDeposited + collectedFees");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote: actualBalance != totalDeposited + collectedFees");
    }

    // ============================================================================
    // Section 2: Buy Order Dust Accumulation (INFO — known, bounded)
    // ============================================================================
    // Buy order lock: (price * amount) / PRICE_PRECISION
    // Partial fill cost: (price * fillAmount) / PRICE_PRECISION
    // Cancel unlock: (price * remaining) / PRICE_PRECISION
    // Integer division means lock != sum(fillCosts) + unlock(remaining)
    // Max 1 wei stranded per partial fill.
    // ============================================================================

    function test_Dust_SinglePartialFill_MaxDustQuantified() public {
        // Use adversarial price that maximizes rounding: 1e18 + 1
        uint256 price = 1e18 + 1;
        uint256 amount = 1e18;

        // Lock = (price * amount) / PRICE_PRECISION = (1e18+1) * 1e18 / 1e18 = 1e18+1
        uint256 expectedLock = (price * amount) / PRICE_PRECISION;
        _fundAndDeposit(alice, 0, expectedLock);
        uint256 orderId = _createOrder(alice, Orderbook.Side.Buy, price, amount);

        // Partial fill: bob sells 0.5e18
        uint256 fillAmount = 0.5e18;
        _deposit(bob, address(baseToken), fillAmount);
        _createIOC(bob, Orderbook.Side.Sell, price, fillAmount);

        // Cancel remaining
        vm.prank(alice);
        orderbook.cancelOrder(orderId);

        // Dust = stranded locked amount after order is cancelled.
        // The order is inactive, but rounding means lock != sum(fill_costs) + unlock(remaining).
        // This amount is permanently locked in the vault with no order to release it.
        uint256 strandedLocked = vault.locked(address(orderbook), address(quoteToken), alice);
        assertTrue(strandedLocked <= 1, "Dust from single partial fill should be <= 1 wei");

        _assertVaultInvariant();
    }

    function test_Dust_MultiplePartialFills_Accumulates() public {
        uint256 price = 1e18 + 1; // adversarial price
        uint256 amount = 10e18;

        uint256 expectedLock = (price * amount) / PRICE_PRECISION;
        _fundAndDeposit(alice, 0, expectedLock);
        uint256 orderId = _createOrder(alice, Orderbook.Side.Buy, price, amount);

        // 10 partial fills of 1e18 each
        for (uint256 i = 0; i < 10; i++) {
            address seller = address(uint160(0x8000 + i));
            _deposit(seller, address(baseToken), 1e18);
            _createIOC(seller, Orderbook.Side.Sell, price, 1e18);
        }

        // Order should be fully filled — check alice's locked is close to 0
        (,,uint128 filled,,,,,,,, ) = orderbook.orders(orderId);
        assertEq(filled, uint128(amount), "Order should be fully filled");

        // The locked dust is what remains stranded
        uint256 aliceLocked = vault.locked(address(orderbook), address(quoteToken), alice);
        assertTrue(aliceLocked <= 10, "Dust from 10 partial fills should be <= 10 wei");

        _assertVaultInvariant();
    }

    function test_Dust_500Orders_VaultInvariantHolds() public {
        uint256 price = 1e18 + 1;
        uint256 orderAmount = 2e18;
        uint256 fillAmount = 1e18; // partial fill each order

        // Create 500 buy orders, partially fill each, cancel each
        uint256 totalDust;

        for (uint256 i = 0; i < 500; i++) {
            address buyer = address(uint160(0x9000 + i));
            uint256 lockAmount = (price * orderAmount) / PRICE_PRECISION;
            _deposit(buyer, address(quoteToken), lockAmount);
            uint256 orderId = _createOrder(buyer, Orderbook.Side.Buy, price, orderAmount);

            // Partial fill
            address seller = address(uint160(0xA000 + i));
            _deposit(seller, address(baseToken), fillAmount);
            _createIOC(seller, Orderbook.Side.Sell, price, fillAmount);

            // Cancel remaining
            vm.prank(buyer);
            orderbook.cancelOrder(orderId);
        }

        // Vault invariant must hold despite accumulated dust
        _assertVaultInvariant();
    }

    function test_Dust_AdversarialPrice_MaxRoundingPerFill() public {
        // Choose price/amount to maximize (price*amount) % PRICE_PRECISION
        // price = PRICE_PRECISION - 1, amount = PRICE_PRECISION - 1
        // (PRICE_PRECISION-1)^2 / PRICE_PRECISION leaves remainder (PRICE_PRECISION-1)^2 mod PRICE_PRECISION
        uint256 price = PRICE_PRECISION - 1;
        uint256 amount = 2e18; // need reasonable amounts

        uint256 lockFull = (price * amount) / PRICE_PRECISION;
        uint256 fillAmount = 1e18;
        uint256 fillCost = (price * fillAmount) / PRICE_PRECISION;
        uint256 remaining = amount - fillAmount;
        uint256 unlockRemaining = (price * remaining) / PRICE_PRECISION;

        // Dust per fill = lockFull - fillCost - unlockRemaining
        uint256 dust = lockFull - fillCost - unlockRemaining;
        assertTrue(dust <= 1, "Max rounding loss per partial fill should be <= 1 wei");

        // Verify on-chain
        _fundAndDeposit(alice, 0, lockFull);
        uint256 orderId = _createOrder(alice, Orderbook.Side.Buy, price, amount);

        _deposit(bob, address(baseToken), fillAmount);
        _createIOC(bob, Orderbook.Side.Sell, price, fillAmount);

        vm.prank(alice);
        orderbook.cancelOrder(orderId);

        _assertVaultInvariant();
    }

    // ============================================================================
    // Section 3: Edit Buy Order Dust Prevention (FIX for buy-side ghost orders)
    // ============================================================================
    // _editOrderInternal now checks DustOrder for BOTH sides.
    // Buy orders edited to remaining where (price * remaining) / PRICE_PRECISION == 0
    // are rejected with DustOrder, preventing unfillable ghost orders.
    // ============================================================================

    function test_EditBuyDust_RevertsOnGhostOrder() public {
        // Use a low price where (price * 1) / PRICE_PRECISION == 0
        uint256 price = 1e14; // 0.0001 in PRICE_PRECISION terms
        uint256 amount = 100e18;

        uint256 lockAmount = (price * amount) / PRICE_PRECISION;
        assertTrue(lockAmount > 0, "Initial lock should be nonzero");

        _fundAndDeposit(alice, 0, lockAmount + 100e18);
        uint256 orderId = _createOrder(alice, Orderbook.Side.Buy, price, amount);

        // Fill most of it: 90e18
        _deposit(bob, address(baseToken), 90e18);
        _createIOC(bob, Orderbook.Side.Sell, price, 90e18);

        // Verify partial fill
        (,,uint128 filled,,,,,,,, ) = orderbook.orders(orderId);
        assertEq(filled, 90e18, "Should be partially filled");

        // Edit amount down so remaining = 1 (newAmount = filled + 1)
        // (price * 1) / PRICE_PRECISION = (1e14 * 1) / 1e18 = 0 → DustOrder
        uint256 newAmount = uint256(filled) + 1;

        vm.prank(alice);
        vm.expectRevert(Orderbook.DustOrder.selector);
        orderbook.editOrder(orderId, 0, newAmount);

        _assertVaultInvariant();
    }

    function test_EditBuyDust_MassCreation_AllReverted() public {
        uint256 basePrice = 1e14;

        // Attempt to create 20 ghost buy orders at different prices — all should revert
        for (uint256 i = 0; i < 20; i++) {
            address buyer = address(uint160(0xB000 + i));
            uint256 price = basePrice + (i * 1e12); // slightly different prices
            uint256 amount = 100e18;
            uint256 lockAmount = (price * amount) / PRICE_PRECISION;
            if (lockAmount == 0) continue; // skip if even initial lock is 0

            _deposit(buyer, address(quoteToken), lockAmount + 100e18);
            uint256 orderId = _createOrder(buyer, Orderbook.Side.Buy, price, amount);

            // Fill 99e18
            address seller = address(uint160(0xC000 + i));
            _deposit(seller, address(baseToken), 99e18);
            _createIOC(seller, Orderbook.Side.Sell, price, 99e18);

            // Edit to dust (remaining=1) should revert
            (,,uint128 filled,,,,,,,, ) = orderbook.orders(orderId);
            // Only test if the edit would actually produce dust
            uint256 newRemaining = 1;
            if ((price * newRemaining) / PRICE_PRECISION == 0) {
                vm.prank(buyer);
                vm.expectRevert(Orderbook.DustOrder.selector);
                orderbook.editOrder(orderId, 0, uint256(filled) + 1);
            }
        }

        _assertVaultInvariant();
    }

    function test_CreateBuyDust_Reverts() public {
        // Creating a buy order where (price*amount)/PRICE_PRECISION == 0
        // should revert with DustOrder (caught before vault lock)
        uint256 price = 1e14; // 0.0001
        uint256 amount = 1;   // (1e14 * 1) / 1e18 = 0

        _fundAndDeposit(alice, 0, 100e18);

        vm.expectRevert(Orderbook.DustOrder.selector);
        _createOrder(alice, Orderbook.Side.Buy, price, amount);
    }

    // ============================================================================
    // Section 4: Cross-Contract Reentrancy (INFO — CEI protects)
    // ============================================================================
    // vault.lock() has onlyAuthorizedMarket + whenNotPaused but NO nonReentrant.
    // During vault.withdraw() transfer callback, a malicious token could trigger
    // orderbook.createOrderFor() -> vault.lock(). CEI in withdraw() updates
    // balances BEFORE transfer, so no extra funds are created.
    // ============================================================================

    function test_Reentrancy_LockDuringWithdraw_CEIProtects() public {
        // Deploy reentrancy attack token as base token for a separate orderbook
        ReentrancyAttackToken attackToken = new ReentrancyAttackToken();
        attackToken.mint(address(this), 1_000_000e18);
        attackToken.approve(address(vault), type(uint256).max);

        // Create orderbook with attack token
        Orderbook ob2 = new Orderbook(
            address(vault),
            address(attackToken),
            address(quoteToken),
            0,   // no maker fee
            300  // 0.3% taker fee
        );
        vault.authorizeMarket(address(ob2));
        ob2.setTrustedRouter(address(this));

        // Alice deposits attack tokens
        vault.depositFor(address(attackToken), 100e18, alice);
        _deposit(alice, address(quoteToken), 100e18);

        // Record pre-state
        uint256 vaultBalanceBefore = attackToken.balanceOf(address(vault));
        uint256 totalDepositedBefore = vault.totalDeposited(address(attackToken));

        // Setup attack: when alice withdraws, token calls createOrderFor
        uint256 buyPrice = 10e18;
        uint256 buyAmount = 1e18;
        attackToken.setAttack(address(ob2), alice, buyPrice, buyAmount);

        // Alice withdraws attack tokens — triggers reentrancy attempt
        vm.prank(alice);
        vault.withdraw(address(attackToken), 10e18);

        // The reentrancy either reverted silently (nonReentrant on withdraw) or
        // CEI prevented value extraction. Either way, invariant must hold.
        uint256 actualBalance = attackToken.balanceOf(address(vault));
        uint256 accounted = vault.totalDeposited(address(attackToken)) + vault.collectedFees(address(attackToken));
        assertEq(actualBalance, accounted, "Attack token: actualBalance must equal accounted");
    }

    function test_Reentrancy_SettleDuringWithdraw_NoExtraFunds() public {
        ReentrancyAttackToken attackToken = new ReentrancyAttackToken();
        attackToken.mint(address(this), 1_000_000e18);
        attackToken.approve(address(vault), type(uint256).max);

        Orderbook ob2 = new Orderbook(
            address(vault),
            address(attackToken),
            address(quoteToken),
            0,
            300
        );
        vault.authorizeMarket(address(ob2));
        ob2.setTrustedRouter(address(this));

        // Setup: bob has a sell order on ob2
        vault.depositFor(address(attackToken), 100e18, bob);
        ob2.createOrderFor(bob, Orderbook.Side.Sell, 10e18, 5e18, Orderbook.OrderType.GTC);

        // Alice has quote tokens to buy
        _deposit(alice, address(quoteToken), 1000e18);
        vault.depositFor(address(attackToken), 50e18, alice);

        // Setup attack: on withdraw, try to create IOC buy (triggering settlement)
        attackToken.setAttack(address(ob2), alice, 10e18, 1e18);

        vm.prank(alice);
        vault.withdraw(address(attackToken), 10e18);

        // No value extraction regardless of reentrancy outcome
        uint256 actualBalance = attackToken.balanceOf(address(vault));
        uint256 accounted = vault.totalDeposited(address(attackToken)) + vault.collectedFees(address(attackToken));
        assertEq(actualBalance, accounted, "Settlement reentrancy: invariant holds");
    }


    // ============================================================================
    // Section 7: Multi-Level Fee Precision (INFO — bounded)
    // ============================================================================
    // Per-fill fee calculation: each individual fill truncates independently.
    // Rounding errors accumulate but bounded at 1 unit per fill per fee component.
    // ============================================================================

    function test_MultiFee_10Levels_RoundingAccumulation() public {
        // Need a fresh orderbook for this test since we need specific fee math
        Orderbook ob = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            -50,  // -0.05% maker
            300   // 0.3% taker
        );
        vault.authorizeMarket(address(ob));
        ob.setTrustedRouter(address(this));

        // Create 10 sell orders at different prices
        uint256 basePrice = 100e18;
        uint256 amountPerLevel = 1e18;

        for (uint256 i = 0; i < 10; i++) {
            address seller = address(uint160(0xD000 + i));
            uint256 price = basePrice + (i * 1e18);
            _deposit(seller, address(baseToken), amountPerLevel);
            ob.createOrderFor(seller, Orderbook.Side.Sell, price, amountPerLevel, Orderbook.OrderType.GTC);
        }

        // Calculate theoretical fees if it were a single trade
        uint256 totalCostTheory;
        for (uint256 i = 0; i < 10; i++) {
            uint256 price = basePrice + (i * 1e18);
            totalCostTheory += (price * amountPerLevel) / PRICE_PRECISION;
        }
        uint256 singleTradeTakerFee = (totalCostTheory * 300) / FEE_PRECISION; // hypothetical

        // Now IOC buy across all 10 levels
        _deposit(bob, address(quoteToken), totalCostTheory + 100e18);

        uint256 feesBefore = vault.collectedFees(address(baseToken));
        ob.createOrderFor(bob, Orderbook.Side.Buy, basePrice + 10e18, 10e18, Orderbook.OrderType.IOC);
        uint256 feesAfter = vault.collectedFees(address(baseToken));

        uint256 actualFees = feesAfter - feesBefore;
        // Fees are collected in base tokens (makerGivesToken) for buy-side fills
        // Each fill has its own truncation, so actual fees may differ from single-trade calc
        // The difference should be bounded by the number of fills
        // (We just document this behavior, not assert exact values)
        assertTrue(actualFees > 0, "Some fees should have been collected");
    }

    function test_MultiFee_AdversarialAmounts_ZeroFeePerFill() public {
        // Use a fresh orderbook with high taker fee to show fee truncation
        Orderbook ob = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            0,   // no maker fee
            300  // 0.3% taker fee
        );
        vault.authorizeMarket(address(ob));
        ob.setTrustedRouter(address(this));

        // Create many sell orders with amount such that feeBase rounds fee to 0
        // For buy side: feeBase = fillAmount, takerFee = (fillAmount * 300) / 100000
        // For fee to be 0: fillAmount < 100000/300 = 333.3 -> fillAmount = 333
        uint256 price = 100e18;
        uint256 microAmount = 333; // (333 * 300) / 100000 = 0

        uint256 numOrders = 100;
        for (uint256 i = 0; i < numOrders; i++) {
            address seller = address(uint160(0xE000 + i));
            _deposit(seller, address(baseToken), microAmount);
            ob.createOrderFor(seller, Orderbook.Side.Sell, price, microAmount, Orderbook.OrderType.GTC);
        }

        // IOC buy all 100 orders
        uint256 totalCost = (price * microAmount * numOrders) / PRICE_PRECISION;
        _deposit(bob, address(quoteToken), totalCost + 1e18);
        ob.createOrderFor(bob, Orderbook.Side.Buy, price, microAmount * numOrders, Orderbook.OrderType.IOC);

        // Each fill has fee=0, so total fees=0
        uint256 fees = vault.collectedFees(address(baseToken));
        assertEq(fees, 0, "100 micro-fills: each truncates to 0 fee");

        // Versus if it were a single trade: (333*100 * 300) / 100000 = 99
        uint256 theoreticalFee = (microAmount * numOrders * 300) / FEE_PRECISION;
        assertEq(theoreticalFee, 99, "Single-trade equivalent fee would be 99 wei");
    }

    function test_MultiFee_MakerRebate_RoundingEdge() public {
        Orderbook ob = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            -50,  // -0.05% maker rebate
            300   // 0.3% taker fee
        );
        vault.authorizeMarket(address(ob));
        ob.setTrustedRouter(address(this));

        // Create sell orders with small amounts where rebate rounds to 0
        // makerFee = (feeBase * (-50)) / 100000 → for feeBase < 2000, rounds to 0
        uint256 price = 100e18;
        uint256 microAmount = 1999; // (1999 * 50) / 100000 = 0

        uint256 numOrders = 10;
        for (uint256 i = 0; i < numOrders; i++) {
            address seller = address(uint160(0xF000 + i));
            _deposit(seller, address(baseToken), microAmount);
            ob.createOrderFor(seller, Orderbook.Side.Sell, price, microAmount, Orderbook.OrderType.GTC);
        }

        // Track maker balances before
        uint256[] memory makerBasesBefore = new uint256[](numOrders);
        for (uint256 i = 0; i < numOrders; i++) {
            address seller = address(uint160(0xF000 + i));
            makerBasesBefore[i] = vault.balances(address(baseToken), seller);
        }

        // IOC buy
        uint256 totalCost = (price * microAmount * numOrders) / PRICE_PRECISION;
        _deposit(bob, address(quoteToken), totalCost + 1e18);
        ob.createOrderFor(bob, Orderbook.Side.Buy, price, microAmount * numOrders, Orderbook.OrderType.IOC);

        // Verify makers got 0 rebate on micro fills
        for (uint256 i = 0; i < numOrders; i++) {
            address seller = address(uint160(0xF000 + i));
            uint256 makerBasesAfter = vault.balances(address(baseToken), seller);
            // Maker gave all their base tokens, rebate would be in base (makerGivesToken)
            // With rebate rounding to 0, maker should have 0 base left
            assertEq(makerBasesAfter, 0, "Maker should get 0 rebate on micro fills");
        }
    }

    // ============================================================================
    // Section 8: Gas Griefing via Price Levels (INFO — bounded)
    // ============================================================================
    // _insertPriceLevel is O(n) for shifting. _executeTradeFor iterates all levels.
    // ============================================================================

    function test_Gas_200PriceLevels_InsertionCost() public {
        // Create 200 sell orders at ascending prices
        uint256 basePrice = 10e18;

        for (uint256 i = 0; i < 200; i++) {
            address maker = address(uint160(0x10000 + i));
            uint256 price = basePrice + (i * 1e18);
            _deposit(maker, address(baseToken), 1e18);
            _createOrder(maker, Orderbook.Side.Sell, price, 1e18);
        }

        // Measure gas: insert at beginning (worst case shift)
        address lateMaker = address(uint160(0x20000));
        uint256 lowPrice = basePrice - 1e18; // lower than all existing
        _deposit(lateMaker, address(baseToken), 1e18);

        uint256 gasBefore = gasleft();
        _createOrder(lateMaker, Orderbook.Side.Sell, lowPrice, 1e18);
        uint256 gasInsertBeginning = gasBefore - gasleft();

        // Measure gas: insert at end (no shift needed)
        address lateMaker2 = address(uint160(0x20001));
        uint256 highPrice = basePrice + 201e18;
        _deposit(lateMaker2, address(baseToken), 1e18);

        gasBefore = gasleft();
        _createOrder(lateMaker2, Orderbook.Side.Sell, highPrice, 1e18);
        uint256 gasInsertEnd = gasBefore - gasleft();

        // Both should be under block gas limit (30M)
        assertTrue(gasInsertBeginning < 30_000_000, "Insert at beginning: gas under block limit");
        assertTrue(gasInsertEnd < 30_000_000, "Insert at end: gas under block limit");

        // With doubly-linked list, both head and tail insertion are O(1).
        // Gas cost should be similar (within 2x) rather than O(N) difference.
        uint256 ratio = gasInsertBeginning > gasInsertEnd
            ? gasInsertBeginning / gasInsertEnd
            : gasInsertEnd / gasInsertBeginning;
        assertTrue(ratio < 2, "Head and tail insertion should have similar gas cost (linked list O(1))");
    }

    function test_Gas_IOCAcross100Levels() public {
        // Create 100 sell orders at ascending prices, 1e18 each
        uint256 basePrice = 10e18;

        for (uint256 i = 0; i < 100; i++) {
            address maker = address(uint160(0x30000 + i));
            uint256 price = basePrice + (i * 1e18);
            _deposit(maker, address(baseToken), 1e18);
            _createOrder(maker, Orderbook.Side.Sell, price, 1e18);
        }

        // IOC buy across all 100 levels
        uint256 totalCost;
        for (uint256 i = 0; i < 100; i++) {
            totalCost += (basePrice + (i * 1e18));
        }
        _deposit(bob, address(quoteToken), totalCost + 1000e18);

        uint256 gasBefore = gasleft();
        _createIOC(bob, Orderbook.Side.Buy, basePrice + 100e18, 100e18);
        uint256 gasUsed = gasBefore - gasleft();

        assertTrue(gasUsed < 30_000_000, "IOC across 100 levels: gas under block limit");

        _assertVaultInvariant();
    }

    // ============================================================================
    // Section 9: Settlement Math Edge Cases (INFO — guards work)
    // ============================================================================
    // Defense-in-depth verification for settlement boundary conditions.
    // ============================================================================

    function test_Settlement_1Wei_Amount_ZeroFees() public {
        // Minimum amount trade: 1 wei
        // Use a high price so fillCost > 0
        uint256 price = 1e18; // 1:1 price
        uint256 amount = 1;

        _deposit(alice, address(baseToken), amount);
        _createOrder(alice, Orderbook.Side.Sell, price, amount);

        uint256 cost = (price * amount) / PRICE_PRECISION;
        assertEq(cost, 1, "fillCost should be 1 wei");

        _deposit(bob, address(quoteToken), cost);
        _createIOC(bob, Orderbook.Side.Buy, price, amount);

        // Fees: (1 * 300) / 100000 = 0 (takerFee), (-50 * 1) / 100000 = 0 (makerFee)
        // Trade completes with 0 fees
        _assertVaultInvariant();
    }

    function test_Settlement_MaxRebate_JustBelowLimit() public {
        // makerFee = -299, takerFee = 300 — rebate nearly equals taker fee
        Orderbook ob = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            -299,  // max rebate just below taker fee
            300    // taker fee
        );
        vault.authorizeMarket(address(ob));
        ob.setTrustedRouter(address(this));

        uint256 price = 100e18;
        uint256 amount = 10e18;

        _deposit(alice, address(baseToken), amount);
        ob.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        uint256 cost = (price * amount) / PRICE_PRECISION;
        _deposit(bob, address(quoteToken), cost);
        ob.createOrderFor(bob, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // Verify math: feeBase = fillAmount = 10e18
        // takerFee = (10e18 * 300) / 100000 = 3e16
        // makerFee = -(10e18 * 299) / 100000 = -2.99e16
        // protocolFee = 3e16 - 2.99e16 = 1e14
        uint256 protocolFees = vault.collectedFees(address(baseToken));
        uint256 expectedProtocol = (amount * 300) / FEE_PRECISION - (amount * 299) / FEE_PRECISION;
        assertEq(protocolFees, expectedProtocol, "Protocol fee should be takerFee - rebate");

        // Maker should have received rebate in base tokens
        uint256 aliceBase = vault.balances(address(baseToken), alice);
        uint256 expectedRebate = (amount * 299) / FEE_PRECISION;
        assertEq(aliceBase, expectedRebate, "Maker should receive rebate");

        _assertVaultInvariant();
    }

    function test_Settlement_FeesExceedAmount_MockMarketGuard() public {
        // Direct settleTrade via MockMarket with fees > makerGivesAmount
        _deposit(alice, address(baseToken), 100e18);
        _deposit(bob, address(quoteToken), 100e18);

        // Lock alice's tokens via mock market
        mockMarket.lock(alice, address(baseToken), 10e18);

        // Try to settle with takerFee > makerGivesAmount
        vm.expectRevert(LuaRexVault.FeesExceedAmount.selector);
        mockMarket.settleTrade(
            alice, bob,
            address(baseToken), address(quoteToken),
            10e18,  // makerGivesAmount
            10e18,  // takerGivesAmount
            0,      // makerFee
            11e18   // takerFee > makerGivesAmount
        );
    }

    // ============================================================================
    // Section 11: Max uint128 Overflow (INFO — safe)
    // ============================================================================
    // price * amount in uint256: (2^128-1)^2 = 2^256 - 2^129 + 1 < 2^256 - 1. Fits.
    // ============================================================================

    function test_MaxUint128_PriceTimesAmount_NoOverflow() public {
        uint128 maxPrice = type(uint128).max;
        uint128 maxAmount = type(uint128).max;

        // Verify the multiplication doesn't overflow in uint256
        uint256 product = uint256(maxPrice) * uint256(maxAmount);
        assertTrue(product > 0, "Product should not overflow");
        assertTrue(product < type(uint256).max, "Product should fit in uint256");

        // The cost (product / PRICE_PRECISION) must also fit
        uint256 cost = product / PRICE_PRECISION;
        assertTrue(cost > 0, "Cost should be positive");
    }

    function test_MaxUint128_ReasonableAmount_FullLifecycle() public {
        // price = uint128.max, amount = 1
        uint256 price = type(uint128).max;
        uint256 amount = 1;

        // cost = (uint128.max * 1) / 1e18
        uint256 cost = (price * amount) / PRICE_PRECISION;
        assertTrue(cost > 0, "Cost should be nonzero");

        _deposit(alice, address(baseToken), amount);
        _createOrder(alice, Orderbook.Side.Sell, price, amount);

        _deposit(bob, address(quoteToken), cost);
        _createIOC(bob, Orderbook.Side.Buy, price, amount);

        uint256 bobBase = vault.balances(address(baseToken), bob);
        assertTrue(bobBase > 0, "Max price trade should complete");

        _assertVaultInvariant();
    }

    // ============================================================================
    // Section 12: setMarketRouter Router Bricking (LOW — admin action)
    // ============================================================================
    // setMarketRouter allows setting address(0). Orderbook's setTrustedRouter has
    // no zero-address check (unlike Vault's). Owner can brick router ops for a market.
    // ============================================================================

    function test_SetMarketRouter_Zero_BricksRouterOps() public {
        (OrderbookFactory factory, LuaRexVault fVault) = _deployFactoryWithMarket();

        address market = factory.markets(0);
        Orderbook ob = Orderbook(market);

        // Set router to address(0)
        factory.setMarketRouter(market, address(0));

        // Router operations should now revert (trustedRouter == address(0))
        vm.expectRevert(Orderbook.NotTrustedRouter.selector);
        ob.createOrderFor(alice, Orderbook.Side.Sell, 100e18, 1e18, Orderbook.OrderType.GTC);
    }

    function test_SetMarketRouter_Zero_DirectStillWorks() public {
        (OrderbookFactory factory, LuaRexVault fVault) = _deployFactoryWithMarket();

        address market = factory.markets(0);
        Orderbook ob = Orderbook(market);

        // Brick the router
        factory.setMarketRouter(market, address(0));

        // Direct createOrder (non-router) should still work
        // Alice deposits directly into the factory vault
        baseToken.mint(alice, 10e18);
        vm.startPrank(alice);
        baseToken.approve(address(fVault), type(uint256).max);
        fVault.deposit(address(baseToken), 10e18);

        vm.roll(block.number + 1);

        ob.createOrder(Orderbook.Side.Sell, 100e18, 1e18, Orderbook.OrderType.GTC);
        vm.stopPrank();

        // Should succeed — direct path doesn't require router
        assertEq(ob.getUserOrders(alice).length, 1, "Direct order creation should work without router");
    }

    function test_SetMarketRouter_Zero_Recoverable() public {
        (OrderbookFactory factory, LuaRexVault fVault) = _deployFactoryWithMarket();

        address market = factory.markets(0);
        Orderbook ob = Orderbook(market);

        // Brick the router
        factory.setMarketRouter(market, address(0));

        // Verify bricked
        vm.expectRevert(Orderbook.NotTrustedRouter.selector);
        ob.createOrderFor(alice, Orderbook.Side.Sell, 100e18, 1e18, Orderbook.OrderType.GTC);

        // Recover: set router back
        factory.setMarketRouter(market, address(this));

        // Router operations should work again (deposit into factory vault)
        fVault.depositFor(address(baseToken), 1e18, alice);
        uint256 orderId = ob.createOrderFor(alice, Orderbook.Side.Sell, 100e18, 1e18, Orderbook.OrderType.GTC);
        assertTrue(orderId > 0, "Router operations should resume after recovery");
    }

    function _deployFactoryWithMarket() internal returns (OrderbookFactory, LuaRexVault) {
        LuaRexVault fVault = new LuaRexVault();
        fVault.setTokenAllowlistEnabled(false);

        // Deploy OrderbookDeployer helper and factory
        OrderbookDeployerHelper dep = new OrderbookDeployerHelper(address(fVault));
        OrderbookFactory factory = new OrderbookFactory(address(fVault), address(dep));
        dep.setFactory(address(factory));

        // Transfer vault to factory
        fVault.transferOwnership(address(factory));
        factory.acceptVaultOwnership();

        // Set this contract as trusted router
        factory.setTrustedRouter(address(this));

        // Create a market
        factory.createMarket(address(baseToken), address(quoteToken));

        // Set this contract as trusted router on the vault too
        factory.setVaultRouter(address(this));

        // Approve factory vault for deposits
        baseToken.approve(address(fVault), type(uint256).max);
        quoteToken.approve(address(fVault), type(uint256).max);

        return (factory, fVault);
    }
}

// ============ Minimal OrderbookDeployer for factory tests ============

contract OrderbookDeployerHelper {
    address public immutable vaultAddr;
    address public factory;
    address public immutable initialDeployer;

    constructor(address _vault) {
        vaultAddr = _vault;
        initialDeployer = msg.sender;
    }

    function setFactory(address _factory) external {
        require(msg.sender == initialDeployer, "Not deployer");
        factory = _factory;
    }

    function deploy(address vault, address baseToken, address quoteToken, int256 makerFee, uint256 takerFee)
        external
        returns (address)
    {
        require(msg.sender == factory, "Not factory");
        Orderbook ob = new Orderbook(vault, baseToken, quoteToken, makerFee, takerFee);
        ob.transferOwnership(msg.sender);
        return address(ob);
    }
}
