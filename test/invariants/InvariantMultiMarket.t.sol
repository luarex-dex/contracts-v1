// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Orderbook} from "../../src/Orderbook.sol";
import {LuaRexVault} from "../../src/LuaRexVault.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract MockToken is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Handler for two orderbooks (A/B and A/C) sharing a single vault.
/// Tests multi-market locked fund coordination and cross-market accounting.
/// NOTE: This handler IS the trusted router for both markets.
contract MultiMarketHandler is Test {
    Orderbook public orderbookAB;
    Orderbook public orderbookAC;
    LuaRexVault public vault;
    MockToken public tokenA;
    MockToken public tokenB;
    MockToken public tokenC;

    address[] public actors;
    uint256[] public orderIdsAB;
    uint256[] public orderIdsAC;

    uint256 constant PRICE_PRECISION = 1e18;
    uint256 constant MIN_PRICE = 1 * PRICE_PRECISION;
    uint256 constant MAX_PRICE = 500 * PRICE_PRECISION;
    uint256 constant MIN_AMOUNT = 1e15;
    uint256 constant MAX_AMOUNT = 500e18;

    constructor(
        Orderbook _orderbookAB,
        Orderbook _orderbookAC,
        LuaRexVault _vault,
        MockToken _tokenA,
        MockToken _tokenB,
        MockToken _tokenC
    ) {
        orderbookAB = _orderbookAB;
        orderbookAC = _orderbookAC;
        vault = _vault;
        tokenA = _tokenA;
        tokenB = _tokenB;
        tokenC = _tokenC;

        for (uint256 i = 0; i < 5; i++) {
            address actor = address(uint160(0x4000 + i));
            actors.push(actor);

            tokenA.mint(actor, 1_000_000e18);
            tokenB.mint(actor, 1_000_000e18);
            tokenC.mint(actor, 1_000_000e18);

            vm.startPrank(actor);
            tokenA.approve(address(vault), type(uint256).max);
            tokenB.approve(address(vault), type(uint256).max);
            tokenC.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
    }

    // ============ Deposit Actions (need prank) ============

    function depositA(uint256 actorSeed, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, 1e18, 50_000e18);
        vm.prank(actor);
        vault.deposit(address(tokenA), amount);
    }

    function depositB(uint256 actorSeed, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, 1e18, 50_000e18);
        vm.prank(actor);
        vault.deposit(address(tokenB), amount);
    }

    function depositC(uint256 actorSeed, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, 1e18, 50_000e18);
        vm.prank(actor);
        vault.deposit(address(tokenC), amount);
    }

    // ============ Withdraw Actions (need prank) ============

    function withdrawA(uint256 actorSeed, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        uint256 available = vault.getAvailableBalance(actor, address(tokenA));
        amount = bound(amount, 0, available);
        if (amount == 0) return;
        vm.prank(actor);
        try vault.withdraw(address(tokenA), amount) {} catch {}
    }

    function withdrawB(uint256 actorSeed, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        uint256 available = vault.getAvailableBalance(actor, address(tokenB));
        amount = bound(amount, 0, available);
        if (amount == 0) return;
        vm.prank(actor);
        try vault.withdraw(address(tokenB), amount) {} catch {}
    }

    function withdrawC(uint256 actorSeed, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        uint256 available = vault.getAvailableBalance(actor, address(tokenC));
        amount = bound(amount, 0, available);
        if (amount == 0) return;
        vm.prank(actor);
        try vault.withdraw(address(tokenC), amount) {} catch {}
    }

    // ============ Order Actions on AB market (no prank — handler IS router) ============

    function createSellAB(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);
        uint256 available = vault.getAvailableBalance(actor, address(tokenA));
        if (available < amount) return;
        try orderbookAB.createOrderFor(actor, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC) returns (
            uint256 orderId
        ) {
            if (orderId > 0) orderIdsAB.push(orderId);
        } catch {}
    }

    function createBuyAB(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);
        uint256 requiredQuote = (price * amount) / PRICE_PRECISION;
        uint256 available = vault.getAvailableBalance(actor, address(tokenB));
        if (available < requiredQuote) return;
        try orderbookAB.createOrderFor(actor, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.GTC) returns (
            uint256 orderId
        ) {
            if (orderId > 0) orderIdsAB.push(orderId);
        } catch {}
    }

    function cancelOrderAB(uint256 orderIdSeed) external {
        if (orderIdsAB.length == 0) return;
        uint256 orderId = orderIdsAB[orderIdSeed % orderIdsAB.length];
        Orderbook.Order memory order = orderbookAB.getOrder(orderId);
        if (!order.active) return;
        try orderbookAB.cancelOrderFor(order.owner, orderId) {} catch {}
    }

    function tradeIOC_AB(uint256 actorSeed, uint256 amount, bool isBuy) external {
        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);
        if (isBuy) {
            try orderbookAB.createOrderFor(actor, Orderbook.Side.Buy, MAX_PRICE, amount, Orderbook.OrderType.IOC) {}
                catch {}
        } else {
            try orderbookAB.createOrderFor(actor, Orderbook.Side.Sell, MIN_PRICE, amount, Orderbook.OrderType.IOC) {}
                catch {}
        }
    }

    function editOrderAB(uint256 orderIdSeed, uint256 newPrice, uint256 newAmount) external {
        if (orderIdsAB.length == 0) return;
        uint256 orderId = orderIdsAB[orderIdSeed % orderIdsAB.length];
        Orderbook.Order memory order = orderbookAB.getOrder(orderId);
        if (!order.active) return;
        newPrice = bound(newPrice, MIN_PRICE, MAX_PRICE);
        newAmount = bound(newAmount, MIN_AMOUNT, MAX_AMOUNT);
        try orderbookAB.editOrderFor(order.owner, orderId, newPrice, newAmount) {} catch {}
    }

    // ============ Order Actions on AC market (no prank — handler IS router) ============

    function createSellAC(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);
        uint256 available = vault.getAvailableBalance(actor, address(tokenA));
        if (available < amount) return;
        try orderbookAC.createOrderFor(actor, Orderbook.Side.Sell, price, amount, Orderbook.OrderType.GTC) returns (
            uint256 orderId
        ) {
            if (orderId > 0) orderIdsAC.push(orderId);
        } catch {}
    }

    function createBuyAC(uint256 actorSeed, uint256 price, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        price = bound(price, MIN_PRICE, MAX_PRICE);
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);
        uint256 requiredQuote = (price * amount) / PRICE_PRECISION;
        uint256 available = vault.getAvailableBalance(actor, address(tokenC));
        if (available < requiredQuote) return;
        try orderbookAC.createOrderFor(actor, Orderbook.Side.Buy, price, amount, Orderbook.OrderType.GTC) returns (
            uint256 orderId
        ) {
            if (orderId > 0) orderIdsAC.push(orderId);
        } catch {}
    }

    function cancelOrderAC(uint256 orderIdSeed) external {
        if (orderIdsAC.length == 0) return;
        uint256 orderId = orderIdsAC[orderIdSeed % orderIdsAC.length];
        Orderbook.Order memory order = orderbookAC.getOrder(orderId);
        if (!order.active) return;
        try orderbookAC.cancelOrderFor(order.owner, orderId) {} catch {}
    }

    function tradeIOC_AC(uint256 actorSeed, uint256 amount, bool isBuy) external {
        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, MIN_AMOUNT, MAX_AMOUNT);
        if (isBuy) {
            try orderbookAC.createOrderFor(actor, Orderbook.Side.Buy, MAX_PRICE, amount, Orderbook.OrderType.IOC) {}
                catch {}
        } else {
            try orderbookAC.createOrderFor(actor, Orderbook.Side.Sell, MIN_PRICE, amount, Orderbook.OrderType.IOC) {}
                catch {}
        }
    }

    function editOrderAC(uint256 orderIdSeed, uint256 newPrice, uint256 newAmount) external {
        if (orderIdsAC.length == 0) return;
        uint256 orderId = orderIdsAC[orderIdSeed % orderIdsAC.length];
        Orderbook.Order memory order = orderbookAC.getOrder(orderId);
        if (!order.active) return;
        newPrice = bound(newPrice, MIN_PRICE, MAX_PRICE);
        newAmount = bound(newAmount, MIN_AMOUNT, MAX_AMOUNT);
        try orderbookAC.editOrderFor(order.owner, orderId, newPrice, newAmount) {} catch {}
    }

    // ============ Time Action ============

    function warpTime(uint256 secondsSeed) external {
        uint256 seconds_ = bound(secondsSeed, 1, 3600);
        vm.warp(block.timestamp + seconds_);
    }

    // ============ Getters ============

    function getActorCount() external view returns (uint256) {
        return actors.length;
    }

    function getActor(uint256 index) external view returns (address) {
        return actors[index];
    }

    function getOrderIdsABCount() external view returns (uint256) {
        return orderIdsAB.length;
    }

    function getOrderIdsACCount() external view returns (uint256) {
        return orderIdsAC.length;
    }
}

contract InvariantMultiMarketTest is StdInvariant, Test {
    Orderbook public orderbookAB;
    Orderbook public orderbookAC;
    LuaRexVault public vault;
    MockToken public tokenA;
    MockToken public tokenB;
    MockToken public tokenC;
    MultiMarketHandler public handler;

    function setUp() public {
        tokenA = new MockToken("Token A", "TKNA");
        tokenB = new MockToken("Token B", "TKNB");
        tokenC = new MockToken("Token C", "TKNC");

        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        // Market AB: tokenA (base) / tokenB (quote)
        orderbookAB = new Orderbook(
            address(vault),
            address(tokenA),
            address(tokenB),
            -50, // maker rebate
            300  // taker fee
        );

        // Market AC: tokenA (base) / tokenC (quote)
        orderbookAC = new Orderbook(
            address(vault),
            address(tokenA),
            address(tokenC),
            -30, // maker rebate
            200  // taker fee
        );

        vault.authorizeMarket(address(orderbookAB));
        vault.authorizeMarket(address(orderbookAC));

        handler = new MultiMarketHandler(orderbookAB, orderbookAC, vault, tokenA, tokenB, tokenC);

        orderbookAB.setTrustedRouter(address(handler));
        orderbookAC.setTrustedRouter(address(handler));
        vault.setTrustedRouter(address(handler));

        targetContract(address(handler));
    }

    /// @notice For each user+token: locked[marketAB] + locked[marketAC] == totalLocked
    function invariant_multiMarketLockedSumEqualsTotal() public view {
        for (uint256 i = 0; i < handler.getActorCount(); i++) {
            address actor = handler.getActor(i);

            // Token A is base in both markets — can be locked in both
            uint256 lockedAB_A = vault.locked(address(orderbookAB), address(tokenA), actor);
            uint256 lockedAC_A = vault.locked(address(orderbookAC), address(tokenA), actor);
            uint256 totalLocked_A = vault.totalLocked(address(tokenA), actor);
            assertEq(lockedAB_A + lockedAC_A, totalLocked_A, "TokenA: sum(market locked) != totalLocked");

            // Token B only locked in AB market
            uint256 lockedAB_B = vault.locked(address(orderbookAB), address(tokenB), actor);
            uint256 lockedAC_B = vault.locked(address(orderbookAC), address(tokenB), actor);
            uint256 totalLocked_B = vault.totalLocked(address(tokenB), actor);
            assertEq(lockedAB_B + lockedAC_B, totalLocked_B, "TokenB: sum(market locked) != totalLocked");

            // Token C only locked in AC market
            uint256 lockedAB_C = vault.locked(address(orderbookAB), address(tokenC), actor);
            uint256 lockedAC_C = vault.locked(address(orderbookAC), address(tokenC), actor);
            uint256 totalLocked_C = vault.totalLocked(address(tokenC), actor);
            assertEq(lockedAB_C + lockedAC_C, totalLocked_C, "TokenC: sum(market locked) != totalLocked");
        }
    }

    /// @notice available == balance - totalLocked holds for all users across all tokens
    function invariant_multiMarketAvailableBalance() public view {
        for (uint256 i = 0; i < handler.getActorCount(); i++) {
            address actor = handler.getActor(i);

            address[3] memory tokens = [address(tokenA), address(tokenB), address(tokenC)];
            for (uint256 t = 0; t < 3; t++) {
                uint256 balance = vault.balances(tokens[t], actor);
                uint256 totalLocked = vault.totalLocked(tokens[t], actor);
                uint256 available = vault.getAvailableBalance(actor, tokens[t]);
                assertEq(available, balance - totalLocked, "available != balance - totalLocked");
                assertGe(balance, totalLocked, "balance < totalLocked");
            }
        }
    }

    /// @notice actual == totalDeposited + collectedFees for all 3 tokens
    function invariant_vaultAccountingAllTokens() public view {
        address[3] memory tokens = [address(tokenA), address(tokenB), address(tokenC)];
        string[3] memory names = ["TokenA", "TokenB", "TokenC"];

        for (uint256 t = 0; t < 3; t++) {
            uint256 actual = ERC20(tokens[t]).balanceOf(address(vault));
            uint256 accounted = vault.totalDeposited(tokens[t]) + vault.collectedFees(tokens[t]);
            assertEq(actual, accounted, string.concat(names[t], ": actual != totalDeposited + collectedFees"));
        }
    }

    /// @notice AB market: no crossed book
    function invariant_noCrossedBookAB() public view {
        uint256 bestBid = orderbookAB.getBestBid();
        uint256 bestAsk = orderbookAB.getBestAsk();
        if (bestBid > 0 && bestAsk > 0) {
            assertLt(bestBid, bestAsk, "AB: crossed book");
        }
    }

    /// @notice AC market: no crossed book
    function invariant_noCrossedBookAC() public view {
        uint256 bestBid = orderbookAC.getBestBid();
        uint256 bestAsk = orderbookAC.getBestAsk();
        if (bestBid > 0 && bestAsk > 0) {
            assertLt(bestBid, bestAsk, "AC: crossed book");
        }
    }

    /// @notice Price levels sorted ascending on both sides for both markets
    function invariant_priceLevelsSortedBothMarkets() public view {
        // AB market
        uint256[] memory abAsks = orderbookAB.getPriceLevels(Orderbook.Side.Sell);
        for (uint256 i = 1; i < abAsks.length; i++) {
            assertGt(abAsks[i], abAsks[i - 1], "AB asks not sorted");
        }
        uint256[] memory abBids = orderbookAB.getPriceLevels(Orderbook.Side.Buy);
        for (uint256 i = 1; i < abBids.length; i++) {
            assertGt(abBids[i], abBids[i - 1], "AB bids not sorted");
        }

        // AC market
        uint256[] memory acAsks = orderbookAC.getPriceLevels(Orderbook.Side.Sell);
        for (uint256 i = 1; i < acAsks.length; i++) {
            assertGt(acAsks[i], acAsks[i - 1], "AC asks not sorted");
        }
        uint256[] memory acBids = orderbookAC.getPriceLevels(Orderbook.Side.Buy);
        for (uint256 i = 1; i < acBids.length; i++) {
            assertGt(acBids[i], acBids[i - 1], "AC bids not sorted");
        }
    }
}
