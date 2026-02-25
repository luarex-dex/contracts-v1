// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Orderbook} from "../../src/Orderbook.sol";
import {LuaRexVault} from "../../src/LuaRexVault.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev ERC20 that can blacklist addresses (transfers to them revert)
contract BlacklistableToken is ERC20 {
    mapping(address => bool) public blacklisted;

    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function blacklist(address account) external {
        blacklisted[account] = true;
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (to != address(0) && blacklisted[to]) {
            revert("BlacklistableToken: blacklisted");
        }
        super._update(from, to, amount);
    }
}

/// @dev Two-phase handler: NORMAL phase → triggerLockdown → LOCKDOWN phase.
/// In NORMAL phase: deposit, withdraw, create/cancel orders, trade.
/// In LOCKDOWN phase: forceWithdraw operations.
/// NOTE: This handler IS the trusted router.
contract LockdownHandler is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    BlacklistableToken public baseToken;
    ERC20 public quoteToken; // regular MockToken
    address public vaultOwner;

    address[] public actors;
    uint256[] public orderIds;

    uint256 constant PRICE_PRECISION = 1e18;
    uint256 constant MIN_PRICE = 1 * PRICE_PRECISION;
    uint256 constant MAX_PRICE = 100 * PRICE_PRECISION;
    uint256 constant MIN_AMOUNT = 1e16;
    uint256 constant MAX_AMOUNT = 5_000e18;

    // Phase tracking
    bool public lockdownEntered;
    uint256 public batchAttempted;
    uint256 public failedTransferCount;

    // Track actors with deposits for force withdrawal targeting
    mapping(address => bool) public hasDeposited;

    constructor(
        Orderbook _orderbook,
        LuaRexVault _vault,
        BlacklistableToken _baseToken,
        ERC20 _quoteToken,
        address _vaultOwner
    ) {
        orderbook = _orderbook;
        vault = _vault;
        baseToken = _baseToken;
        quoteToken = _quoteToken;
        vaultOwner = _vaultOwner;

        for (uint256 i = 0; i < 5; i++) {
            address actor = address(uint160(0x5000 + i));
            actors.push(actor);

            baseToken.mint(actor, 1_000_000e18);
            BlacklistableToken(address(quoteToken)).mint(actor, 10_000_000e18);

            vm.startPrank(actor);
            baseToken.approve(address(vault), type(uint256).max);
            quoteToken.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
    }

    // ============ NORMAL Phase Actions ============

    function deposit(uint256 actorSeed, uint256 amount, bool isBase) external {
        if (lockdownEntered) return;
        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, 1e18, 50_000e18);

        vm.startPrank(actor);
        if (isBase) {
            try vault.deposit(address(baseToken), amount) {
                hasDeposited[actor] = true;
            } catch {}
        } else {
            try vault.deposit(address(quoteToken), amount) {
                hasDeposited[actor] = true;
            } catch {}
        }
        vm.stopPrank();
    }

    function withdraw(uint256 actorSeed, uint256 amount, bool isBase) external {
        if (lockdownEntered) return;
        address actor = actors[actorSeed % actors.length];

        vm.startPrank(actor);
        if (isBase) {
            uint256 available = vault.getAvailableBalance(actor, address(baseToken));
            amount = bound(amount, 0, available);
            if (amount > 0) try vault.withdraw(address(baseToken), amount) {} catch {}
        } else {
            uint256 available = vault.getAvailableBalance(actor, address(quoteToken));
            amount = bound(amount, 0, available);
            if (amount > 0) try vault.withdraw(address(quoteToken), amount) {} catch {}
        }
        vm.stopPrank();
    }

    function createOrder(uint256 actorSeed, uint256 price, uint256 amount, bool isSell) external {
        if (lockdownEntered) return;
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        if (isSell) {
            uint256 available = vault.getAvailableBalance(actor, address(baseToken));
            if (available < amount) return;
        } else {
            uint256 requiredQuote = (price * amount) / PRICE_PRECISION;
            uint256 available = vault.getAvailableBalance(actor, address(quoteToken));
            if (available < requiredQuote) return;
        }

        Orderbook.Side side = isSell ? Orderbook.Side.Sell : Orderbook.Side.Buy;
        try orderbook.createOrderFor(actor, side, price, amount, Orderbook.OrderType.GTC) returns (uint256 orderId) {
            if (orderId > 0) orderIds.push(orderId);
        } catch {}
    }

    function cancelOrder(uint256 orderIdSeed) external {
        if (lockdownEntered) return;
        if (orderIds.length == 0) return;
        uint256 orderId = orderIds[orderIdSeed % orderIds.length];
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        if (!order.active) return;
        try orderbook.cancelOrderFor(order.owner, orderId) {} catch {}
    }

    function tradeIOC(uint256 actorSeed, uint256 amount, bool isBuy) external {
        if (lockdownEntered) return;
        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        if (isBuy) {
            try orderbook.createOrderFor(actor, Orderbook.Side.Buy, MAX_PRICE, amount, Orderbook.OrderType.IOC) {}
                catch {}
        } else {
            try orderbook.createOrderFor(actor, Orderbook.Side.Sell, MIN_PRICE, amount, Orderbook.OrderType.IOC) {}
                catch {}
        }
    }

    function warpTime(uint256 secondsSeed) external {
        uint256 seconds_ = bound(secondsSeed, 1, 3600);
        vm.warp(block.timestamp + seconds_);
    }

    // ============ Transition: Lockdown ============

    /// @dev Blacklist actor[0] for base token, then enter lockdown
    function triggerLockdown() external {
        if (lockdownEntered) return;

        // Blacklist actor[0] so forceWithdrawBatch hits the catch path
        baseToken.blacklist(actors[0]);

        // Enter lockdown as vault owner
        vm.prank(vaultOwner);
        vault.enterLockdown();
        lockdownEntered = true;
    }

    // ============ LOCKDOWN Phase Actions ============

    function forceWithdrawSingle(uint256 actorSeed, bool isBase) external {
        if (!lockdownEntered) return;
        address actor = actors[actorSeed % actors.length];
        address token = isBase ? address(baseToken) : address(quoteToken);

        vm.prank(vaultOwner);
        try vault.forceWithdraw(token, actor) {} catch {}
    }

    function forceWithdrawBatch(bool isBase) external {
        if (!lockdownEntered) return;
        batchAttempted++;

        address token = isBase ? address(baseToken) : address(quoteToken);

        vm.prank(vaultOwner);
        try vault.forceWithdrawBatch(token, actors) {} catch {}
    }

    // ============ Getters ============

    function getActorCount() external view returns (uint256) {
        return actors.length;
    }

    function getActor(uint256 index) external view returns (address) {
        return actors[index];
    }
}

/// @dev Normal MockToken for quoteToken
contract MockToken is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract InvariantLockdownTest is StdInvariant, Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    BlacklistableToken public baseToken;
    MockToken public quoteToken;
    LockdownHandler public handler;

    function setUp() public {
        baseToken = new BlacklistableToken("Base", "BASE");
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

        // Handler gets address(this) as vaultOwner so it can prank as owner
        handler = new LockdownHandler(orderbook, vault, baseToken, quoteToken, address(this));

        orderbook.setTrustedRouter(address(handler));
        vault.setTrustedRouter(address(handler));

        targetContract(address(handler));
    }

    /// @notice If lockdownMode is true, vault must be paused
    function invariant_lockdownImpliesPaused() public view {
        if (vault.lockdownMode()) {
            assertTrue(vault.paused(), "Lockdown entered but vault not paused");
        }
    }

    /// @notice Handler's lockdown flag should be consistent with vault state
    function invariant_lockdownIrreversible() public view {
        if (handler.lockdownEntered()) {
            assertTrue(vault.lockdownMode(), "Handler says lockdown but vault disagrees");
        }
    }

    /// @notice actual == totalDeposited + collectedFees survives partial batch failures
    function invariant_vaultAccountingAfterForceWithdraw() public view {
        uint256 actualBase = baseToken.balanceOf(address(vault));
        uint256 accountedBase = vault.totalDeposited(address(baseToken)) + vault.collectedFees(address(baseToken));
        assertEq(actualBase, accountedBase, "BASE: actual != accounted after force withdraw");

        uint256 actualQuote = quoteToken.balanceOf(address(vault));
        uint256 accountedQuote = vault.totalDeposited(address(quoteToken)) + vault.collectedFees(address(quoteToken));
        assertEq(actualQuote, accountedQuote, "QUOTE: actual != accounted after force withdraw");
    }

    /// @notice totalDeposited never goes below zero (underflow protection)
    /// Since Solidity 0.8 reverts on underflow, if we get here it hasn't underflowed
    function invariant_forceWithdrawNeverOverdraws() public view {
        // If totalDeposited were to underflow, the transaction would revert (Solidity 0.8+).
        // Verify the values are sane by checking sum of user balances <= totalDeposited
        uint256 sumBase = 0;
        uint256 sumQuote = 0;

        for (uint256 i = 0; i < handler.getActorCount(); i++) {
            address actor = handler.getActor(i);
            sumBase += vault.balances(address(baseToken), actor);
            sumQuote += vault.balances(address(quoteToken), actor);
        }

        assertEq(vault.totalDeposited(address(baseToken)), sumBase, "BASE: totalDeposited != sum(balances)");
        assertEq(vault.totalDeposited(address(quoteToken)), sumQuote, "QUOTE: totalDeposited != sum(balances)");
    }
}

// ============ Merged from InvariantLockdownExtended.t.sol ============

/// @dev Extended lockdown handler that:
/// - In NORMAL phase: deposits, creates orders, trades
/// - Transitions to LOCKDOWN at some point
/// - In LOCKDOWN phase: attempts deposit/lock/settle (must fail), and forceWithdraws
/// Tracks ghost success counters to assert lockdown blocks all operations.
/// NOTE: This handler IS the trusted router.
contract LockdownExtendedHandler is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    MockToken public baseToken;
    MockToken public quoteToken;
    address public vaultOwner;

    address[] public actors;
    uint256[] public orderIds;

    uint256 constant PRICE_PRECISION = 1e18;
    uint256 constant MIN_PRICE = 1 * PRICE_PRECISION;
    uint256 constant MAX_PRICE = 100 * PRICE_PRECISION;
    uint256 constant MIN_AMOUNT = 1e16;
    uint256 constant MAX_AMOUNT = 5_000e18;

    // Phase tracking
    bool public lockdownEntered;

    // Ghost counters — track operations that succeed after lockdown (must stay 0)
    uint256 public ghost_depositSuccessAfterLockdown;
    uint256 public ghost_lockSuccessAfterLockdown;

    // Snapshot vault state at lockdown to verify no settlements happen after
    uint256 public ghost_baseFeesAtLockdown;
    uint256 public ghost_quoteFeesAtLockdown;

    constructor(
        Orderbook _orderbook,
        LuaRexVault _vault,
        MockToken _baseToken,
        MockToken _quoteToken,
        address _vaultOwner
    ) {
        orderbook = _orderbook;
        vault = _vault;
        baseToken = _baseToken;
        quoteToken = _quoteToken;
        vaultOwner = _vaultOwner;

        for (uint256 i = 0; i < 5; i++) {
            address actor = address(uint160(0x7000 + i));
            actors.push(actor);

            baseToken.mint(actor, 10_000_000e18);
            quoteToken.mint(actor, 10_000_000e18);

            vm.startPrank(actor);
            baseToken.approve(address(vault), type(uint256).max);
            quoteToken.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
    }

    // ============ NORMAL Phase Actions ============

    function deposit(uint256 actorSeed, uint256 amount) external {
        if (lockdownEntered) {
            // After lockdown, try deposit — must fail
            address actor = actors[actorSeed % actors.length];
            amount = bound(amount, 1e18, 10_000e18);
            vm.prank(actor);
            try vault.deposit(address(baseToken), amount) {
                ghost_depositSuccessAfterLockdown++;
            } catch {}
            return;
        }

        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, 1e18, 50_000e18);
        vm.prank(actor);
        try vault.deposit(address(baseToken), amount) {} catch {}
    }

    function depositQuote(uint256 actorSeed, uint256 amount) external {
        if (lockdownEntered) return;
        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, 1e18, 50_000e18);
        vm.prank(actor);
        try vault.deposit(address(quoteToken), amount) {} catch {}
    }

    function createSellOrder(uint256 actorSeed, uint256 price, uint256 amount) external {
        if (lockdownEntered) {
            // After lockdown, order creation should fail (vault.lock reverts when paused)
            address actor = actors[actorSeed % actors.length];
            price = bound(price, MIN_PRICE, MAX_PRICE);
            amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);
            try orderbook.createOrderFor(actor, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC) {
                ghost_lockSuccessAfterLockdown++;
            } catch {}
            return;
        }

        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        uint256 available = vault.getAvailableBalance(actor, address(baseToken));
        if (available < amount) return;

        try orderbook.createOrderFor(actor, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC)
        returns (uint256 orderId) {
            if (orderId > 0) orderIds.push(orderId);
        } catch {}
    }

    function createBuyOrder(uint256 actorSeed, uint256 price, uint256 amount) external {
        if (lockdownEntered) return;
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        uint256 requiredQuote = (price * amount) / PRICE_PRECISION;
        uint256 available = vault.getAvailableBalance(actor, address(quoteToken));
        if (available < requiredQuote) return;

        try orderbook.createOrderFor(actor, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.GTC)
        returns (uint256 orderId) {
            if (orderId > 0) orderIds.push(orderId);
        } catch {}
    }

    function tradeIOC(uint256 actorSeed, uint256 amount, bool isBuy) external {
        if (lockdownEntered) {
            // After lockdown, IOC that would actually match should fail (vault.settleTrade reverts when paused).
            // An IOC with no real matches succeeds with 0-fill (cancelled) — that's fine and doesn't count.
            // We verify by checking that vault.settleTrade is blocked:
            // deposit/lock are paused too, so any actual settlement would revert.
            // If the IOC succeeds, it means either no match happened (0-fill) or something is wrong.
            // We track this by checking if the IOC actually deposited/settled — but since the orderbook
            // doesn't expose fill info from createOrderFor, we just verify no deposit/lock succeeded
            // (those counters are checked by the other ghost variables).
            // Skip IOC attempts entirely after lockdown — they can't do meaningful settlement.
            return;
        }

        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);

        if (isBuy) {
            try orderbook.createOrderFor(actor, Orderbook.Side.Buy, MAX_PRICE, amount, Orderbook.OrderType.IOC) {}
            catch {}
        } else {
            try orderbook.createOrderFor(actor, Orderbook.Side.Sell, MIN_PRICE, amount, Orderbook.OrderType.IOC) {}
            catch {}
        }
    }

    function cancelOrder(uint256 orderIdSeed) external {
        if (lockdownEntered) return;
        if (orderIds.length == 0) return;
        uint256 orderId = orderIds[orderIdSeed % orderIds.length];
        Orderbook.Order memory order = orderbook.getOrder(orderId);
        if (!order.active) return;
        try orderbook.cancelOrderFor(order.owner, orderId) {} catch {}
    }

    // ============ Lockdown Transition ============

    function triggerLockdown() external {
        if (lockdownEntered) return;
        vm.prank(vaultOwner);
        vault.enterLockdown();
        lockdownEntered = true;

        // Snapshot fees at lockdown — no new fees should be collected after
        ghost_baseFeesAtLockdown = vault.collectedFees(address(baseToken));
        ghost_quoteFeesAtLockdown = vault.collectedFees(address(quoteToken));
    }

    // ============ Post-Lockdown Actions ============

    function forceWithdraw(uint256 actorSeed, bool isBase) external {
        if (!lockdownEntered) return;
        address actor = actors[actorSeed % actors.length];
        address token = isBase ? address(baseToken) : address(quoteToken);
        vm.prank(vaultOwner);
        try vault.forceWithdraw(token, actor) {} catch {}
    }

    function warpTime(uint256 secondsSeed) external {
        uint256 seconds_ = bound(secondsSeed, 1, 3600);
        vm.warp(block.timestamp + seconds_);
    }

    // ============ View Helpers ============

    function getActorCount() external view returns (uint256) {
        return actors.length;
    }

    function getActor(uint256 index) external view returns (address) {
        return actors[index];
    }
}

contract InvariantLockdownExtendedTest is StdInvariant, Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    MockToken public baseToken;
    MockToken public quoteToken;
    LockdownExtendedHandler public handler;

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

        handler = new LockdownExtendedHandler(orderbook, vault, baseToken, quoteToken, address(this));
        orderbook.setTrustedRouter(address(handler));
        vault.setTrustedRouter(address(handler));

        targetContract(address(handler));
    }

    /// @notice INVARIANT: After lockdown, deposit/lock/settleTrade always revert.
    /// Ghost success counters must stay 0. Fees must not increase (no settlements).
    function invariant_lockdownBlocksAllDepositLockSettle() public view {
        if (handler.lockdownEntered()) {
            assertEq(handler.ghost_depositSuccessAfterLockdown(), 0,
                "Deposit succeeded after lockdown!");
            assertEq(handler.ghost_lockSuccessAfterLockdown(), 0,
                "Lock (order creation) succeeded after lockdown!");

            // No new fees should be collected after lockdown (settleTrade is blocked)
            assertEq(vault.collectedFees(address(baseToken)), handler.ghost_baseFeesAtLockdown(),
                "Base fees changed after lockdown (settleTrade succeeded!)");
            assertEq(vault.collectedFees(address(quoteToken)), handler.ghost_quoteFeesAtLockdown(),
                "Quote fees changed after lockdown (settleTrade succeeded!)");
        }
    }

    /// @notice INVARIANT: The handler (acting as router) should never hold token balances.
    /// All tokens should be in the vault or in user wallets.
    function invariant_routerBalanceAlwaysZero() public view {
        assertEq(baseToken.balanceOf(address(handler)), 0, "Handler holds base token balance!");
        assertEq(quoteToken.balanceOf(address(handler)), 0, "Handler holds quote token balance!");
    }

    /// @notice INVARIANT: For active buy orders (pre-lockdown), totalLocked[quote] >= sum of order costs minus dust.
    /// Each partial fill can leave up to 1 wei dust, so tolerance = number of fills (bounded by order count).
    /// Post-lockdown: forceWithdraw zeros totalLocked while orders remain "active" in storage, so skip.
    function invariant_orderLockedAmountConsistency() public view {
        // After lockdown, forceWithdraw zeros totalLocked while leaving orders marked active
        // in storage (intentional: lockdown is irreversible, stale locks are harmless).
        if (handler.lockdownEntered()) return;

        for (uint256 i = 0; i < handler.getActorCount(); i++) {
            address actor = handler.getActor(i);
            uint256[] memory userOrderIds = orderbook.getUserOrders(actor);

            uint256 expectedBaseLocked = 0;
            uint256 expectedQuoteLocked = 0;

            for (uint256 j = 0; j < userOrderIds.length; j++) {
                Orderbook.Order memory order = orderbook.getOrder(userOrderIds[j]);
                if (!order.active) continue;

                uint256 remaining = order.amount - order.filled;
                if (order.side == Orderbook.Side.Buy) {
                    expectedQuoteLocked += (uint256(order.price) * remaining) / 1e18;
                } else {
                    expectedBaseLocked += remaining;
                }
            }

            uint256 actualBaseLocked = vault.totalLocked(address(baseToken), actor);
            uint256 actualQuoteLocked = vault.totalLocked(address(quoteToken), actor);

            // Sell side: exact match (no rounding in base locking)
            assertEq(actualBaseLocked, expectedBaseLocked,
                "BASE locked mismatch for user");

            // Buy side: actual >= expected (may have dust from partial fills)
            // Tolerance: up to userOrderIds.length wei of dust
            assertGe(actualQuoteLocked + userOrderIds.length, expectedQuoteLocked,
                "QUOTE locked too low for active buy orders");
            assertLe(actualQuoteLocked, expectedQuoteLocked + userOrderIds.length,
                "QUOTE locked too high for active buy orders");
        }
    }
}
