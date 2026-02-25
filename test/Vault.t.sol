// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {LuaRexVault} from "../src/LuaRexVault.sol";
import {Orderbook} from "../src/Orderbook.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {OrderbookFactory, IOrderbookSetup} from "../src/OrderbookFactory.sol";
import {OrderbookDeployer} from "../src/OrderbookDeployer.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

// ============================================================
//  Shared Helper / Mock Contracts
// ============================================================

contract MockToken is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Mock fee-on-transfer token that takes 1% on every transfer
contract FeeOnTransferToken is ERC20 {
    uint256 public constant FEE_PERCENT = 1; // 1%

    constructor() ERC20("Fee Token", "FEE") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (from != address(0) && to != address(0)) {
            // Take 1% fee on transfers (not mints/burns)
            uint256 fee = amount / 100;
            uint256 amountAfterFee = amount - fee;
            super._update(from, to, amountAfterFee);
            // Fee is burned
            super._update(from, address(0), fee);
        } else {
            super._update(from, to, amount);
        }
    }
}

/// @dev Mock rebasing token that can change balances
contract RebasingToken is ERC20 {
    uint256 public multiplier = 100; // 100 = 1x
    mapping(address => uint256) private _shares;
    uint256 private _totalShares;

    constructor() ERC20("Rebasing Token", "REBASE") {}

    function mint(address to, uint256 amount) external {
        _shares[to] += amount;
        _totalShares += amount;
    }

    function setMultiplier(uint256 newMultiplier) external {
        multiplier = newMultiplier;
    }

    function balanceOf(address account) public view override returns (uint256) {
        return (_shares[account] * multiplier) / 100;
    }

    function totalSupply() public view override returns (uint256) {
        return (_totalShares * multiplier) / 100;
    }

    function _update(address from, address to, uint256 amount) internal override {
        uint256 shares = (amount * 100) / multiplier;
        if (from != address(0)) {
            _shares[from] -= shares;
        }
        if (to != address(0)) {
            _shares[to] += shares;
        }
        if (from == address(0)) {
            _totalShares += shares;
        } else if (to == address(0)) {
            _totalShares -= shares;
        }
    }
}

contract MockMarket {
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

/// @dev Mock market that can call vault.settleTrade directly for testing revert cases
contract MockMarketSettleOnly {
    LuaRexVault public vault;

    constructor(address _vault) {
        vault = LuaRexVault(_vault);
    }

    function doSettle(
        address maker,
        address taker,
        address makerToken,
        address takerToken,
        uint256 makerAmt,
        uint256 takerAmt,
        int256 mFee,
        uint256 tFee
    ) external {
        vault.settleTrade(maker, taker, makerToken, takerToken, makerAmt, takerAmt, mFee, tFee);
    }
}

contract MockRouter {
    LuaRexVault public vault;

    constructor(address _vault) {
        vault = LuaRexVault(_vault);
    }

    function depositFor(address token, uint256 amount, address user) external {
        ERC20(token).transferFrom(msg.sender, address(this), amount);
        ERC20(token).approve(address(vault), amount);
        vault.depositFor(token, amount, user);
    }

    function withdrawFor(address token, uint256 amount, address user, address recipient) external {
        vault.withdrawFor(token, amount, user, recipient);
    }
}

contract ReentrancyAttacker {
    LuaRexVault public vault;
    MockToken public token;
    bool public attacking;

    constructor(address _vault, address _token) {
        vault = LuaRexVault(_vault);
        token = MockToken(_token);
    }

    function attack() external {
        attacking = true;
        vault.withdraw(address(token), 50e18);
    }

    // This would be called during token transfer if it was a malicious token
    function onTokenTransfer() external {
        if (attacking) {
            attacking = false;
            // Try to reenter
            vault.withdraw(address(token), 50e18);
        }
    }
}

/// @dev Token that reverts on transfer to blacklisted addresses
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

/// @dev Simple router for tests (supports Orderbook operations)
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
        Orderbook orderbook,
        Orderbook.Side side,
        uint256 price,
        uint256 amount,
        Orderbook.OrderType orderType
    ) external returns (uint256) {
        return orderbook.createOrderFor(msg.sender, side, price, amount, orderType);
    }

    function createOrder(
        Orderbook orderbook,
        Orderbook.Side side,
        uint256 price,
        uint256 amount
    ) external returns (uint256) {
        return orderbook.createOrderFor(msg.sender, side, price, amount, Orderbook.OrderType.GTC);
    }

    function cancelOrder(Orderbook orderbook, uint256 orderId) external {
        orderbook.cancelOrderFor(msg.sender, orderId);
    }

    function editOrder(Orderbook orderbook, uint256 orderId, uint256 newPrice, uint256 newAmount) external {
        orderbook.editOrderFor(msg.sender, orderId, newPrice, newAmount);
    }


}

// ============================================================
//  LuaRexVault Core Tests (from LuaRexVault.t.sol)
// ============================================================

contract LuaRexVaultTest is Test {
    LuaRexVault public vault;
    MockToken public tokenA;
    MockToken public tokenB;
    MockMarket public market;
    MockRouter public router;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");

    function setUp() public {
        vm.startPrank(owner);

        // Deploy vault
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        // Deploy tokens
        tokenA = new MockToken("Token A", "TKNA");
        tokenB = new MockToken("Token B", "TKNB");

        // Deploy mock market and router
        market = new MockMarket(address(vault));
        router = new MockRouter(address(vault));

        // Authorize market and router
        vault.authorizeMarket(address(market));
        vault.setTrustedRouter(address(router));

        vm.stopPrank();

        // Mint tokens to users
        tokenA.mint(alice, 1000e18);
        tokenA.mint(bob, 1000e18);
        tokenB.mint(alice, 1000e18);
        tokenB.mint(bob, 1000e18);

        // Approve vault for direct deposits
        vm.prank(alice);
        tokenA.approve(address(vault), type(uint256).max);
        vm.prank(alice);
        tokenB.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        tokenA.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        tokenB.approve(address(vault), type(uint256).max);

        // Approve router for depositFor
        vm.prank(alice);
        tokenA.approve(address(router), type(uint256).max);
        vm.prank(alice);
        tokenB.approve(address(router), type(uint256).max);
    }

    // ============ Deposit Tests ============

    function test_Deposit() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        assertEq(vault.getBalance(alice, address(tokenA)), 100e18);
        assertEq(vault.getAvailableBalance(alice, address(tokenA)), 100e18);
        assertEq(tokenA.balanceOf(alice), 900e18);
        assertEq(tokenA.balanceOf(address(vault)), 100e18);
    }

    function test_DepositMultipleTokens() public {
        vm.startPrank(alice);
        vault.deposit(address(tokenA), 100e18);
        vault.deposit(address(tokenB), 200e18);
        vm.stopPrank();

        assertEq(vault.getBalance(alice, address(tokenA)), 100e18);
        assertEq(vault.getBalance(alice, address(tokenB)), 200e18);
    }

    function test_DepositMultipleUsers() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        vm.prank(bob);
        vault.deposit(address(tokenA), 50e18);

        assertEq(vault.getBalance(alice, address(tokenA)), 100e18);
        assertEq(vault.getBalance(bob, address(tokenA)), 50e18);
    }

    function test_DepositFor() public {
        vm.prank(alice);
        router.depositFor(address(tokenA), 100e18, bob);

        // Alice's balance unchanged (tokens taken from alice)
        assertEq(vault.getBalance(alice, address(tokenA)), 0);
        // Bob receives the deposit
        assertEq(vault.getBalance(bob, address(tokenA)), 100e18);
    }

    function test_RevertDepositZeroAmount() public {
        vm.prank(alice);
        vm.expectRevert(LuaRexVault.InvalidAmount.selector);
        vault.deposit(address(tokenA), 0);
    }

    function test_RevertDepositForZeroAddress() public {
        vm.prank(alice);
        vm.expectRevert(LuaRexVault.ZeroAddress.selector);
        router.depositFor(address(tokenA), 100e18, address(0));
    }

    function test_RevertDepositForNotTrustedRouter() public {
        MockRouter untrustedRouter = new MockRouter(address(vault));

        vm.startPrank(alice);
        tokenA.approve(address(untrustedRouter), type(uint256).max);

        vm.expectRevert(LuaRexVault.NotTrustedRouter.selector);
        untrustedRouter.depositFor(address(tokenA), 100e18, bob);
        vm.stopPrank();
    }

    function test_RevertDepositWhenPaused() public {
        vm.prank(owner);
        vault.pause();

        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vault.deposit(address(tokenA), 100e18);
    }

    // ============ Withdraw Tests ============

    function test_Withdraw() public {
        vm.startPrank(alice);
        vault.deposit(address(tokenA), 100e18);
        vault.withdraw(address(tokenA), 50e18);
        vm.stopPrank();

        assertEq(vault.getBalance(alice, address(tokenA)), 50e18);
        assertEq(tokenA.balanceOf(alice), 950e18);
    }

    function test_WithdrawAll() public {
        vm.startPrank(alice);
        vault.deposit(address(tokenA), 100e18);
        vault.withdraw(address(tokenA), 100e18);
        vm.stopPrank();

        assertEq(vault.getBalance(alice, address(tokenA)), 0);
        assertEq(tokenA.balanceOf(alice), 1000e18);
    }

    function test_WithdrawFor() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        vm.prank(alice);
        router.withdrawFor(address(tokenA), 50e18, alice, bob);

        // Alice's vault balance decreased
        assertEq(vault.getBalance(alice, address(tokenA)), 50e18);
        // Bob received the tokens
        assertEq(tokenA.balanceOf(bob), 1050e18);
    }

    function test_RevertWithdrawZeroAmount() public {
        vm.startPrank(alice);
        vault.deposit(address(tokenA), 100e18);

        vm.expectRevert(LuaRexVault.InvalidAmount.selector);
        vault.withdraw(address(tokenA), 0);
        vm.stopPrank();
    }

    function test_RevertWithdrawInsufficientBalance() public {
        vm.startPrank(alice);
        vault.deposit(address(tokenA), 100e18);

        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        vault.withdraw(address(tokenA), 150e18);
        vm.stopPrank();
    }

    function test_RevertWithdrawLockedFunds() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        // Lock 60 tokens
        market.lock(alice, address(tokenA), 60e18);

        // Try to withdraw more than available (100 - 60 = 40 available)
        vm.prank(alice);
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        vault.withdraw(address(tokenA), 50e18);

        // Should succeed with 40
        vm.prank(alice);
        vault.withdraw(address(tokenA), 40e18);

        assertEq(vault.getBalance(alice, address(tokenA)), 60e18);
        assertEq(vault.getAvailableBalance(alice, address(tokenA)), 0);
    }

    // ============ Lock/Unlock Tests ============

    function test_Lock() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        market.lock(alice, address(tokenA), 30e18);

        assertEq(vault.getBalance(alice, address(tokenA)), 100e18);
        assertEq(vault.getAvailableBalance(alice, address(tokenA)), 70e18);
        assertEq(vault.getLockedBalance(address(market), alice, address(tokenA)), 30e18);
        assertEq(vault.getTotalLockedBalance(alice, address(tokenA)), 30e18);
    }

    function test_LockMultipleTimes() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        market.lock(alice, address(tokenA), 20e18);
        market.lock(alice, address(tokenA), 30e18);

        assertEq(vault.getLockedBalance(address(market), alice, address(tokenA)), 50e18);
        assertEq(vault.getAvailableBalance(alice, address(tokenA)), 50e18);
    }

    function test_Unlock() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        market.lock(alice, address(tokenA), 50e18);
        market.unlock(alice, address(tokenA), 20e18);

        assertEq(vault.getLockedBalance(address(market), alice, address(tokenA)), 30e18);
        assertEq(vault.getAvailableBalance(alice, address(tokenA)), 70e18);
    }

    function test_UnlockAll() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        market.lock(alice, address(tokenA), 50e18);
        market.unlock(alice, address(tokenA), 50e18);

        assertEq(vault.getLockedBalance(address(market), alice, address(tokenA)), 0);
        assertEq(vault.getAvailableBalance(alice, address(tokenA)), 100e18);
    }

    function test_RevertLockInsufficientBalance() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        market.lock(alice, address(tokenA), 150e18);
    }

    function test_RevertLockZeroAmount() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        vm.expectRevert(LuaRexVault.InvalidAmount.selector);
        market.lock(alice, address(tokenA), 0);
    }

    function test_RevertUnlockInsufficientLocked() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        market.lock(alice, address(tokenA), 30e18);

        vm.expectRevert(LuaRexVault.InsufficientLockedBalance.selector);
        market.unlock(alice, address(tokenA), 50e18);
    }

    function test_RevertLockNotAuthorizedMarket() public {
        MockMarket unauthorizedMarket = new MockMarket(address(vault));

        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        vm.expectRevert(LuaRexVault.NotAuthorizedMarket.selector);
        unauthorizedMarket.lock(alice, address(tokenA), 50e18);
    }

    // ============ Trade Settlement Tests ============

    function test_SettleTrade() public {
        // Alice deposits tokenA (will be maker selling)
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        // Bob deposits tokenB (will be taker buying)
        vm.prank(bob);
        vault.deposit(address(tokenB), 500e18);

        // Lock Alice's tokens (simulating order creation)
        market.lock(alice, address(tokenA), 10e18);

        // Settle trade: Alice sells 10 tokenA, Bob pays 50 tokenB
        // Maker fee: -5 bps (rebate), Taker fee: 30 bps
        int256 makerFee = -25e15; // -0.05% of 50 = -0.025
        uint256 takerFee = 15e16; // 0.3% of 50 = 0.15

        market.settleTrade(
            alice, // maker
            bob, // taker
            address(tokenA), // maker gives
            address(tokenB), // taker gives
            10e18, // maker gives amount
            50e18, // taker gives amount (cost)
            makerFee, // maker fee (negative = rebate)
            takerFee // taker fee
        );

        // Alice (maker): lost 10 tokenA, gained full 50 tokenB, plus rebate in tokenA
        assertEq(vault.getBalance(alice, address(tokenA)), 90e18 + 25e15); // includes 5bps rebate on 10e18
        assertEq(vault.getBalance(alice, address(tokenB)), 50e18);

        // Bob (taker): gained (10 - takerFee) tokenA, lost 50 tokenB
        assertEq(vault.getBalance(bob, address(tokenA)), 10e18 - 15e16); // full 30bps taker fee on 10e18
        assertEq(vault.getBalance(bob, address(tokenB)), 450e18);

        // Protocol fees in makerGivesToken (tokenA): takerFee - makerRebate = 0.15 - 0.025 = 0.125
        assertEq(vault.collectedFees(address(tokenA)), 125e15);
    }

    function test_SettleTradePositiveMakerFee() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        vm.prank(bob);
        vault.deposit(address(tokenB), 500e18);

        market.lock(alice, address(tokenA), 10e18);

        // Both fees positive
        int256 makerFee = 25e15; // 0.05% of 50
        uint256 takerFee = 15e16; // 0.3% of 50

        market.settleTrade(alice, bob, address(tokenA), address(tokenB), 10e18, 50e18, makerFee, takerFee);

        // Alice (maker): lost 10 tokenA, gained full 50 tokenB (fee-on-received: maker gets full payment)
        assertEq(vault.getBalance(alice, address(tokenA)), 90e18);
        assertEq(vault.getBalance(alice, address(tokenB)), 50e18);

        // Fees collected in makerGivesToken (tokenA): takerFee + makerFee = 0.15 + 0.025 = 0.175
        assertEq(vault.collectedFees(address(tokenA)), 175e15);
    }

    function test_RevertSettleTradeInsufficientLocked() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        vm.prank(bob);
        vault.deposit(address(tokenB), 500e18);

        // Lock less than trade amount
        market.lock(alice, address(tokenA), 5e18);

        vm.expectRevert(LuaRexVault.InsufficientLockedBalance.selector);
        market.settleTrade(
            alice,
            bob,
            address(tokenA),
            address(tokenB),
            10e18, // trying to settle 10, only 5 locked
            50e18,
            0,
            0
        );
    }

    function test_RevertSettleTradeTakerInsufficientBalance() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        vm.prank(bob);
        vault.deposit(address(tokenB), 30e18); // Not enough

        market.lock(alice, address(tokenA), 10e18);

        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        market.settleTrade(
            alice,
            bob,
            address(tokenA),
            address(tokenB),
            10e18,
            50e18, // Bob only has 30
            0,
            0
        );
    }

    // ============ Admin Functions Tests ============

    function test_AuthorizeMarket() public {
        MockMarket newMarket = new MockMarket(address(vault));

        vm.prank(owner);
        vault.authorizeMarket(address(newMarket));

        assertTrue(vault.authorizedMarkets(address(newMarket)));
    }

    function test_DeauthorizeMarket() public {
        vm.prank(owner);
        vault.deauthorizeMarket(address(market));

        assertFalse(vault.authorizedMarkets(address(market)));

        // Market can no longer lock
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        vm.expectRevert(LuaRexVault.NotAuthorizedMarket.selector);
        market.lock(alice, address(tokenA), 50e18);
    }

    function test_RevertAuthorizeZeroAddress() public {
        vm.prank(owner);
        vm.expectRevert(LuaRexVault.ZeroAddress.selector);
        vault.authorizeMarket(address(0));
    }

    function test_RevertAuthorizeAlreadyAuthorized() public {
        vm.prank(owner);
        vm.expectRevert(LuaRexVault.MarketAlreadyAuthorized.selector);
        vault.authorizeMarket(address(market));
    }

    function test_RevertDeauthorizeNotAuthorized() public {
        MockMarket newMarket = new MockMarket(address(vault));

        vm.prank(owner);
        vm.expectRevert(LuaRexVault.MarketNotAuthorized.selector);
        vault.deauthorizeMarket(address(newMarket));
    }

    function test_RevertAuthorizeNotOwner() public {
        MockMarket newMarket = new MockMarket(address(vault));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vault.authorizeMarket(address(newMarket));
    }

    function test_SetTrustedRouter() public {
        MockRouter newRouter = new MockRouter(address(vault));

        vm.prank(owner);
        vault.setTrustedRouter(address(newRouter));

        assertEq(vault.trustedRouter(), address(newRouter));
    }

    function test_RevertSetTrustedRouterNotOwner() public {
        MockRouter newRouter = new MockRouter(address(vault));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vault.setTrustedRouter(address(newRouter));
    }

    // ============ Fee Withdrawal Tests ============

    function test_WithdrawFees() public {
        // Generate fees through a trade
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        vm.prank(bob);
        vault.deposit(address(tokenB), 500e18);

        market.lock(alice, address(tokenA), 10e18);

        market.settleTrade(
            alice,
            bob,
            address(tokenA),
            address(tokenB),
            10e18,
            50e18,
            0, // no maker fee
            5e18 // 5 taker fee (deducted from makerGivesToken = tokenA)
        );

        uint256 ownerBalanceBefore = tokenA.balanceOf(owner);

        vm.prank(owner);
        vault.withdrawFees(address(tokenA), owner);

        assertEq(vault.collectedFees(address(tokenA)), 0);
        assertEq(tokenA.balanceOf(owner), ownerBalanceBefore + 5e18);
    }

    function test_RevertWithdrawFeesZero() public {
        vm.prank(owner);
        vm.expectRevert(LuaRexVault.InvalidAmount.selector);
        vault.withdrawFees(address(tokenA), owner);
    }

    function test_RevertWithdrawFeesNotOwner() public {
        // Generate some fees
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);
        vm.prank(bob);
        vault.deposit(address(tokenB), 500e18);
        market.lock(alice, address(tokenA), 10e18);
        market.settleTrade(alice, bob, address(tokenA), address(tokenB), 10e18, 50e18, 0, 5e18);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vault.withdrawFees(address(tokenA), owner);
    }

    // ============ Pause Tests ============

    function test_Pause() public {
        vm.prank(owner);
        vault.pause();

        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vault.deposit(address(tokenA), 100e18);
    }

    function test_Unpause() public {
        vm.startPrank(owner);
        vault.pause();
        vault.unpause();
        vm.stopPrank();

        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        assertEq(vault.getBalance(alice, address(tokenA)), 100e18);
    }

    function test_RevertPauseNotOwner() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vault.pause();
    }

    function test_WithdrawWhenPaused() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        vm.prank(owner);
        vault.pause();

        // Withdrawals should still work when paused
        vm.prank(alice);
        vault.withdraw(address(tokenA), 50e18);

        assertEq(vault.getBalance(alice, address(tokenA)), 50e18);
    }

    // ============ View Functions Tests ============

    function test_GetBalance() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        assertEq(vault.getBalance(alice, address(tokenA)), 100e18);
        assertEq(vault.getBalance(bob, address(tokenA)), 0);
    }

    function test_GetAvailableBalance() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        market.lock(alice, address(tokenA), 30e18);

        assertEq(vault.getBalance(alice, address(tokenA)), 100e18);
        assertEq(vault.getAvailableBalance(alice, address(tokenA)), 70e18);
    }

    function test_GetLockedBalance() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        market.lock(alice, address(tokenA), 30e18);

        assertEq(vault.getLockedBalance(address(market), alice, address(tokenA)), 30e18);
    }

    function test_GetTotalLockedBalance() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        // Authorize another market
        MockMarket market2 = new MockMarket(address(vault));
        vm.prank(owner);
        vault.authorizeMarket(address(market2));

        // Lock from both markets
        market.lock(alice, address(tokenA), 20e18);
        market2.lock(alice, address(tokenA), 30e18);

        assertEq(vault.getLockedBalance(address(market), alice, address(tokenA)), 20e18);
        assertEq(vault.getLockedBalance(address(market2), alice, address(tokenA)), 30e18);
        assertEq(vault.getTotalLockedBalance(alice, address(tokenA)), 50e18);
        assertEq(vault.getAvailableBalance(alice, address(tokenA)), 50e18);
    }

    // ============ Event Tests ============

    function test_EmitDeposit() public {
        vm.prank(alice);
        vm.expectEmit(true, true, false, true);
        emit LuaRexVault.Deposit(alice, address(tokenA), 100e18);
        vault.deposit(address(tokenA), 100e18);
    }

    function test_EmitWithdraw() public {
        vm.startPrank(alice);
        vault.deposit(address(tokenA), 100e18);

        vm.expectEmit(true, true, false, true);
        emit LuaRexVault.Withdraw(alice, address(tokenA), 50e18);
        vault.withdraw(address(tokenA), 50e18);
        vm.stopPrank();
    }

    function test_EmitLocked() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        vm.expectEmit(true, true, true, true);
        emit LuaRexVault.Locked(address(market), alice, address(tokenA), 30e18);
        market.lock(alice, address(tokenA), 30e18);
    }

    function test_EmitUnlocked() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);
        market.lock(alice, address(tokenA), 30e18);

        vm.expectEmit(true, true, true, true);
        emit LuaRexVault.Unlocked(address(market), alice, address(tokenA), 20e18);
        market.unlock(alice, address(tokenA), 20e18);
    }

    function test_EmitMarketAuthorized() public {
        MockMarket newMarket = new MockMarket(address(vault));

        vm.prank(owner);
        vm.expectEmit(true, false, false, false);
        emit LuaRexVault.MarketAuthorized(address(newMarket));
        vault.authorizeMarket(address(newMarket));
    }

    function test_EmitMarketDeauthorized() public {
        vm.prank(owner);
        vm.expectEmit(true, false, false, false);
        emit LuaRexVault.MarketDeauthorized(address(market));
        vault.deauthorizeMarket(address(market));
    }

    function test_EmitTrustedRouterUpdated() public {
        MockRouter newRouter = new MockRouter(address(vault));

        vm.prank(owner);
        vm.expectEmit(true, false, false, false);
        emit LuaRexVault.TrustedRouterUpdated(address(newRouter));
        vault.setTrustedRouter(address(newRouter));
    }

    function test_EmitFeesWithdrawn() public {
        // Generate fees (fee-on-received: fees in makerGivesToken = tokenA)
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);
        vm.prank(bob);
        vault.deposit(address(tokenB), 500e18);
        market.lock(alice, address(tokenA), 10e18);
        market.settleTrade(alice, bob, address(tokenA), address(tokenB), 10e18, 50e18, 0, 5e18);

        vm.prank(owner);
        vm.expectEmit(true, true, false, true);
        emit LuaRexVault.FeesWithdrawn(address(tokenA), owner, 5e18);
        vault.withdrawFees(address(tokenA), owner);
    }

    // ============ Edge Case Tests ============

    function test_MultipleMarketsLockSameUser() public {
        MockMarket market2 = new MockMarket(address(vault));
        vm.prank(owner);
        vault.authorizeMarket(address(market2));

        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        market.lock(alice, address(tokenA), 30e18);
        market2.lock(alice, address(tokenA), 20e18);

        // Each market has its own locked amount
        assertEq(vault.getLockedBalance(address(market), alice, address(tokenA)), 30e18);
        assertEq(vault.getLockedBalance(address(market2), alice, address(tokenA)), 20e18);

        // Total locked is sum
        assertEq(vault.getTotalLockedBalance(alice, address(tokenA)), 50e18);
        assertEq(vault.getAvailableBalance(alice, address(tokenA)), 50e18);

        // Unlock from one market doesn't affect the other
        market.unlock(alice, address(tokenA), 30e18);
        assertEq(vault.getTotalLockedBalance(alice, address(tokenA)), 20e18);
        assertEq(vault.getAvailableBalance(alice, address(tokenA)), 80e18);
    }

    function test_SettleTradeUnlocksCorrectly() public {
        vm.prank(alice);
        vault.deposit(address(tokenA), 100e18);

        vm.prank(bob);
        vault.deposit(address(tokenB), 500e18);

        // Lock 50 tokens
        market.lock(alice, address(tokenA), 50e18);

        // Settle only 10 tokens
        market.settleTrade(alice, bob, address(tokenA), address(tokenB), 10e18, 50e18, 0, 0);

        // 40 tokens should still be locked
        assertEq(vault.getLockedBalance(address(market), alice, address(tokenA)), 40e18);
        assertEq(vault.getBalance(alice, address(tokenA)), 90e18);
        assertEq(vault.getAvailableBalance(alice, address(tokenA)), 50e18); // 90 - 40
    }

    function test_LargeNumbersAccuracy() public {
        // Test with very large numbers
        tokenA.mint(alice, type(uint128).max);
        tokenB.mint(bob, type(uint128).max);

        vm.prank(alice);
        vault.deposit(address(tokenA), type(uint128).max);

        assertEq(vault.getBalance(alice, address(tokenA)), type(uint128).max);

        market.lock(alice, address(tokenA), type(uint128).max / 2);

        assertEq(vault.getAvailableBalance(alice, address(tokenA)), type(uint128).max - type(uint128).max / 2);
    }

    function test_SmallNumbersAccuracy() public {
        // Test with very small numbers (1 wei)
        vm.prank(alice);
        vault.deposit(address(tokenA), 1);

        assertEq(vault.getBalance(alice, address(tokenA)), 1);

        market.lock(alice, address(tokenA), 1);

        assertEq(vault.getLockedBalance(address(market), alice, address(tokenA)), 1);
        assertEq(vault.getAvailableBalance(alice, address(tokenA)), 0);
    }
}

// --- Deposit/Withdraw Tests (from VaultDepositWithdraw.t.sol) ---

contract VaultDepositWithdrawTest is Test {
    LuaRexVault public vault;
    MockToken public token;
    FeeOnTransferToken public feeToken;
    RebasingToken public rebaseToken;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public router = makeAddr("router");

    function setUp() public {
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        token = new MockToken("Test", "TEST");
        feeToken = new FeeOnTransferToken();
        rebaseToken = new RebasingToken();

        vault.setTrustedRouter(router);

        // Fund users
        token.mint(alice, 1_000_000e18);
        token.mint(bob, 1_000_000e18);
        feeToken.mint(alice, 1_000_000e18);
        rebaseToken.mint(alice, 1_000_000e18);

        // Approvals
        vm.prank(alice);
        token.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        token.approve(address(vault), type(uint256).max);
        vm.prank(alice);
        feeToken.approve(address(vault), type(uint256).max);
        vm.prank(alice);
        rebaseToken.approve(address(vault), type(uint256).max);
    }

    // ============ Basic Deposit/Withdraw Tests ============

    function test_DepositAndWithdrawFull() public {
        vm.startPrank(alice);
        vault.deposit(address(token), 100e18);
        assertEq(vault.balances(address(token), alice), 100e18);

        vault.withdraw(address(token), 100e18);
        assertEq(vault.balances(address(token), alice), 0);
        assertEq(token.balanceOf(alice), 1_000_000e18);
        vm.stopPrank();
    }

    function test_MultipleDepositsAndWithdrawals() public {
        vm.startPrank(alice);

        // Multiple deposits
        vault.deposit(address(token), 10e18);
        vault.deposit(address(token), 20e18);
        vault.deposit(address(token), 30e18);
        assertEq(vault.balances(address(token), alice), 60e18);

        // Multiple withdrawals
        vault.withdraw(address(token), 15e18);
        vault.withdraw(address(token), 25e18);
        assertEq(vault.balances(address(token), alice), 20e18);

        vault.withdraw(address(token), 20e18);
        assertEq(vault.balances(address(token), alice), 0);

        vm.stopPrank();
    }

    function test_DepositAndWithdrawDifferentUsers() public {
        // Alice deposits
        vm.prank(alice);
        vault.deposit(address(token), 100e18);

        // Bob deposits
        vm.prank(bob);
        vault.deposit(address(token), 50e18);

        // Balances are independent
        assertEq(vault.balances(address(token), alice), 100e18);
        assertEq(vault.balances(address(token), bob), 50e18);

        // Alice withdraws
        vm.prank(alice);
        vault.withdraw(address(token), 100e18);

        // Bob's balance unchanged
        assertEq(vault.balances(address(token), bob), 50e18);
    }

    // ============ Edge Case Tests ============

    function test_WithdrawExactBalance() public {
        vm.startPrank(alice);
        vault.deposit(address(token), 100e18);

        // Withdraw exact balance
        vault.withdraw(address(token), 100e18);

        assertEq(vault.balances(address(token), alice), 0);
        assertEq(vault.getAvailableBalance(alice, address(token)), 0);
        vm.stopPrank();
    }

    function test_CannotWithdrawMoreThanBalance() public {
        vm.startPrank(alice);
        vault.deposit(address(token), 100e18);

        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        vault.withdraw(address(token), 100e18 + 1);
        vm.stopPrank();
    }

    function test_CannotWithdrawWithNoDeposit() public {
        vm.prank(alice);
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        vault.withdraw(address(token), 1);
    }

    function test_CannotWithdrawZero() public {
        vm.startPrank(alice);
        vault.deposit(address(token), 100e18);

        vm.expectRevert(LuaRexVault.InvalidAmount.selector);
        vault.withdraw(address(token), 0);
        vm.stopPrank();
    }

    function test_CannotDepositZero() public {
        vm.prank(alice);
        vm.expectRevert(LuaRexVault.InvalidAmount.selector);
        vault.deposit(address(token), 0);
    }

    // ============ Large Value Tests ============

    function test_LargeDeposit() public {
        uint256 largeAmount = 1e30; // 1 trillion tokens with 18 decimals
        token.mint(alice, largeAmount);

        vm.startPrank(alice);
        token.approve(address(vault), largeAmount);
        vault.deposit(address(token), largeAmount);

        assertEq(vault.balances(address(token), alice), largeAmount);

        vault.withdraw(address(token), largeAmount);
        assertEq(vault.balances(address(token), alice), 0);
        vm.stopPrank();
    }

    function test_SmallDeposit() public {
        vm.startPrank(alice);
        vault.deposit(address(token), 1); // 1 wei

        assertEq(vault.balances(address(token), alice), 1);

        vault.withdraw(address(token), 1);
        assertEq(vault.balances(address(token), alice), 0);
        vm.stopPrank();
    }

    // ============ Pause Behavior Tests ============

    function test_CannotDepositWhenPaused() public {
        vault.pause();

        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vault.deposit(address(token), 100e18);
    }

    function test_CanWithdrawWhenPaused() public {
        vm.prank(alice);
        vault.deposit(address(token), 100e18);

        vault.pause();

        // Should still be able to withdraw when paused
        vm.prank(alice);
        vault.withdraw(address(token), 100e18);

        assertEq(vault.balances(address(token), alice), 0);
    }

    function test_CanWithdrawAllWhenPaused() public {
        vm.prank(alice);
        vault.deposit(address(token), 100e18);

        vm.prank(bob);
        vault.deposit(address(token), 50e18);

        vault.pause();

        // Both users can withdraw
        vm.prank(alice);
        vault.withdraw(address(token), 100e18);

        vm.prank(bob);
        vault.withdraw(address(token), 50e18);

        assertEq(vault.totalDeposited(address(token)), 0);
    }

    // ============ Token Allowlist Tests ============

    function test_CannotDepositNonAllowedToken() public {
        vault.setTokenAllowlistEnabled(true);

        vm.prank(alice);
        vm.expectRevert(LuaRexVault.TokenNotAllowed.selector);
        vault.deposit(address(token), 100e18);
    }

    function test_CanDepositAllowedToken() public {
        vault.setTokenAllowlistEnabled(true);
        vault.allowToken(address(token));

        vm.prank(alice);
        vault.deposit(address(token), 100e18);

        assertEq(vault.balances(address(token), alice), 100e18);
    }

    function test_CanWithdrawAfterTokenDisallowed() public {
        vault.setTokenAllowlistEnabled(true);
        vault.allowToken(address(token));

        vm.prank(alice);
        vault.deposit(address(token), 100e18);

        // Disallow token
        vault.disallowToken(address(token));

        // Should still be able to withdraw
        vm.prank(alice);
        vault.withdraw(address(token), 100e18);

        assertEq(vault.balances(address(token), alice), 0);
    }

    // ============ Fee-on-Transfer Token Tests ============

    function test_FeeOnTransferTokenIsRejected() public {
        vm.startPrank(alice);
        vm.expectRevert(LuaRexVault.FeeOnTransferNotSupported.selector);
        vault.deposit(address(feeToken), 100e18);
        vm.stopPrank();
    }

    function test_FeeOnTransferTokenMitigatedByAllowlist() public {
        // Enable allowlist and only allow normal token
        vault.setTokenAllowlistEnabled(true);
        vault.allowToken(address(token));
        // Do NOT allow feeToken

        vm.prank(alice);
        vm.expectRevert(LuaRexVault.TokenNotAllowed.selector);
        vault.deposit(address(feeToken), 100e18);
    }

    // ============ Rebasing Token Tests ============

    function test_RebasingTokenPositiveRebase() public {
        vm.startPrank(alice);
        vault.deposit(address(rebaseToken), 100e18);

        assertEq(vault.balances(address(rebaseToken), alice), 100e18);
        vm.stopPrank();

        // Simulate positive rebase (balance increases by 10%)
        rebaseToken.setMultiplier(110);

        // Alice's vault balance is still 100e18 (internal accounting)
        assertEq(vault.balances(address(rebaseToken), alice), 100e18);

        // But actual token balance in vault increased
        // Excess tokens are stuck in contract
    }

    function test_RebasingTokenNegativeRebase() public {
        vm.startPrank(alice);
        vault.deposit(address(rebaseToken), 100e18);
        vm.stopPrank();

        // Simulate negative rebase (balance decreases by 10%)
        rebaseToken.setMultiplier(90);

        // Internal accounting still shows 100e18 but actual balance is 90e18
        assertEq(vault.getBalance(alice, address(rebaseToken)), 100e18, "Internal balance unchanged after rebase");
        assertEq(rebaseToken.balanceOf(address(vault)), 90e18, "Actual balance decreased by rebase");
        // This demonstrates insolvency: vault owes 100e18 but only holds 90e18
        assertTrue(
            vault.getBalance(alice, address(rebaseToken)) > rebaseToken.balanceOf(address(vault)),
            "Vault is insolvent after negative rebase"
        );
    }

    // ============ Total Deposited Tracking Tests ============

    function test_TotalDepositedTracksCorrectly() public {
        vm.prank(alice);
        vault.deposit(address(token), 100e18);

        vm.prank(bob);
        vault.deposit(address(token), 50e18);

        assertEq(vault.totalDeposited(address(token)), 150e18);

        vm.prank(alice);
        vault.withdraw(address(token), 30e18);

        assertEq(vault.totalDeposited(address(token)), 120e18);
    }

    function test_TotalDepositedMatchesActualBalance() public {
        vm.prank(alice);
        vault.deposit(address(token), 100e18);

        vm.prank(bob);
        vault.deposit(address(token), 50e18);

        // For standard tokens, actual balance should equal totalDeposited
        assertEq(token.balanceOf(address(vault)), vault.totalDeposited(address(token)));
    }

    // ============ DepositFor/WithdrawFor Tests ============

    function test_DepositFor() public {
        token.mint(router, 100e18);

        vm.startPrank(router);
        token.approve(address(vault), 100e18);
        vault.depositFor(address(token), 100e18, alice);
        vm.stopPrank();

        assertEq(vault.balances(address(token), alice), 100e18);
    }

    function test_DepositForCannotBeCalledByNonRouter() public {
        vm.prank(alice);
        vm.expectRevert(LuaRexVault.NotTrustedRouter.selector);
        vault.depositFor(address(token), 100e18, bob);
    }

    function test_WithdrawFor() public {
        vm.prank(alice);
        vault.deposit(address(token), 100e18);

        vm.prank(router);
        vault.withdrawFor(address(token), 50e18, alice, bob);

        assertEq(vault.balances(address(token), alice), 50e18);
        assertEq(token.balanceOf(bob), 1_000_000e18 + 50e18);
    }

    function test_WithdrawForCannotBeCalledByNonRouter() public {
        vm.prank(alice);
        vault.deposit(address(token), 100e18);

        vm.prank(alice);
        vm.expectRevert(LuaRexVault.NotTrustedRouter.selector);
        vault.withdrawFor(address(token), 50e18, alice, bob);
    }

    function test_WithdrawForToZeroAddress() public {
        vm.prank(alice);
        vault.deposit(address(token), 100e18);

        vm.prank(router);
        vm.expectRevert(LuaRexVault.ZeroAddress.selector);
        vault.withdrawFor(address(token), 50e18, alice, address(0));
    }

    // ============ Concurrent Operations Tests ============

    function test_MultipleUsersDepositWithdrawConcurrently() public {
        // Simulate interleaved operations
        vm.prank(alice);
        vault.deposit(address(token), 100e18);

        vm.prank(bob);
        vault.deposit(address(token), 200e18);

        vm.prank(alice);
        vault.withdraw(address(token), 50e18);

        vm.prank(bob);
        vault.withdraw(address(token), 100e18);

        vm.prank(alice);
        vault.deposit(address(token), 25e18);

        assertEq(vault.balances(address(token), alice), 75e18);
        assertEq(vault.balances(address(token), bob), 100e18);
        assertEq(vault.totalDeposited(address(token)), 175e18);
    }

    // ============ Rescue Tokens Test ============

    function test_CannotRescueUserDeposits() public {
        vm.prank(alice);
        vault.deposit(address(token), 100e18);

        // Try to rescue tokens
        vm.expectRevert(LuaRexVault.NoTokensToRescue.selector);
        vault.rescueTokens(address(token), address(this));
    }

    function test_CanRescueAccidentallySentTokens() public {
        vm.prank(alice);
        vault.deposit(address(token), 100e18);

        // Someone accidentally sends tokens directly to vault
        token.mint(address(vault), 50e18);

        // Now vault has 150e18 tokens but only 100e18 accounted
        vault.rescueTokens(address(token), address(this));

        // Only the excess 50e18 was rescued
        assertEq(token.balanceOf(address(this)), 50e18);

        // User's deposit is safe
        assertEq(vault.balances(address(token), alice), 100e18);
    }
}

// --- Settle Trade Edge Cases (from SettleTradeEdgeCases.t.sol) ---

contract SettleTradeEdgeCasesTest is Test {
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

    // ============================================================
    //  2. MAX REBATE EQUALS MAX TAKER (protocolFee = 0)
    // ============================================================

    /// @notice Create orderbook with makerFee=-1000, takerFee=1000.
    ///         Seller places sell, buyer fills with IOC.
    ///         protocolFee=0 (takerFee fully rebated to maker).
    ///         Maker gets her original sell amount locked PLUS the rebate credited
    ///         back in makerGivesToken (base).
    function test_SettleTradeMaxRebateEqualsMaxTaker() public {
        vm.startPrank(owner);
        Orderbook rebateBook = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            -10000, // -10% maker rebate
            10000 // 10% taker fee
        );
        vault.authorizeMarket(address(rebateBook));
        rebateBook.setTrustedRouter(address(router));

        vm.stopPrank();

        uint256 price = 1 * PRICE_PRECISION;
        uint256 amount = 100_000e18;
        uint256 cost = (price * amount) / PRICE_PRECISION; // 100_000e18

        _deposit(alice, amount, 0);
        _deposit(bob, 0, cost);

        // Alice places sell order (maker) - locks `amount` of base
        vm.prank(alice);
        router.createOrder(rebateBook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        // Alice's base balance in vault before trade: amount deposited, all locked
        uint256 aliceBaseBeforeTrade = vault.balances(address(baseToken), alice);
        assertEq(aliceBaseBeforeTrade, amount, "Alice base = deposit amount");

        vm.roll(block.number + 1);

        // Bob fills with IOC buy (taker)
        vm.prank(bob);
        router.createOrder(rebateBook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // Fee-on-received: fees from taker's received amount = base = fillAmount
        // feeBase = amount = 100_000e18
        // takerFeeAmt = (100_000e18 * 10000) / 100000 = 10_000e18
        // makerFeeAmount = (int256(100_000e18) * (-10000)) / 100000 = -10_000e18
        //
        // In vault.settleTrade (makerFee < 0 path):
        //   makerRebateAmount = uint256(-(-10_000e18)) = 10_000e18
        //   takerReceives = makerGivesAmount - takerFee = 100_000e18 - 10_000e18 = 90_000e18
        //   protocolFee = takerFee - makerRebateAmount = 10_000e18 - 10_000e18 = 0
        //   maker gets credited makerRebateAmount = 10_000e18 back in base

        uint256 expectedTakerFee = (amount * 10000) / FEE_PRECISION;
        uint256 expectedRebate = (amount * 10000) / FEE_PRECISION;
        uint256 expectedTakerReceives = amount - expectedTakerFee;

        // Protocol fee should be zero
        assertEq(vault.collectedFees(address(baseToken)), 0, "Protocol fee should be 0 when rebate = taker fee");

        // Taker (bob) receives base minus taker fee
        assertEq(vault.balances(address(baseToken), bob), expectedTakerReceives, "Taker receives amount minus takerFee");
        assertEq(expectedTakerReceives, 90_000e18, "Taker receives 90k base");

        // Maker (alice):
        // settleTrade debits maker's base by makerGivesAmount (100_000e18)
        // then credits makerRebateAmount (10_000e18) back in base
        // So alice's base balance = original_amount - makerGivesAmount + rebate = 100k - 100k + 10k = 10k
        uint256 aliceBaseAfter = vault.balances(address(baseToken), alice);
        assertEq(aliceBaseAfter, expectedRebate, "Maker gets rebate credited in base");
        assertEq(aliceBaseAfter, 10_000e18, "Maker rebate = 10k base");

        // Maker also receives full taker cost in quote
        assertEq(vault.balances(address(quoteToken), alice), cost, "Maker receives full quote cost");

        // Verify vault invariant
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base token accounting invariant");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote token accounting invariant");
    }

    // ============================================================
    //  3. REBATE EXCEEDS TAKER REVERTS (vault level)
    // ============================================================

    /// @notice Test vault.settleTrade directly with a mock market where
    ///         abs(makerFee) > takerFee, expecting MakerRebateExceedsTakerFee revert.
    function test_SettleTradeRebateExceedsTakerReverts() public {
        MockMarketSettleOnly mockMarket = new MockMarketSettleOnly(address(vault));

        // Authorize the mock market on the vault
        vm.prank(owner);
        vault.authorizeMarket(address(mockMarket));

        // Setup: deposit funds for maker and taker so settlement can proceed
        uint256 depositAmt = 10_000e18;
        _deposit(alice, depositAmt, 0); // alice has base
        _deposit(bob, 0, depositAmt); // bob has quote

        // Lock alice's base in the mock market (simulate maker's locked order)
        // We need to do this via the mock market calling vault.lock
        // But MockMarketSettleOnly doesn't have a lock function, so we call vault.lock directly
        // as the authorized mock market
        vm.prank(address(mockMarket));
        vault.lock(alice, address(baseToken), 1000);

        // Now attempt settleTrade with rebate (negative makerFee) exceeding takerFee
        // makerGivesAmount = 1000 base, takerGivesAmount = 1000 quote
        // makerFee = -500 (rebate of 500), takerFee = 100
        // abs(makerFee) = 500 > takerFee = 100 => should revert
        vm.prank(address(mockMarket));
        vm.expectRevert(LuaRexVault.MakerRebateExceedsTakerFee.selector);
        mockMarket.doSettle(
            alice, // maker
            bob, // taker
            address(baseToken), // makerGivesToken
            address(quoteToken), // takerGivesToken
            1000, // makerGivesAmount
            1000, // takerGivesAmount
            -500, // makerFee (rebate exceeds taker fee)
            100 // takerFee
        );
    }

    // ============================================================
    //  4. TINY AMOUNT 1 WEI TRADE
    // ============================================================

    /// @notice Create sell order for 1 wei at price=1e18. Bob fills.
    ///         Fees should round to 0. Verify no revert.
    function test_SettleTradeTinyAmount1Wei() public {
        uint256 price = PRICE_PRECISION; // 1:1
        uint256 amount = 1; // 1 wei of base

        _deposit(alice, amount, 0);
        _deposit(bob, 0, 1); // 1 wei of quote (cost = 1 * 1 / 1e18... wait, cost = (1e18 * 1) / 1e18 = 1)

        // Alice places sell order for 1 wei at price 1e18
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        vm.roll(block.number + 1);

        // Bob fills with IOC buy
        // fillCost = (1e18 * 1) / 1e18 = 1 (not zero, so it matches)
        // feeBase = fillAmount = 1
        // takerFeeAmt = (1 * 300) / 100000 = 0
        // makerFeeAmt = (1 * -50) / 100000 = 0
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // No fees collected (both round to 0)
        assertEq(vault.collectedFees(address(baseToken)), 0, "No fees for 1 wei trade");
        assertEq(vault.collectedFees(address(quoteToken)), 0, "No quote fees for 1 wei trade");

        // Taker (bob) received the full 1 wei of base (no fee deducted)
        assertEq(vault.balances(address(baseToken), bob), 1, "Bob receives 1 wei base");

        // Maker (alice) received the 1 wei of quote
        assertEq(vault.balances(address(quoteToken), alice), 1, "Alice receives 1 wei quote");

        // Verify vault invariant
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base invariant holds for 1 wei trade");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote invariant holds for 1 wei trade");
    }

    // ============================================================
    //  5. FEE PRECISION ROUNDING
    // ============================================================

    /// @notice Create sell for amount=333 at price=1e18. Fill it.
    ///         Verify takerReceives + protocolFee == makerGivesAmount (333).
    ///         Fee rounding should not lose tokens.
    function test_SettleTradeFeePrecisionRounding() public {
        uint256 price = PRICE_PRECISION; // 1:1
        uint256 amount = 333; // small odd amount

        _deposit(alice, amount, 0);
        _deposit(bob, 0, amount); // cost = 333

        // Alice places sell order
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        vm.roll(block.number + 1);

        // Bob fills with IOC buy
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // Fee-on-received: fees from base amount = 333
        // feeBase = 333
        // takerFeeAmt = (333 * 300) / 100000 = 99900 / 100000 = 0 (rounds down!)
        // makerFeeAmt = (int256(333) * (-50)) / 100000 = -16650 / 100000 = 0 (rounds toward zero)
        //
        // Since makerFee >= 0 at vault level... wait, makerFeeAmount from orderbook = 0 (not negative).
        // Actually: (int256(333) * (-50)) = -16650; -16650 / 100000 = 0 in Solidity (rounds toward zero)
        // So makerFeeAmount = 0, takerFeeAmount = 0
        //
        // In vault.settleTrade with makerFee=0 (>= 0 path):
        //   totalFee = takerFee + uint256(makerFee) = 0 + 0 = 0
        //   takerReceives = 333 - 0 = 333
        //   protocolFee = 0
        uint256 takerFeeAmt = (amount * 300) / FEE_PRECISION;
        int256 makerFeeAmt = (int256(amount) * (-50)) / int256(FEE_PRECISION);

        // Both should be 0 for amount=333
        assertEq(takerFeeAmt, 0, "Taker fee rounds to 0");
        assertEq(makerFeeAmt, int256(0), "Maker fee rounds to 0");

        // Taker receives the full amount since fees round to 0
        uint256 bobBase = vault.balances(address(baseToken), bob);
        uint256 protocolFee = vault.collectedFees(address(baseToken));

        // Key assertion: takerReceives + protocolFee == makerGivesAmount (no tokens lost)
        assertEq(bobBase + protocolFee, amount, "takerReceives + protocolFee == makerGivesAmount (no loss)");

        // Verify vault invariant
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base invariant with rounding");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote invariant with rounding");
    }

    // ============================================================
    //  6. CUMULATIVE ROUNDING OVER 100 TINY TRADES
    // ============================================================

    /// @notice 100 tiny trades of 10 base each at price=1e18.
    ///         After all trades, verify vault invariant:
    ///         baseToken.balanceOf(vault) == vault.totalDeposited(baseToken) + vault.collectedFees(baseToken)
    ///         AND same for quoteToken.
    function test_SettleTradeCumulativeRounding() public {
        uint256 price = PRICE_PRECISION; // 1:1
        uint256 tradeAmount = 10; // 10 wei per trade
        uint256 numTrades = 100;

        // Deposit enough for all trades
        _deposit(alice, tradeAmount * numTrades, 0);
        _deposit(bob, 0, tradeAmount * numTrades);

        for (uint256 i = 0; i < numTrades; i++) {
            // Alice places a sell order for 10 wei
            vm.prank(alice);
            router.createOrder(orderbook, Orderbook.Side.Sell, price, tradeAmount, Orderbook.OrderType.GTC);

            vm.roll(block.number + 1);

            // Bob fills with IOC buy
            vm.prank(bob);
            router.createOrder(orderbook, Orderbook.Side.Buy, price, tradeAmount, Orderbook.OrderType.IOC);

            vm.roll(block.number + 1);
        }

        // After 100 trades, verify vault invariant for baseToken
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base token invariant after 100 trades");

        // Verify vault invariant for quoteToken
        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote token invariant after 100 trades");

        // For 10 wei trades with default fees (-50 maker, 300 taker):
        // feeBase = 10, takerFee = (10 * 300) / 100000 = 0, makerFee = (10 * -50) / 100000 = 0
        // All fees round to 0 for each individual trade, so total collected should be 0
        assertEq(vault.collectedFees(address(baseToken)), 0, "All base fees should round to 0 individually");
        assertEq(vault.collectedFees(address(quoteToken)), 0, "No quote fees collected");

        // Bob should have received all 1000 base (no fees deducted since they round to 0)
        assertEq(vault.balances(address(baseToken), bob), tradeAmount * numTrades, "Bob received all base tokens");

        // Alice should have received all 1000 quote
        assertEq(vault.balances(address(quoteToken), alice), tradeAmount * numTrades, "Alice received all quote tokens");
    }
}

// --- Rebate Edge Cases (from RebateEdgeCases.t.sol) ---

contract RebateEdgeCasesTest is Test {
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

    // ============================================================
    //  1. MAX REBATE EQUALS MAX TAKER FEE (protocolFee = 0)
    // ============================================================

    /// @notice Deploy orderbook with makerFee=-10000, takerFee=10000.
    ///         Alice sells 1000 base at 1e18. Bob buys via IOC.
    ///         makerFeeAmount = -(1000*10000)/100000 = -100.
    ///         takerFeeAmount = (1000*10000)/100000 = 100.
    ///         protocolFee = 100 - 100 = 0.
    ///         Verify vault.collectedFees(baseToken) == 0.
    ///         Verify maker got 100 base back as rebate.
    function test_MaxRebateEqualsMaxTakerFee() public {
        // Deploy custom orderbook with max rebate = max taker fee
        vm.startPrank(owner);
        Orderbook customOb = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            -10000, // -10% maker rebate
            10000 // 10% taker fee
        );
        vault.authorizeMarket(address(customOb));
        customOb.setTrustedRouter(address(router));

        vm.stopPrank();

        uint256 price = 1 * PRICE_PRECISION; // 1:1
        uint256 amount = 1000;
        uint256 cost = (price * amount) / PRICE_PRECISION; // 1000

        _deposit(alice, amount, 0);
        _deposit(bob, 0, cost);

        // Alice places sell order (maker) - locks 1000 base
        vm.prank(alice);
        router.createOrder(customOb, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        // Record alice's base balance before trade (all deposited, all locked)
        uint256 aliceBaseBeforeTrade = vault.balances(address(baseToken), alice);
        assertEq(aliceBaseBeforeTrade, amount, "Alice base = deposit amount before trade");

        vm.roll(block.number + 1);

        // Bob fills with IOC buy (taker)
        vm.prank(bob);
        router.createOrder(customOb, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // feeBase = fillAmount = 1000
        // takerFeeAmt = (1000 * 10000) / 100000 = 100
        // makerFeeAmt = (int256(1000) * (-10000)) / 100000 = -100
        // In vault.settleTrade (makerFee < 0 path):
        //   makerRebateAmount = 100
        //   takerReceives = 1000 - 100 = 900
        //   protocolFee = 100 - 100 = 0
        //   maker gets credited 100 back in base

        // Protocol fee should be zero
        assertEq(vault.collectedFees(address(baseToken)), 0, "Protocol fee should be 0 when rebate = taker fee");

        // Maker (alice) gets rebate credited back in base:
        // settleTrade debits 1000 base, then credits 100 rebate => net base = 1000 - 1000 + 100 = 100
        uint256 aliceBaseAfter = vault.balances(address(baseToken), alice);
        assertEq(aliceBaseAfter, 100, "Maker got 100 base back as rebate");

        // Taker (bob) receives 900 base (1000 - 100 takerFee)
        assertEq(vault.balances(address(baseToken), bob), 900, "Taker receives 900 base");

        // Verify vault invariant
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base token accounting invariant");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote token accounting invariant");
    }

    // ============================================================
    //  2. REBATE SLIGHTLY BELOW TAKER FEE (protocolFee = 1)
    // ============================================================

    /// @notice Deploy orderbook with makerFee=-9990, takerFee=10000.
    ///         Alice sells 10000 base at 1e18. Bob buys IOC.
    ///         makerFeeAmount = -(10000*9990)/100000 = -999.
    ///         takerFeeAmount = (10000*10000)/100000 = 1000.
    ///         protocolFee = 1000 - 999 = 1.
    ///         Verify collectedFees == 1.
    function test_RebateSlightlyBelowTakerFee() public {
        // Deploy custom orderbook with rebate slightly below taker fee
        vm.startPrank(owner);
        Orderbook customOb = new Orderbook(
            address(vault),
            address(baseToken),
            address(quoteToken),
            -9990, // -9.99% maker rebate
            10000 // 10% taker fee
        );
        vault.authorizeMarket(address(customOb));
        customOb.setTrustedRouter(address(router));

        vm.stopPrank();

        uint256 price = 1 * PRICE_PRECISION; // 1:1
        uint256 amount = 10000;
        uint256 cost = (price * amount) / PRICE_PRECISION; // 10000

        _deposit(alice, amount, 0);
        _deposit(bob, 0, cost);

        // Alice places sell order (maker)
        vm.prank(alice);
        router.createOrder(customOb, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        vm.roll(block.number + 1);

        // Bob fills with IOC buy (taker)
        vm.prank(bob);
        router.createOrder(customOb, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // feeBase = fillAmount = 10000
        // takerFeeAmt = (10000 * 10000) / 100000 = 1000
        // makerFeeAmt = (int256(10000) * (-9990)) / 100000 = -999
        // In vault.settleTrade (makerFee < 0 path):
        //   makerRebateAmount = 999
        //   takerReceives = 10000 - 1000 = 9000
        //   protocolFee = 1000 - 999 = 1

        assertEq(vault.collectedFees(address(baseToken)), 1, "Protocol fee should be 1 (taker fee minus rebate)");

        // Maker rebate: 999 base back
        uint256 aliceBaseAfter = vault.balances(address(baseToken), alice);
        assertEq(aliceBaseAfter, 999, "Maker receives 999 base as rebate");

        // Taker receives: 10000 - 1000 = 9000
        assertEq(vault.balances(address(baseToken), bob), 9000, "Taker receives 9000 base");

        // Verify vault invariant
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base token accounting invariant");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote token accounting invariant");
    }

    // ============================================================
    //  3. REBATE WITH TINY TRADE (1 wei, all fees round to 0)
    // ============================================================

    /// @notice Default fees (-50/300). Alice sells 1 wei at 1e18. Bob buys IOC.
    ///         makerFeeAmount = -(1*50)/100000 = 0 (rounds to 0).
    ///         takerFeeAmount = (1*300)/100000 = 0.
    ///         protocolFee = 0. No rebate, no fee (all rounds to 0).
    ///         Verify trade completes successfully.
    function test_RebateWithTinyTrade() public {
        uint256 price = PRICE_PRECISION; // 1:1
        uint256 amount = 1; // 1 wei of base

        _deposit(alice, amount, 0);
        _deposit(bob, 0, 1); // cost = (1e18 * 1) / 1e18 = 1

        // Alice places sell order for 1 wei at price 1e18
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        vm.roll(block.number + 1);

        // Bob fills with IOC buy
        // fillCost = (1e18 * 1) / 1e18 = 1 (not zero, so it matches)
        // feeBase = fillAmount = 1
        // takerFeeAmt = (1 * 300) / 100000 = 0
        // makerFeeAmt = (1 * -50) / 100000 = 0
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // No fees collected (both round to 0)
        assertEq(vault.collectedFees(address(baseToken)), 0, "No base fees for 1 wei trade");
        assertEq(vault.collectedFees(address(quoteToken)), 0, "No quote fees for 1 wei trade");

        // Taker (bob) received the full 1 wei of base (no fee deducted)
        assertEq(vault.balances(address(baseToken), bob), 1, "Bob receives 1 wei base");

        // Maker (alice) received the 1 wei of quote
        assertEq(vault.balances(address(quoteToken), alice), 1, "Alice receives 1 wei quote");

        // Verify vault invariant
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base invariant holds for 1 wei trade");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote invariant holds for 1 wei trade");
    }

    // ============================================================
    //  4. REBATE CREDITED IN CORRECT TOKEN
    // ============================================================

    /// @notice Default fees (-50/300). Alice sells 100e18 base at 2e18 (cost = 200e18 quote).
    ///         Bob buys IOC. Rebate goes to maker (alice) in baseToken (the makerGivesToken).
    ///         Verify alice's base balance increased by the rebate amount.
    ///         Verify alice's quote balance increased by cost.
    ///         feeBase = fillAmount = 100e18
    ///         makerFeeAmount = -(100e18 * 50) / 100000 = -5e16
    ///         So alice gets 5e16 base back as rebate.
    function test_RebateCreditedInCorrectToken() public {
        uint256 price = 2 * PRICE_PRECISION; // 2:1 (2 quote per base)
        uint256 amount = 100e18;
        uint256 cost = (price * amount) / PRICE_PRECISION; // 200e18

        _deposit(alice, amount, 0);
        _deposit(bob, 0, cost);

        // Record alice's initial balances (after deposit, before order)
        uint256 aliceBaseBefore = vault.balances(address(baseToken), alice);
        uint256 aliceQuoteBefore = vault.balances(address(quoteToken), alice);
        assertEq(aliceBaseBefore, amount, "Alice base before = deposit");
        assertEq(aliceQuoteBefore, 0, "Alice quote before = 0");

        // Alice places sell order (maker) - locks 100e18 base
        vm.prank(alice);
        router.createOrder(orderbook, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC);

        vm.roll(block.number + 1);

        // Bob fills with IOC buy (taker)
        vm.prank(bob);
        router.createOrder(orderbook, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.IOC);

        // feeBase = fillAmount = 100e18
        // makerFeeAmount = (int256(100e18) * (-50)) / 100000 = -5e16
        // takerFeeAmount = (100e18 * 300) / 100000 = 3e17
        // In vault.settleTrade (makerFee < 0 path):
        //   makerRebateAmount = 5e16
        //   takerReceives = 100e18 - 3e17 = 99.7e18
        //   protocolFee = 3e17 - 5e16 = 2.5e17

        uint256 expectedRebate = 5e16; // 0.05% of 100e18
        uint256 expectedTakerFee = 3e17; // 0.3% of 100e18

        // Alice's base balance after trade:
        // settleTrade debits 100e18 base, then credits 5e16 rebate in base
        // Net base = 100e18 - 100e18 + 5e16 = 5e16
        uint256 aliceBaseAfter = vault.balances(address(baseToken), alice);
        assertEq(aliceBaseAfter, expectedRebate, "Rebate credited in baseToken (makerGivesToken)");

        // Alice's quote balance after trade = cost (full taker amount credited)
        uint256 aliceQuoteAfter = vault.balances(address(quoteToken), alice);
        assertEq(aliceQuoteAfter, cost, "Maker receives full quote cost");

        // Verify rebate is in base (makerGivesToken), not in quote
        // alice started with 0 quote, now has exactly cost — no rebate in quote
        assertEq(aliceQuoteAfter - aliceQuoteBefore, cost, "No rebate in quoteToken");

        // Verify taker received the correct amount
        uint256 bobBaseAfter = vault.balances(address(baseToken), bob);
        uint256 expectedTakerReceives = amount - expectedTakerFee;
        assertEq(bobBaseAfter, expectedTakerReceives, "Taker receives base minus takerFee");

        // Verify protocol fee
        uint256 expectedProtocolFee = expectedTakerFee - expectedRebate; // 3e17 - 5e16 = 2.5e17
        assertEq(vault.collectedFees(address(baseToken)), expectedProtocolFee, "Protocol fee = takerFee - rebate");
        assertEq(vault.collectedFees(address(quoteToken)), 0, "No fees in quoteToken");

        // Verify vault invariant
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base token accounting invariant");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote token accounting invariant");
    }

    // ============================================================
    //  5. CUMULATIVE REBATES PRESERVE INVARIANT (50 trades)
    // ============================================================

    /// @notice 50 trades: alice sells 100 base each at 1e18, bob buys each with IOC.
    ///         After all 50 trades, verify vault invariant:
    ///         baseToken.balanceOf(vault) == vault.totalDeposited(baseToken) + vault.collectedFees(baseToken)
    ///         Same for quoteToken.
    function test_CumulativeRebatesPreserveInvariant() public {
        uint256 price = PRICE_PRECISION; // 1:1
        uint256 tradeAmount = 100;
        uint256 numTrades = 50;

        // Deposit enough for all trades
        _deposit(alice, tradeAmount * numTrades, 0);
        _deposit(bob, 0, tradeAmount * numTrades);

        for (uint256 i = 0; i < numTrades; i++) {
            // Alice places a sell order for 100 base
            vm.prank(alice);
            router.createOrder(orderbook, Orderbook.Side.Sell, price, tradeAmount, Orderbook.OrderType.GTC);

            vm.roll(block.number + 1);

            // Bob fills with IOC buy
            vm.prank(bob);
            router.createOrder(orderbook, Orderbook.Side.Buy, price, tradeAmount, Orderbook.OrderType.IOC);

            vm.roll(block.number + 1);
        }

        // Verify vault invariant for baseToken
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "Base token invariant after 50 trades");

        // Verify vault invariant for quoteToken
        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "Quote token invariant after 50 trades");
    }
}

contract VaultSecurityTest is Test {
    LuaRexVault public vault;
    MockMarket public market;
    MockToken public baseToken;
    MockToken public quoteToken;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public attacker = makeAddr("attacker");

    function setUp() public {
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        market = new MockMarket(address(vault));
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");

        vault.authorizeMarket(address(market));

        // Fund users
        baseToken.mint(alice, 1_000_000e18);
        quoteToken.mint(alice, 1_000_000e18);
        baseToken.mint(bob, 1_000_000e18);
        quoteToken.mint(bob, 1_000_000e18);

        // Approvals
        vm.prank(alice);
        baseToken.approve(address(vault), type(uint256).max);
        vm.prank(alice);
        quoteToken.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        baseToken.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        quoteToken.approve(address(vault), type(uint256).max);
    }

    // ============ Settlement Balance Verification ============

    function test_SettlementBalanceConservation() public {
        // Setup: Alice (maker) sells 10 base, Bob (taker) buys with 100 quote
        vm.prank(alice);
        vault.deposit(address(baseToken), 10e18);
        market.lock(alice, address(baseToken), 10e18);

        vm.prank(bob);
        vault.deposit(address(quoteToken), 100e18);

        // Track vault's actual token balances before
        uint256 vaultBaseBefore = baseToken.balanceOf(address(vault));
        uint256 vaultQuoteBefore = quoteToken.balanceOf(address(vault));

        // Settle trade with fees
        // makerFee = -5 (rebate, -0.5% = -0.5 quote on 100 quote trade)
        // takerFee = 30 (3% = 3 quote on 100 quote trade)
        int256 makerFee = -int256(0.5e18); // Negative = rebate
        uint256 takerFee = 3e18;

        market.settleTrade(
            alice, // maker
            bob, // taker
            address(baseToken), // makerGivesToken
            address(quoteToken), // takerGivesToken
            10e18, // makerGivesAmount
            100e18, // takerGivesAmount
            makerFee,
            takerFee
        );

        // Verify vault's actual token balances after
        uint256 vaultBaseAfter = baseToken.balanceOf(address(vault));
        uint256 vaultQuoteAfter = quoteToken.balanceOf(address(vault));

        // Vault's actual token balance should not change (no external transfers during settlement)
        assertEq(vaultBaseAfter, vaultBaseBefore, "Base token balance changed");
        assertEq(vaultQuoteAfter, vaultQuoteBefore, "Quote token balance changed");

        // Verify internal accounting
        // Alice (maker): gave 10 base, received full 100 quote, plus 0.5 base rebate
        assertEq(vault.balances(address(baseToken), alice), 0.5e18); // maker rebate in makerGivesToken
        uint256 aliceQuote = vault.balances(address(quoteToken), alice);

        // Bob (taker): received (10 - takerFee) base, paid 100 quote
        assertEq(vault.balances(address(baseToken), bob), 10e18 - 3e18); // full taker fee deducted
        assertEq(vault.balances(address(quoteToken), bob), 0);

        // Fees collected
        uint256 fees = vault.collectedFees(address(quoteToken));

        // CRITICAL: Total internal accounting must equal actual tokens
        uint256 totalAccountedBase = vault.balances(address(baseToken), alice) + vault.balances(address(baseToken), bob)
            + vault.collectedFees(address(baseToken));
        uint256 totalAccountedQuote = vault.balances(address(quoteToken), alice)
            + vault.balances(address(quoteToken), bob) + vault.collectedFees(address(quoteToken));

        // This checks if accounting is balanced
        assertEq(totalAccountedBase, vaultBaseAfter, "Base accounting mismatch");
        assertEq(totalAccountedQuote, vaultQuoteAfter, "Quote accounting mismatch");

        // Log the values for analysis
        emit log_named_uint("Alice quote balance", aliceQuote);
        emit log_named_uint("Fees collected", fees);
        emit log_named_uint("Total accounted quote", totalAccountedQuote);
        emit log_named_uint("Actual vault quote", vaultQuoteAfter);
    }

    function test_SettlementWithPositiveMakerFee() public {
        // Setup
        vm.prank(alice);
        vault.deposit(address(baseToken), 10e18);
        market.lock(alice, address(baseToken), 10e18);

        vm.prank(bob);
        vault.deposit(address(quoteToken), 100e18);

        // Both maker and taker pay fees
        int256 makerFee = int256(1e18); // Positive = fee (1 quote)
        uint256 takerFee = 3e18; // Taker fee (3 quote)

        market.settleTrade(alice, bob, address(baseToken), address(quoteToken), 10e18, 100e18, makerFee, takerFee);

        // Alice (maker) receives: full 100 quote (fee-on-received: maker gets full payment)
        assertEq(vault.balances(address(quoteToken), alice), 100e18);

        // Bob (taker) receives: 10 - 4 (netFee) = 6 base
        assertEq(vault.balances(address(baseToken), bob), 6e18);

        // Fees: 3 + 1 = 4, collected in baseToken (makerGivesToken)
        assertEq(vault.collectedFees(address(baseToken)), 4e18);

        // Total base: 0 (alice) + 6 (bob) + 4 (fees) = 10 ✓
        uint256 totalAccountedBase = vault.balances(address(baseToken), alice) + vault.balances(address(baseToken), bob)
            + vault.collectedFees(address(baseToken));
        assertEq(totalAccountedBase, baseToken.balanceOf(address(vault)), "Accounting mismatch!");
    }

    // ============ Lock/Unlock Security Tests ============

    function test_CannotUnlockMoreThanLocked() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);

        market.lock(alice, address(baseToken), 50e18);

        vm.expectRevert(LuaRexVault.InsufficientLockedBalance.selector);
        market.unlock(alice, address(baseToken), 51e18);
    }

    function test_CannotLockMoreThanAvailable() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);

        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        market.lock(alice, address(baseToken), 101e18);
    }

    function test_CannotLockZero() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);

        vm.expectRevert(LuaRexVault.InvalidAmount.selector);
        market.lock(alice, address(baseToken), 0);
    }

    function test_CannotUnlockZero() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        market.lock(alice, address(baseToken), 50e18);

        vm.expectRevert(LuaRexVault.InvalidAmount.selector);
        market.unlock(alice, address(baseToken), 0);
    }

    function test_MultipleLocksSameUser() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);

        market.lock(alice, address(baseToken), 30e18);
        market.lock(alice, address(baseToken), 40e18);

        assertEq(vault.totalLocked(address(baseToken), alice), 70e18);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 30e18);
    }

    function test_LockUnlockDoesNotChangeBalance() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);

        market.lock(alice, address(baseToken), 50e18);
        market.unlock(alice, address(baseToken), 50e18);

        // Total balance unchanged
        assertEq(vault.balances(address(baseToken), alice), 100e18);
        // Available balance restored
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
    }

    // ============ Settlement Edge Cases ============

    function test_CannotSettleSameToken() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        market.lock(alice, address(baseToken), 50e18);

        vm.prank(bob);
        vault.deposit(address(baseToken), 100e18);

        vm.expectRevert(LuaRexVault.InvalidSettlement.selector);
        market.settleTrade(
            alice,
            bob,
            address(baseToken),
            address(baseToken), // Same token!
            50e18,
            50e18,
            0,
            0
        );
    }

    function test_CannotSettleZeroAmount() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        market.lock(alice, address(baseToken), 50e18);

        vm.prank(bob);
        vault.deposit(address(quoteToken), 100e18);

        vm.expectRevert(LuaRexVault.InvalidAmount.selector);
        market.settleTrade(
            alice,
            bob,
            address(baseToken),
            address(quoteToken),
            0,
            50e18,
            0,
            0 // Zero maker amount
        );

        vm.expectRevert(LuaRexVault.InvalidAmount.selector);
        market.settleTrade(
            alice,
            bob,
            address(baseToken),
            address(quoteToken),
            50e18,
            0,
            0,
            0 // Zero taker amount
        );
    }

    function test_CannotSettleWithoutLockedFunds() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        // NOT locking funds

        vm.prank(bob);
        vault.deposit(address(quoteToken), 100e18);

        vm.expectRevert(LuaRexVault.InsufficientLockedBalance.selector);
        market.settleTrade(alice, bob, address(baseToken), address(quoteToken), 50e18, 50e18, 0, 0);
    }

    function test_CannotSettleWithoutTakerBalance() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        market.lock(alice, address(baseToken), 50e18);

        // Bob has no quote tokens deposited

        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        market.settleTrade(alice, bob, address(baseToken), address(quoteToken), 50e18, 50e18, 0, 0);
    }

    // ============ Extreme Fee Tests ============

    function test_SettlementWithLargeFees() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        market.lock(alice, address(baseToken), 100e18);

        vm.prank(bob);
        vault.deposit(address(quoteToken), 1000e18);

        // 50% taker fee applied to makerGivesAmount (100 base)
        int256 makerFee = 0;
        uint256 takerFee = 50e18; // 50% of 100 base

        market.settleTrade(alice, bob, address(baseToken), address(quoteToken), 100e18, 1000e18, makerFee, takerFee);

        // Alice (maker) receives: full 1000 quote
        assertEq(vault.balances(address(quoteToken), alice), 1000e18);
        // Bob (taker) receives: 100 - 50 = 50 base
        assertEq(vault.balances(address(baseToken), bob), 50e18);
        // Fees: 50 in baseToken (makerGivesToken)
        assertEq(vault.collectedFees(address(baseToken)), 50e18);

        // Total base: 0 (alice) + 50 (bob) + 50 (fees) = 100 ✓
        uint256 totalAccounted = vault.balances(address(baseToken), alice) + vault.balances(address(baseToken), bob)
            + vault.collectedFees(address(baseToken));
        assertEq(totalAccounted, baseToken.balanceOf(address(vault)), "Accounting mismatch!");
    }

    function test_SettlementWithNegativeNetFee() public {
        // What if maker rebate > taker fee? Should revert to prevent accounting issues
        vm.prank(alice);
        vault.deposit(address(baseToken), 10e18);
        market.lock(alice, address(baseToken), 10e18);

        vm.prank(bob);
        vault.deposit(address(quoteToken), 100e18);

        // Maker rebate larger than taker fee (applies to makerGivesToken = base)
        int256 makerFee = -int256(2e18); // -2 base rebate
        uint256 takerFee = 1e18; // 1 base taker fee

        vm.expectRevert(LuaRexVault.MakerRebateExceedsTakerFee.selector);
        market.settleTrade(alice, bob, address(baseToken), address(quoteToken), 10e18, 100e18, makerFee, takerFee);
    }

    // ============ Authorization Tests ============

    function test_OnlyAuthorizedMarketCanLock() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);

        vm.prank(attacker);
        vm.expectRevert(LuaRexVault.NotAuthorizedMarket.selector);
        vault.lock(alice, address(baseToken), 50e18);
    }

    function test_OnlyAuthorizedMarketCanUnlock() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        market.lock(alice, address(baseToken), 50e18);

        vm.prank(attacker);
        vm.expectRevert(LuaRexVault.NotAuthorizedMarket.selector);
        vault.unlock(alice, address(baseToken), 50e18);
    }

    function test_OnlyAuthorizedMarketCanSettle() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);

        vm.prank(attacker);
        vm.expectRevert(LuaRexVault.NotAuthorizedMarket.selector);
        vault.settleTrade(alice, bob, address(baseToken), address(quoteToken), 50e18, 50e18, 0, 0);
    }

    function test_DeauthorizedMarketCannotOperate() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);

        vault.deauthorizeMarket(address(market));

        vm.expectRevert(LuaRexVault.NotAuthorizedMarket.selector);
        market.lock(alice, address(baseToken), 50e18);
    }

    // ============ Emergency Unlock Tests ============

    function test_EmergencyUnlock() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        market.lock(alice, address(baseToken), 50e18);

        // Deauthorize market first
        vault.deauthorizeMarket(address(market));

        // Now can emergency unlock
        vault.emergencyUnlock(address(market), alice, address(baseToken));

        assertEq(vault.totalLocked(address(baseToken), alice), 0);
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 100e18);
    }

    function test_CannotEmergencyUnlockFromAuthorizedMarket() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        market.lock(alice, address(baseToken), 50e18);

        // Market still authorized
        vm.expectRevert(LuaRexVault.MarketAlreadyAuthorized.selector);
        vault.emergencyUnlock(address(market), alice, address(baseToken));
    }

    function test_CannotEmergencyUnlockNothing() public {
        vault.deauthorizeMarket(address(market));

        vm.expectRevert(LuaRexVault.NothingToUnlock.selector);
        vault.emergencyUnlock(address(market), alice, address(baseToken));
    }

    // ============ Multiple Market Tests ============

    function test_LocksAcrossMultipleMarkets() public {
        MockMarket market2 = new MockMarket(address(vault));
        vault.authorizeMarket(address(market2));

        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);

        market.lock(alice, address(baseToken), 30e18);
        market2.lock(alice, address(baseToken), 40e18);

        // Total locked is sum of both markets
        assertEq(vault.totalLocked(address(baseToken), alice), 70e18);

        // Each market tracks its own locks
        assertEq(vault.locked(address(market), address(baseToken), alice), 30e18);
        assertEq(vault.locked(address(market2), address(baseToken), alice), 40e18);

        // Available is 100 - 70 = 30
        assertEq(vault.getAvailableBalance(alice, address(baseToken)), 30e18);
    }

    function test_MarketCannotUnlockOtherMarketsLocks() public {
        MockMarket market2 = new MockMarket(address(vault));
        vault.authorizeMarket(address(market2));

        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);

        market.lock(alice, address(baseToken), 50e18);

        // market2 cannot unlock market's locks
        vm.expectRevert(LuaRexVault.InsufficientLockedBalance.selector);
        market2.unlock(alice, address(baseToken), 50e18);
    }

    // ============ Invariant-Style Checks ============

    function test_AvailableNeverExceedsBalance() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);

        market.lock(alice, address(baseToken), 50e18);

        uint256 balance = vault.balances(address(baseToken), alice);
        uint256 available = vault.getAvailableBalance(alice, address(baseToken));
        uint256 locked = vault.totalLocked(address(baseToken), alice);

        assertEq(available + locked, balance);
        assertLe(available, balance);
        assertLe(locked, balance);
    }

    function test_LockedNeverExceedsBalance() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);

        // Lock maximum possible
        market.lock(alice, address(baseToken), 100e18);

        // Cannot lock more
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        market.lock(alice, address(baseToken), 1);
    }

    // ============ Zero Address Tests ============

    function test_LockZeroAddress() public {
        // This might be a vulnerability - can we lock funds for address(0)?
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);

        // Try to lock for address(0) - fails because address(0) has no balance
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        market.lock(address(0), address(baseToken), 1);
    }

    function test_SettleWithZeroAddress() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        market.lock(alice, address(baseToken), 50e18);

        // Try to settle with address(0) as taker
        // This might create tokens at address(0)
        vm.expectRevert(LuaRexVault.InsufficientBalance.selector);
        market.settleTrade(alice, address(0), address(baseToken), address(quoteToken), 50e18, 50e18, 0, 0);
    }
}
// ============ Vault Lockdown Tests ============

contract VaultLockdownTest is Test {
    LuaRexVault public vault;
    MockMarket public market;
    MockToken public baseToken;
    MockToken public quoteToken;

    address public owner;
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public attacker = makeAddr("attacker");

    function setUp() public {
        owner = address(this);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        market = new MockMarket(address(vault));
        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");

        vault.authorizeMarket(address(market));

        baseToken.mint(alice, 1_000_000e18);
        quoteToken.mint(alice, 1_000_000e18);
        baseToken.mint(bob, 1_000_000e18);
        quoteToken.mint(bob, 1_000_000e18);

        vm.prank(alice);
        baseToken.approve(address(vault), type(uint256).max);
        vm.prank(alice);
        quoteToken.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        baseToken.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        quoteToken.approve(address(vault), type(uint256).max);
    }

    // ============ Lockdown Entry ============

    function test_enterLockdown_setsState() public {
        vault.enterLockdown();
        assertTrue(vault.lockdownMode());
        assertTrue(vault.paused());
    }

    function test_enterLockdown_emitsEvent() public {
        vm.expectEmit(false, false, false, false);
        emit LuaRexVault.LockdownEntered();
        vault.enterLockdown();
    }

    function test_enterLockdown_onlyOwner() public {
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        vault.enterLockdown();
    }

    function test_enterLockdown_irreversible() public {
        vault.enterLockdown();
        vm.expectRevert(LuaRexVault.AlreadyInLockdown.selector);
        vault.enterLockdown();
    }

    function test_enterLockdown_blocksUnpause() public {
        vault.enterLockdown();
        vm.expectRevert(LuaRexVault.AlreadyInLockdown.selector);
        vault.unpause();
    }

    function test_enterLockdown_blocksEmergencyUnlock() public {
        // Setup: deposit and lock
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        market.lock(alice, address(baseToken), 50e18);

        // Deauthorize market (needed for emergency unlock)
        vault.deauthorizeMarket(address(market));

        // Enter lockdown
        vault.enterLockdown();

        // emergencyUnlock should be blocked
        vm.expectRevert(LuaRexVault.AlreadyInLockdown.selector);
        vault.emergencyUnlock(address(market), alice, address(baseToken));
    }

    function test_enterLockdown_blocksEmergencyUnlockBatch() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        market.lock(alice, address(baseToken), 50e18);

        vault.deauthorizeMarket(address(market));
        vault.enterLockdown();

        address[] memory users = new address[](1);
        users[0] = alice;
        address[] memory tokens = new address[](1);
        tokens[0] = address(baseToken);

        vm.expectRevert(LuaRexVault.AlreadyInLockdown.selector);
        vault.emergencyUnlockBatch(address(market), users, tokens);
    }

    function test_enterLockdown_blocksDeposit() public {
        vault.enterLockdown();

        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vault.deposit(address(baseToken), 100e18);
    }

    function test_enterLockdown_allowsUserWithdraw() public {
        // Deposit before lockdown
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);

        vault.enterLockdown();

        // User can still withdraw available balance
        vm.prank(alice);
        vault.withdraw(address(baseToken), 100e18);

        assertEq(vault.balances(address(baseToken), alice), 0);
        assertEq(baseToken.balanceOf(alice), 1_000_000e18);
    }

    // ============ Force Withdraw ============

    function test_forceWithdraw_basic() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);

        vault.enterLockdown();

        uint256 aliceBefore = baseToken.balanceOf(alice);
        vault.forceWithdraw(address(baseToken), alice);

        assertEq(vault.balances(address(baseToken), alice), 0);
        assertEq(baseToken.balanceOf(alice), aliceBefore + 100e18);
    }

    function test_forceWithdraw_emitsEvent() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);

        vault.enterLockdown();

        vm.expectEmit(true, true, false, true);
        emit LuaRexVault.ForceWithdraw(alice, address(baseToken), 100e18);
        vault.forceWithdraw(address(baseToken), alice);
    }

    function test_forceWithdraw_withLockedFunds() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        market.lock(alice, address(baseToken), 60e18);

        assertEq(vault.totalLocked(address(baseToken), alice), 60e18);

        vault.enterLockdown();
        vault.forceWithdraw(address(baseToken), alice);

        // Full balance withdrawn (including locked)
        assertEq(vault.balances(address(baseToken), alice), 0);
        assertEq(vault.totalLocked(address(baseToken), alice), 0);
    }

    function test_forceWithdraw_zeroBalance_skips() public {
        vault.enterLockdown();

        // Should not revert on zero balance
        vault.forceWithdraw(address(baseToken), alice);
        assertEq(vault.balances(address(baseToken), alice), 0);
    }

    function test_forceWithdraw_onlyOwner() public {
        vault.enterLockdown();

        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        vault.forceWithdraw(address(baseToken), alice);
    }

    function test_forceWithdraw_requiresLockdown() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);

        vm.expectRevert(LuaRexVault.NotInLockdown.selector);
        vault.forceWithdraw(address(baseToken), alice);
    }

    function test_forceWithdraw_accounting() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        vm.prank(bob);
        vault.deposit(address(baseToken), 200e18);

        uint256 totalBefore = vault.totalDeposited(address(baseToken));
        assertEq(totalBefore, 300e18);

        vault.enterLockdown();

        vault.forceWithdraw(address(baseToken), alice);
        assertEq(vault.totalDeposited(address(baseToken)), 200e18);

        vault.forceWithdraw(address(baseToken), bob);
        assertEq(vault.totalDeposited(address(baseToken)), 0);
    }

    // ============ Force Withdraw Batch ============

    function test_forceWithdrawBatch_basic() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        vm.prank(bob);
        vault.deposit(address(baseToken), 200e18);

        vault.enterLockdown();

        address[] memory users = new address[](2);
        users[0] = alice;
        users[1] = bob;

        uint256 aliceBefore = baseToken.balanceOf(alice);
        uint256 bobBefore = baseToken.balanceOf(bob);

        vault.forceWithdrawBatch(address(baseToken), users);

        assertEq(vault.balances(address(baseToken), alice), 0);
        assertEq(vault.balances(address(baseToken), bob), 0);
        assertEq(baseToken.balanceOf(alice), aliceBefore + 100e18);
        assertEq(baseToken.balanceOf(bob), bobBefore + 200e18);
        assertEq(vault.totalDeposited(address(baseToken)), 0);
    }

    function test_forceWithdrawBatch_skipsZero() public {
        vm.prank(alice);
        vault.deposit(address(baseToken), 100e18);
        // bob has no deposit

        vault.enterLockdown();

        address[] memory users = new address[](2);
        users[0] = bob; // zero balance
        users[1] = alice;

        vault.forceWithdrawBatch(address(baseToken), users);

        assertEq(vault.balances(address(baseToken), alice), 0);
        assertEq(vault.balances(address(baseToken), bob), 0);
    }

    function test_forceWithdrawBatch_transferFailure() public {
        // Use blacklist token
        BlacklistToken bToken = new BlacklistToken("Blacklist", "BLK");
        bToken.mint(alice, 1_000_000e18);
        bToken.mint(bob, 1_000_000e18);

        vm.prank(alice);
        bToken.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        bToken.approve(address(vault), type(uint256).max);

        vm.prank(alice);
        vault.deposit(address(bToken), 100e18);
        vm.prank(bob);
        vault.deposit(address(bToken), 200e18);

        // Blacklist alice so transfer to her reverts
        bToken.blacklist(alice);

        vault.enterLockdown();

        address[] memory users = new address[](2);
        users[0] = alice; // blacklisted — will fail
        users[1] = bob; // should succeed

        vault.forceWithdrawBatch(address(bToken), users);

        // Alice re-credited (transfer failed)
        assertEq(vault.balances(address(bToken), alice), 100e18);
        // Bob withdrawn successfully
        assertEq(vault.balances(address(bToken), bob), 0);
        assertEq(bToken.balanceOf(bob), 1_000_000e18); // original - deposit + withdrawn
    }

    function test_forceWithdrawBatch_onlyOwner() public {
        vault.enterLockdown();

        address[] memory users = new address[](1);
        users[0] = alice;

        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        vault.forceWithdrawBatch(address(baseToken), users);
    }

    function test_forceWithdrawBatch_requiresLockdown() public {
        address[] memory users = new address[](1);
        users[0] = alice;

        vm.expectRevert(LuaRexVault.NotInLockdown.selector);
        vault.forceWithdrawBatch(address(baseToken), users);
    }

    // ============ Integration ============

    function test_fullLockdownWorkflow() public {
        // 1. Deposit
        vm.prank(alice);
        vault.deposit(address(baseToken), 500e18);
        vm.prank(bob);
        vault.deposit(address(baseToken), 300e18);

        // 2. Lock some funds
        market.lock(alice, address(baseToken), 200e18);
        market.lock(bob, address(baseToken), 100e18);

        // 3. Enter lockdown
        vault.enterLockdown();
        assertTrue(vault.lockdownMode());
        assertTrue(vault.paused());

        // 4. Force withdraw both users
        vault.forceWithdraw(address(baseToken), alice);
        vault.forceWithdraw(address(baseToken), bob);

        // 5. Verify final state
        assertEq(vault.balances(address(baseToken), alice), 0);
        assertEq(vault.balances(address(baseToken), bob), 0);
        assertEq(vault.totalLocked(address(baseToken), alice), 0);
        assertEq(vault.totalLocked(address(baseToken), bob), 0);
        assertEq(vault.totalDeposited(address(baseToken)), 0);
    }

    function test_invariant_postLockdown() public {
        // Deposit and create some fees via mock settlement
        vm.prank(alice);
        vault.deposit(address(baseToken), 500e18);
        vm.prank(bob);
        vault.deposit(address(quoteToken), 500e18);

        // Lock alice's base tokens, then settle a trade
        market.lock(alice, address(baseToken), 200e18);

        // Note: We can't easily call settleTrade from a MockMarket because it needs
        // the market to be the msg.sender. Let's just test without fees.
        vault.enterLockdown();

        vault.forceWithdraw(address(baseToken), alice);
        vault.forceWithdraw(address(quoteToken), bob);

        // Post-lockdown: vault ERC20 balance should equal collectedFees
        uint256 vaultBaseBalance = baseToken.balanceOf(address(vault));
        uint256 collectedBaseFees = vault.collectedFees(address(baseToken));
        assertEq(vaultBaseBalance, collectedBaseFees);

        uint256 vaultQuoteBalance = quoteToken.balanceOf(address(vault));
        uint256 collectedQuoteFees = vault.collectedFees(address(quoteToken));
        assertEq(vaultQuoteBalance, collectedQuoteFees);
    }
}

// ============ Factory Lockdown Tests ============

contract FactoryLockdownTest is Test {
    OrderbookFactory public factory;
    LuaRexVault public vault;
    MockToken public tokenA;
    MockToken public tokenB;
    MockToken public tokenC;
    MockToken public tokenD;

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
        tokenD = new MockToken("Token D", "TKND");
    }

    function test_factoryLockdown_ownerCanCall() public {
        vm.prank(owner);
        factory.enterLockdown();

        assertTrue(vault.lockdownMode());
        assertTrue(vault.paused());
    }

    function test_factoryLockdown_guardianCanCall() public {
        vm.prank(owner);
        factory.setGuardian(guardian);

        vm.prank(guardian);
        factory.enterLockdown();

        assertTrue(vault.lockdownMode());
        assertTrue(vault.paused());
    }

    function test_factoryLockdown_unauthorizedReverts() public {
        vm.prank(alice);
        vm.expectRevert(OrderbookFactory.NotGuardian.selector);
        factory.enterLockdown();
    }

    function test_factoryLockdown_pausesAllMarkets() public {
        vm.startPrank(owner);
        address market1 = factory.createMarket(address(tokenA), address(tokenB));
        address market2 = factory.createMarket(address(tokenC), address(tokenD));
        vm.stopPrank();

        vm.prank(owner);
        factory.enterLockdown();

        assertTrue(Orderbook(market1).paused());
        assertTrue(Orderbook(market2).paused());
    }

    function test_factoryLockdown_skipsDelistedMarkets() public {
        vm.startPrank(owner);
        address market1 = factory.createMarket(address(tokenA), address(tokenB));
        address market2 = factory.createMarket(address(tokenC), address(tokenD));

        // Delist market1
        factory.delistMarket(market1);
        vm.stopPrank();

        vm.prank(owner);
        factory.enterLockdown();

        // market1 was delisted (deauthorized + isMarket=false), lockdown skips it
        // market2 should be paused
        assertTrue(Orderbook(market2).paused());
    }

    function test_factoryLockdown_handlesAlreadyPausedMarkets() public {
        vm.startPrank(owner);
        address market1 = factory.createMarket(address(tokenA), address(tokenB));

        // Pre-pause the market
        factory.pauseMarket(market1);
        assertTrue(Orderbook(market1).paused());

        // Lockdown should not revert even though market is already paused
        factory.enterLockdown();
        vm.stopPrank();

        assertTrue(vault.lockdownMode());
    }

    function test_factoryLockdown_emitsEvent() public {
        vm.prank(owner);
        vm.expectEmit(false, false, false, false);
        emit OrderbookFactory.LockdownEntered();
        factory.enterLockdown();
    }

}
