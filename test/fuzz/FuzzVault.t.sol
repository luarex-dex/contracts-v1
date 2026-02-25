// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {LuaRexVault} from "../../src/LuaRexVault.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract MockToken is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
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

contract FuzzVaultTest is Test {
    LuaRexVault public vault;
    MockToken public tokenA;
    MockToken public tokenB;
    MockMarket public market;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public router = makeAddr("router");

    function setUp() public {
        // Deploy tokens
        tokenA = new MockToken("Token A", "TKNA");
        tokenB = new MockToken("Token B", "TKNB");

        // Deploy vault
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        // Deploy mock market
        market = new MockMarket(vault);

        // Setup permissions
        vault.authorizeMarket(address(market));
        vault.setTrustedRouter(router);

        // Fund users
        tokenA.mint(alice, 1_000_000e18);
        tokenB.mint(alice, 1_000_000e18);
        tokenA.mint(bob, 1_000_000e18);
        tokenB.mint(bob, 1_000_000e18);

        // Approve
        vm.startPrank(alice);
        tokenA.approve(address(vault), type(uint256).max);
        tokenB.approve(address(vault), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        tokenA.approve(address(vault), type(uint256).max);
        tokenB.approve(address(vault), type(uint256).max);
        vm.stopPrank();
    }

    // ============ Deposit Fuzz Tests ============

    function testFuzz_Deposit(uint256 amount) public {
        amount = bound(amount, 1, 100_000e18);

        uint256 balanceBefore = tokenA.balanceOf(alice);

        vm.prank(alice);
        vault.deposit(address(tokenA), amount);

        assertEq(vault.balances(address(tokenA), alice), amount);
        assertEq(vault.getAvailableBalance(alice, address(tokenA)), amount);
        assertEq(tokenA.balanceOf(alice), balanceBefore - amount);
        assertEq(vault.totalDeposited(address(tokenA)), amount);
    }

    function testFuzz_MultipleDeposits(uint256 amount1, uint256 amount2) public {
        amount1 = bound(amount1, 1, 50_000e18);
        amount2 = bound(amount2, 1, 50_000e18);

        vm.startPrank(alice);
        vault.deposit(address(tokenA), amount1);
        vault.deposit(address(tokenA), amount2);
        vm.stopPrank();

        assertEq(vault.balances(address(tokenA), alice), amount1 + amount2);
    }

    // ============ Withdraw Fuzz Tests ============

    function testFuzz_Withdraw(uint256 depositAmount, uint256 withdrawAmount) public {
        depositAmount = bound(depositAmount, 1e18, 100_000e18);
        withdrawAmount = bound(withdrawAmount, 1, depositAmount);

        vm.startPrank(alice);
        vault.deposit(address(tokenA), depositAmount);

        uint256 walletBefore = tokenA.balanceOf(alice);
        vault.withdraw(address(tokenA), withdrawAmount);

        assertEq(vault.balances(address(tokenA), alice), depositAmount - withdrawAmount);
        assertEq(tokenA.balanceOf(alice), walletBefore + withdrawAmount);
        vm.stopPrank();
    }

    function testFuzz_CannotWithdrawLocked(uint256 depositAmount, uint256 lockAmount, uint256 withdrawAmount) public {
        depositAmount = bound(depositAmount, 2e18, 100_000e18);
        lockAmount = bound(lockAmount, 1e18, depositAmount - 1e18);
        withdrawAmount = bound(withdrawAmount, depositAmount - lockAmount + 1, depositAmount);

        vm.prank(alice);
        vault.deposit(address(tokenA), depositAmount);

        // Lock some funds
        market.lock(alice, address(tokenA), lockAmount);

        // Try to withdraw more than available
        vm.prank(alice);
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        vault.withdraw(address(tokenA), withdrawAmount);
    }

    // ============ Lock/Unlock Fuzz Tests ============

    function testFuzz_LockUnlock(uint256 depositAmount, uint256 lockAmount) public {
        depositAmount = bound(depositAmount, 1e18, 100_000e18);
        lockAmount = bound(lockAmount, 1, depositAmount);

        vm.prank(alice);
        vault.deposit(address(tokenA), depositAmount);

        // Lock
        market.lock(alice, address(tokenA), lockAmount);
        assertEq(vault.getAvailableBalance(alice, address(tokenA)), depositAmount - lockAmount);
        assertEq(vault.totalLocked(address(tokenA), alice), lockAmount);

        // Unlock
        market.unlock(alice, address(tokenA), lockAmount);
        assertEq(vault.getAvailableBalance(alice, address(tokenA)), depositAmount);
        assertEq(vault.totalLocked(address(tokenA), alice), 0);
    }

    function testFuzz_MultipleLocks(uint256 depositAmount, uint256 lock1, uint256 lock2) public {
        depositAmount = bound(depositAmount, 10e18, 100_000e18);
        lock1 = bound(lock1, 1e18, depositAmount / 2);
        lock2 = bound(lock2, 1e18, depositAmount / 2);

        vm.prank(alice);
        vault.deposit(address(tokenA), depositAmount);

        market.lock(alice, address(tokenA), lock1);
        market.lock(alice, address(tokenA), lock2);

        assertEq(vault.totalLocked(address(tokenA), alice), lock1 + lock2);
        assertEq(vault.getAvailableBalance(alice, address(tokenA)), depositAmount - lock1 - lock2);
    }

    // ============ Settlement Fuzz Tests ============

    function testFuzz_SettleTrade(uint256 makerAmount, uint256 takerAmount, uint256 takerFee) public {
        makerAmount = bound(makerAmount, 1e18, 10_000e18);
        takerAmount = bound(takerAmount, 1e18, 10_000e18);
        takerFee = bound(takerFee, 0, makerAmount / 10); // Max 10% fee, bounded by makerGives amount

        int256 makerFee = 0; // No maker fee for simplicity

        // Setup: Alice (maker) has tokenA locked, Bob (taker) has tokenB
        vm.prank(alice);
        vault.deposit(address(tokenA), makerAmount);
        market.lock(alice, address(tokenA), makerAmount);

        vm.prank(bob);
        vault.deposit(address(tokenB), takerAmount);

        // Settle trade
        market.settleTrade(
            alice, // maker
            bob, // taker
            address(tokenA), // maker gives
            address(tokenB), // taker gives
            makerAmount,
            takerAmount,
            makerFee,
            takerFee
        );

        // Fee-on-received: taker (Bob) receives makerGives (tokenA) minus fee
        // Alice (maker) receives full takerGives (tokenB)
        assertEq(vault.balances(address(tokenB), alice), takerAmount);

        // Bob receives makerAmount minus fee in tokenA
        uint256 bobReceives = makerAmount - takerFee;
        assertEq(vault.balances(address(tokenA), bob), bobReceives);

        // Alice's tokenA should be gone
        assertEq(vault.balances(address(tokenA), alice), 0);

        // Bob's tokenB should be gone
        assertEq(vault.balances(address(tokenB), bob), 0);

        // Fees collected in tokenA (makerGivesToken)
        assertEq(vault.collectedFees(address(tokenA)), takerFee);
    }

    function testFuzz_SettleTradeWithMakerRebate(
        uint256 makerAmount,
        uint256 takerAmount,
        uint256 takerFee,
        uint256 makerRebate
    ) public {
        makerAmount = bound(makerAmount, 1e18, 10_000e18);
        takerAmount = bound(takerAmount, 1e18, 10_000e18);
        takerFee = bound(takerFee, 100, makerAmount / 10); // Min fee, bounded by makerGives
        makerRebate = bound(makerRebate, 0, takerFee / 2); // Rebate <= half of taker fee

        int256 makerFee = -int256(makerRebate); // Negative = rebate

        // Setup
        vm.prank(alice);
        vault.deposit(address(tokenA), makerAmount);
        market.lock(alice, address(tokenA), makerAmount);

        vm.prank(bob);
        vault.deposit(address(tokenB), takerAmount);

        // Settle trade
        market.settleTrade(alice, bob, address(tokenA), address(tokenB), makerAmount, takerAmount, makerFee, takerFee);

        // Fee-on-received: maker (Alice) receives full takerAmount in tokenB
        assertEq(vault.balances(address(tokenB), alice), takerAmount);

        // Taker (Bob) receives makerAmount minus taker fee in tokenA
        assertEq(vault.balances(address(tokenA), bob), makerAmount - takerFee);

        // Maker (Alice) receives rebate in tokenA (makerGivesToken)
        assertEq(vault.balances(address(tokenA), alice), makerRebate);

        // Protocol fees in tokenA (makerGivesToken): takerFee - makerRebate
        uint256 protocolFee = takerFee - makerRebate;
        assertEq(vault.collectedFees(address(tokenA)), protocolFee);
    }

    // ============ Balance Accounting Fuzz Tests ============

    function testFuzz_TotalDepositedTracking(uint256[] memory amounts) public {
        vm.assume(amounts.length > 0 && amounts.length <= 10);

        uint256 expectedTotal = 0;

        for (uint256 i = 0; i < amounts.length; i++) {
            amounts[i] = bound(amounts[i], 1e18, 10_000e18);
            expectedTotal += amounts[i];

            vm.prank(alice);
            vault.deposit(address(tokenA), amounts[i]);
        }

        assertEq(vault.totalDeposited(address(tokenA)), expectedTotal);
    }

    function testFuzz_MultipleUsersIndependent(uint256 aliceAmount, uint256 bobAmount) public {
        aliceAmount = bound(aliceAmount, 1e18, 100_000e18);
        bobAmount = bound(bobAmount, 1e18, 100_000e18);

        vm.prank(alice);
        vault.deposit(address(tokenA), aliceAmount);

        vm.prank(bob);
        vault.deposit(address(tokenA), bobAmount);

        assertEq(vault.balances(address(tokenA), alice), aliceAmount);
        assertEq(vault.balances(address(tokenA), bob), bobAmount);
        assertEq(vault.totalDeposited(address(tokenA)), aliceAmount + bobAmount);

        // Alice withdrawal doesn't affect Bob
        vm.prank(alice);
        vault.withdraw(address(tokenA), aliceAmount / 2);

        assertEq(vault.balances(address(tokenA), alice), aliceAmount - aliceAmount / 2);
        assertEq(vault.balances(address(tokenA), bob), bobAmount);
    }

    // ============ Token Allowlist Fuzz Tests ============

    function testFuzz_TokenAllowlist(uint256 amount) public {
        amount = bound(amount, 1e18, 100_000e18);

        // Enable allowlist
        vault.setTokenAllowlistEnabled(true);

        // Try to deposit non-allowed token
        vm.prank(alice);
        vm.expectRevert(LuaRexVault.TokenNotAllowed.selector);
        vault.deposit(address(tokenA), amount);

        // Allow token
        vault.allowToken(address(tokenA));

        // Now deposit should work
        vm.prank(alice);
        vault.deposit(address(tokenA), amount);

        assertEq(vault.balances(address(tokenA), alice), amount);
    }

    // ============ Emergency Functions Fuzz Tests ============

    function testFuzz_EmergencyUnlock(uint256 depositAmount, uint256 lockAmount) public {
        depositAmount = bound(depositAmount, 1e18, 100_000e18);
        lockAmount = bound(lockAmount, 1, depositAmount);

        vm.prank(alice);
        vault.deposit(address(tokenA), depositAmount);

        market.lock(alice, address(tokenA), lockAmount);

        // Deauthorize market
        vault.deauthorizeMarket(address(market));

        // Emergency unlock
        vault.emergencyUnlock(address(market), alice, address(tokenA));

        // Funds should be unlocked
        assertEq(vault.getAvailableBalance(alice, address(tokenA)), depositAmount);
        assertEq(vault.totalLocked(address(tokenA), alice), 0);
    }

    // ============ Edge Cases ============

    function testFuzz_ZeroAmountDeposit() public {
        vm.prank(alice);
        vm.expectRevert(LuaRexVault.InvalidAmount.selector);
        vault.deposit(address(tokenA), 0);
    }

    function testFuzz_ZeroAmountWithdraw() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 1e18);

        vm.prank(alice);
        vm.expectRevert(LuaRexVault.InvalidAmount.selector);
        vault.withdraw(address(tokenA), 0);
    }

    function testFuzz_CannotLockMoreThanAvailable(uint256 depositAmount, uint256 lockAmount) public {
        depositAmount = bound(depositAmount, 1e18, 100_000e18);
        lockAmount = bound(lockAmount, depositAmount + 1, depositAmount * 2);

        vm.prank(alice);
        vault.deposit(address(tokenA), depositAmount);

        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        market.lock(alice, address(tokenA), lockAmount);
    }

    // ============ Extreme Fee Settlement Tests ============

    function testFuzz_SettleTradePositiveMakerFeeExtreme(
        uint256 makerAmount,
        uint256 takerAmount,
        uint256 takerFeeBps,
        uint256 makerFeeBps
    ) public {
        makerAmount = bound(makerAmount, 1e18, 10_000e18);
        takerAmount = bound(takerAmount, 1e18, 10_000e18);
        takerFeeBps = bound(takerFeeBps, 0, 5000); // up to 50%
        makerFeeBps = bound(makerFeeBps, 0, 5000);

        uint256 takerFeeAmt = (makerAmount * takerFeeBps) / 100_000;
        int256 makerFeeAmt = int256((makerAmount * makerFeeBps) / 100_000);
        uint256 totalFee = takerFeeAmt + uint256(makerFeeAmt);

        // Skip if fees would exceed amount
        vm.assume(totalFee <= makerAmount);

        vm.prank(alice);
        vault.deposit(address(tokenA), makerAmount);
        market.lock(alice, address(tokenA), makerAmount);

        vm.prank(bob);
        vault.deposit(address(tokenB), takerAmount);

        market.settleTrade(alice, bob, address(tokenA), address(tokenB), makerAmount, takerAmount, makerFeeAmt, takerFeeAmt);

        // Verify accounting invariant for both tokens
        uint256 actualA = tokenA.balanceOf(address(vault));
        uint256 accountedA = vault.totalDeposited(address(tokenA)) + vault.collectedFees(address(tokenA));
        assertEq(actualA, accountedA, "TokenA: actual != accounted");

        uint256 actualB = tokenB.balanceOf(address(vault));
        uint256 accountedB = vault.totalDeposited(address(tokenB)) + vault.collectedFees(address(tokenB));
        assertEq(actualB, accountedB, "TokenB: actual != accounted");
    }

    function testFuzz_SettleTradeNegativeMakerFeeExtreme(
        uint256 makerAmount,
        uint256 takerAmount,
        uint256 takerFeeBps,
        uint256 makerRebateBps
    ) public {
        makerAmount = bound(makerAmount, 1e18, 10_000e18);
        takerAmount = bound(takerAmount, 1e18, 10_000e18);
        takerFeeBps = bound(takerFeeBps, 1, 5000); // at least 1 bps for rebate
        makerRebateBps = bound(makerRebateBps, 0, takerFeeBps); // rebate <= taker fee

        uint256 takerFeeAmt = (makerAmount * takerFeeBps) / 100_000;
        uint256 makerRebateAmt = (makerAmount * makerRebateBps) / 100_000;
        int256 makerFeeAmt = -int256(makerRebateAmt);

        // Skip if taker fee exceeds amount
        vm.assume(takerFeeAmt <= makerAmount);

        vm.prank(alice);
        vault.deposit(address(tokenA), makerAmount);
        market.lock(alice, address(tokenA), makerAmount);

        vm.prank(bob);
        vault.deposit(address(tokenB), takerAmount);

        market.settleTrade(alice, bob, address(tokenA), address(tokenB), makerAmount, takerAmount, makerFeeAmt, takerFeeAmt);

        // Maker receives rebate in makerGivesToken
        assertEq(vault.balances(address(tokenA), alice), makerRebateAmt, "Maker rebate incorrect");

        // Taker receives makerAmount minus takerFee
        assertEq(vault.balances(address(tokenA), bob), makerAmount - takerFeeAmt, "Taker receives incorrect");

        // Protocol fee = takerFee - rebate
        uint256 protocolFee = takerFeeAmt - makerRebateAmt;
        assertEq(vault.collectedFees(address(tokenA)), protocolFee, "Protocol fee incorrect");

        // Accounting invariant
        uint256 actualA = tokenA.balanceOf(address(vault));
        uint256 accountedA = vault.totalDeposited(address(tokenA)) + vault.collectedFees(address(tokenA));
        assertEq(actualA, accountedA, "TokenA: actual != accounted after rebate trade");
    }

    // ============ DepositFor Equivalence ============

    function testFuzz_DepositForEquivalence(uint256 amount) public {
        amount = bound(amount, 1e18, 100_000e18);

        // Direct deposit by alice
        vm.prank(alice);
        vault.deposit(address(tokenA), amount);

        uint256 balanceAfterDirect = vault.balances(address(tokenA), alice);
        uint256 totalAfterDirect = vault.totalDeposited(address(tokenA));

        // DepositFor by router for bob (same amount)
        tokenA.mint(router, amount);
        vm.startPrank(router);
        tokenA.approve(address(vault), type(uint256).max);
        vault.depositFor(address(tokenA), amount, bob);
        vm.stopPrank();

        uint256 balanceBob = vault.balances(address(tokenA), bob);
        uint256 totalAfterBoth = vault.totalDeposited(address(tokenA));

        // Both produce identical per-user balance
        assertEq(balanceAfterDirect, amount, "Direct deposit balance mismatch");
        assertEq(balanceBob, amount, "DepositFor balance mismatch");
        assertEq(totalAfterBoth, totalAfterDirect + amount, "TotalDeposited not additive");
    }

    // ============ RescueTokens Boundaries ============

    function testFuzz_RescueTokensBoundaries(uint256 depositAmount, uint256 extraAmount) public {
        depositAmount = bound(depositAmount, 1e18, 100_000e18);
        extraAmount = bound(extraAmount, 1, 10_000e18);

        // Normal deposit
        vm.prank(alice);
        vault.deposit(address(tokenA), depositAmount);

        // Send extra tokens directly to vault (bypassing deposit)
        tokenA.mint(address(vault), extraAmount);

        address rescueTo = makeAddr("rescueTo");
        vault.rescueTokens(address(tokenA), rescueTo);

        assertEq(tokenA.balanceOf(rescueTo), extraAmount, "Rescued incorrect amount");

        // Second rescue should revert — nothing left to rescue
        vm.expectRevert(LuaRexVault.NoTokensToRescue.selector);
        vault.rescueTokens(address(tokenA), rescueTo);
    }

    // ============ Pause Without Lockdown ============

    function testFuzz_PauseWithoutLockdown_WithdrawWorks(uint256 depositAmount, uint256 withdrawAmount) public {
        depositAmount = bound(depositAmount, 2e18, 100_000e18);
        withdrawAmount = bound(withdrawAmount, 1, depositAmount);

        vm.prank(alice);
        vault.deposit(address(tokenA), depositAmount);

        // Pause vault
        vault.pause();

        // Deposit should be blocked
        vm.prank(bob);
        vm.expectRevert();
        vault.deposit(address(tokenB), 1e18);

        // Withdraw should still work (withdraw is not paused)
        vm.prank(alice);
        vault.withdraw(address(tokenA), withdrawAmount);

        assertEq(vault.balances(address(tokenA), alice), depositAmount - withdrawAmount);

        // Unpause should restore deposit capability (not in lockdown)
        vault.unpause();

        vm.prank(bob);
        vault.deposit(address(tokenB), 1e18);
        assertEq(vault.balances(address(tokenB), bob), 1e18);
    }

}
