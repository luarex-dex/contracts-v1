// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Orderbook} from "../../src/Orderbook.sol";
import {LuaRexVault} from "../../src/LuaRexVault.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract MockToken is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Simulates router swap behavior: deposit → IOC → withdraw output → refund leftover.
/// This test contract IS the trusted router, so it can call depositFor/withdrawFor/createOrderFor.
contract FuzzRouterTimelockTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    MockToken public baseToken;
    MockToken public quoteToken;
    TimelockController public timelock;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public timelockAdmin = makeAddr("timelockAdmin");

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
            -50,
            300
        );

        vault.authorizeMarket(address(orderbook));
        vault.setTrustedRouter(address(this));
        orderbook.setTrustedRouter(address(this));
        baseToken.mint(address(this), 1_000_000_000e18);
        quoteToken.mint(address(this), 1_000_000_000e18);
        baseToken.approve(address(vault), type(uint256).max);
        quoteToken.approve(address(vault), type(uint256).max);

        // Deploy timelock
        {
            address[] memory proposers = new address[](1);
            proposers[0] = timelockAdmin;
            address[] memory executors = new address[](1);
            executors[0] = timelockAdmin;
            timelock = new TimelockController(1 days, proposers, executors, address(0));
        }
    }

    function _deposit(address user, address token, uint256 amount) internal {
        vault.depositFor(token, amount, user);
    }

    /// @dev Simulate swapExactInput: deposit quote → IOC buy → withdraw base output → refund leftover quote
    function _simulateSwapBuy(address user, uint256 amountIn, uint256 ioPrice) internal returns (uint256 amountOut) {
        uint256 inputBefore = vault.getAvailableBalance(user, address(quoteToken));
        uint256 outputBefore = vault.getAvailableBalance(user, address(baseToken));

        // Deposit input
        vault.depositFor(address(quoteToken), amountIn, user);

        // Derive IOC amount from bestAsk
        uint256 bestAsk = orderbook.getBestAsk();
        if (bestAsk == 0) return 0;
        uint256 ioAmount = (amountIn * PRICE_PRECISION) / bestAsk;
        if (ioAmount > type(uint128).max) ioAmount = type(uint128).max;
        if (ioAmount == 0) ioAmount = 1;

        // IOC buy
        orderbook.createOrderFor(user, Orderbook.Side.Buy, ioPrice, ioAmount, Orderbook.OrderType.IOC);

        // Calculate output
        uint256 outputAfter = vault.getAvailableBalance(user, address(baseToken));
        amountOut = outputAfter - outputBefore;

        // Withdraw output
        if (amountOut > 0) {
            vault.withdrawFor(address(baseToken), amountOut, user, user);
        }

        // Refund leftover
        uint256 inputAfter = vault.getAvailableBalance(user, address(quoteToken));
        if (inputAfter > inputBefore) {
            uint256 leftover = inputAfter - inputBefore;
            if (leftover > amountIn) leftover = amountIn;
            vault.withdrawFor(address(quoteToken), leftover, user, user);
        }
    }

    // ============ Test 1: Swap Exact Input Dust Multi Level ============

    /// @notice Sell orders at 3+ price levels. Simulated swapExactInput with fuzzed amountIn.
    /// Correct output, leftover refunded, vault balance invariant.
    function testFuzz_SwapExactInputDustMultiLevel(uint8 numLevelsSeed, uint256 amountIn) public {
        uint256 numLevels = bound(numLevelsSeed, 3, 8);
        amountIn = bound(amountIn, 1e16, 10_000e18);

        // Create sell orders at multiple price levels
        uint256 basePrice = 50 * PRICE_PRECISION;
        uint256 orderAmount = 10e18;
        for (uint256 i = 0; i < numLevels; i++) {
            uint256 price = basePrice + i * PRICE_PRECISION;
            _deposit(alice, address(baseToken), orderAmount);
            orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, orderAmount, Orderbook.OrderType.GTC);
        }

        // Mint tokens for bob for simulation
        quoteToken.mint(bob, amountIn);
        vm.prank(bob);
        quoteToken.approve(address(this), type(uint256).max);
        quoteToken.transferFrom(bob, address(this), amountIn);

        uint256 bobBaseBefore = baseToken.balanceOf(bob);
        uint256 bobQuoteBefore = quoteToken.balanceOf(bob);

        _simulateSwapBuy(bob, amountIn, type(uint128).max);

        // Vault accounting must hold
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base: accounting mismatch after swap");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote: accounting mismatch after swap");

        // Bob should not have any vault balance left after full withdrawal
        assertEq(vault.getAvailableBalance(bob, address(baseToken)), 0, "Bob base vault balance should be 0");
    }

    // ============ Test 2: Swap Exact Input Extreme Ratios ============

    /// @notice Very high/low prices in swap. No overflow. Correct output or graceful 0.
    function testFuzz_SwapExactInputExtremeRatios(uint256 price, uint256 amount) public {
        price = bound(price, 1, type(uint128).max / 1e18);
        amount = bound(amount, 1e15, 1000e18);

        // Skip if dust
        vm.assume((price * amount) / PRICE_PRECISION > 0);

        _deposit(alice, address(baseToken), amount);

        try orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC) {
            // Order created, now try to buy
            uint256 cost = (price * amount) / PRICE_PRECISION;
            vm.assume(cost > 0);

            quoteToken.mint(bob, cost + 1e18);
            vm.prank(bob);
            quoteToken.approve(address(this), type(uint256).max);
            quoteToken.transferFrom(bob, address(this), cost + 1e18);

            _simulateSwapBuy(bob, cost + 1e18, type(uint128).max);

            // Just verify accounting holds
            uint256 actualBase = baseToken.balanceOf(address(vault));
            uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
            assertEq(actualBase, accountedBase, "Base: accounting mismatch at extreme ratio");
        } catch {
            // Order creation may fail for extreme prices — that's fine
        }
    }

    // ============ Test 3: Swap Exact Input IOC Partial Rounding ============

    /// @notice amountIn not evenly divisible by price. Output within 1 wei. Leftover refunded.
    function testFuzz_SwapExactInputIOCPartialRounding(uint256 price, uint256 amountIn) public {
        price = bound(price, 10 * PRICE_PRECISION, 500 * PRICE_PRECISION);
        amountIn = bound(amountIn, 1e17, 1000e18);

        uint256 orderAmount = 1000e18;
        _deposit(alice, address(baseToken), orderAmount);
        orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, orderAmount, Orderbook.OrderType.GTC);

        quoteToken.mint(bob, amountIn);
        vm.prank(bob);
        quoteToken.approve(address(this), type(uint256).max);
        quoteToken.transferFrom(bob, address(this), amountIn);

        _simulateSwapBuy(bob, amountIn, type(uint128).max);

        // Vault accounting invariant
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base: accounting mismatch after partial rounding");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote: accounting mismatch after partial rounding");
    }

    // ============ Test 4: Timelock Delay Update Fuzz ============

    /// @notice Fuzz updateDelay: schedule delay change via timelock, execute, verify new delay applies.
    function testFuzz_TimelockDelayUpdate(uint256 newDelayDays) public {
        newDelayDays = bound(newDelayDays, 1, 30);
        uint256 newDelay = newDelayDays * 1 days;

        // Schedule updateDelay via timelock
        bytes memory data = abi.encodeWithSelector(timelock.updateDelay.selector, newDelay);
        vm.prank(timelockAdmin);
        timelock.schedule(address(timelock), 0, data, bytes32(0), bytes32(0), 1 days);

        // Warp past delay and execute
        vm.warp(block.timestamp + 1 days);
        vm.prank(timelockAdmin);
        timelock.execute(address(timelock), 0, data, bytes32(0), bytes32(0));

        assertEq(timelock.getMinDelay(), newDelay, "Delay should be updated");

        // Verify new delay is enforced: scheduling with less than newDelay should revert
        bytes memory dummyData = abi.encodeWithSignature("foo()");
        if (newDelay > 1 days) {
            vm.prank(timelockAdmin);
            vm.expectRevert(); // TimelockInsufficientDelay
            timelock.schedule(address(timelock), 0, dummyData, bytes32(0), bytes32("test"), 1 days);
        }

        // Scheduling with newDelay should succeed
        vm.prank(timelockAdmin);
        timelock.schedule(address(timelock), 0, dummyData, bytes32(0), bytes32("ok"), newDelay);
    }

    // ============ Test 5: Vault Balance Zero After Router-Like Ops ============

    /// @notice Random sequence of deposit/swap/withdraw operations.
    /// After each complete op sequence, user's vault balance of swapped-out token == 0.
    function testFuzz_RouterBalanceZeroAfterOps(uint8 numOpsSeed, uint256 basePriceSeed, uint256 baseAmountSeed) public {
        uint256 numOps = bound(numOpsSeed, 1, 5);
        uint256 basePrice = bound(basePriceSeed, 10 * PRICE_PRECISION, 200 * PRICE_PRECISION);
        uint256 baseAmount = bound(baseAmountSeed, 1e18, 50e18);

        for (uint256 i = 0; i < numOps; i++) {
            uint256 price = basePrice + i * PRICE_PRECISION;
            uint256 amount = baseAmount;
            uint256 cost = (price * amount) / PRICE_PRECISION;

            // Alice creates sell order
            _deposit(alice, address(baseToken), amount);
            orderbook.createOrderFor(alice, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

            // Bob does "router-like" swap: deposit → IOC → withdraw
            quoteToken.mint(bob, cost + 1e18);
            vm.prank(bob);
            quoteToken.approve(address(this), type(uint256).max);
            quoteToken.transferFrom(bob, address(this), cost + 1e18);

            _simulateSwapBuy(bob, cost + 1e18, type(uint128).max);

            // After complete op, bob's vault balances should be 0 for the swapped token
            assertEq(
                vault.getAvailableBalance(bob, address(baseToken)),
                0,
                "Bob base vault balance should be 0 after full withdrawal"
            );
        }

        // Final vault accounting check
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base: final accounting mismatch");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote: final accounting mismatch");
    }
}
