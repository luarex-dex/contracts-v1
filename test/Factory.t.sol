// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, stdError} from "forge-std/Test.sol";
import {OrderbookFactory, IOrderbookSetup} from "../src/OrderbookFactory.sol";
import {OrderbookDeployer} from "../src/OrderbookDeployer.sol";
import {Orderbook} from "../src/Orderbook.sol";
import {LuaRexVault} from "../src/LuaRexVault.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract MockToken is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice Minimal router for delegated order operations in tests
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

    function createOrder(Orderbook orderbook, Orderbook.Side side, uint256 price, uint256 amount)
        external
        returns (uint256)
    {
        return orderbook.createOrderFor(msg.sender, side, price, amount, Orderbook.OrderType.GTC);
    }

    function cancelOrder(Orderbook orderbook, uint256 orderId) external {
        orderbook.cancelOrderFor(msg.sender, orderId);
    }
}

// --- Orderbook Factory ---

contract OrderbookFactoryTest is Test {
    OrderbookFactory public factory;
    LuaRexVault public vault;
    MockToken public tokenA;
    MockToken public tokenB;
    MockToken public tokenC;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");

    function setUp() public {
        // Deploy vault first
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        // Deploy deployer and factory
        OrderbookDeployer deployer = new OrderbookDeployer();
        vm.prank(owner);
        factory = new OrderbookFactory(address(vault), address(deployer));
        deployer.setFactory(address(factory));

        // Transfer vault ownership to factory (2-step: transferOwnership + acceptOwnership)
        vault.transferOwnership(address(factory));
        vm.prank(owner);
        factory.acceptVaultOwnership();

        tokenA = new MockToken("Token A", "TKNA");
        tokenB = new MockToken("Token B", "TKNB");
        tokenC = new MockToken("Token C", "TKNC");
    }

    // ============ Market Creation Tests ============

    function test_OwnerCanCreateMarket() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        assertTrue(market != address(0));
        assertEq(factory.getMarketsCount(), 1);
        assertEq(factory.markets(0), market);
        assertEq(factory.getMarketByPair(address(tokenA), address(tokenB)), market);
    }

    function test_MarketHasCorrectTokens() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        Orderbook orderbook = Orderbook(market);
        assertEq(address(orderbook.baseToken()), address(tokenA));
        assertEq(address(orderbook.quoteToken()), address(tokenB));
    }

    function test_MarketHasDefaultFees() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        Orderbook orderbook = Orderbook(market);
        assertEq(orderbook.makerFee(), -50); // -0.05%
        assertEq(orderbook.takerFee(), 300); // 0.3%
    }

    function test_MarketOwnershipStaysWithFactory() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        Orderbook orderbook = Orderbook(market);
        // Factory keeps ownership for centralized management
        assertEq(orderbook.owner(), address(factory));
    }

    function test_RevertNonOwnerCreateMarket() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        factory.createMarket(address(tokenA), address(tokenB));
    }

    function test_RevertDuplicateMarket() public {
        vm.startPrank(owner);
        factory.createMarket(address(tokenA), address(tokenB));

        vm.expectRevert(OrderbookFactory.MarketAlreadyExists.selector);
        factory.createMarket(address(tokenA), address(tokenB));
        vm.stopPrank();
    }

    function test_RevertSameTokens() public {
        vm.prank(owner);
        vm.expectRevert(OrderbookFactory.InvalidTokens.selector);
        factory.createMarket(address(tokenA), address(tokenA));
    }

    function test_RevertZeroAddress() public {
        vm.startPrank(owner);

        vm.expectRevert(OrderbookFactory.InvalidTokens.selector);
        factory.createMarket(address(0), address(tokenB));

        vm.expectRevert(OrderbookFactory.InvalidTokens.selector);
        factory.createMarket(address(tokenA), address(0));

        vm.stopPrank();
    }

    function test_CreateMultipleMarkets() public {
        vm.startPrank(owner);

        address market1 = factory.createMarket(address(tokenA), address(tokenB));
        address market2 = factory.createMarket(address(tokenA), address(tokenC));
        address market3 = factory.createMarket(address(tokenB), address(tokenC));

        assertEq(factory.getMarketsCount(), 3);

        address[] memory allMarkets = factory.getAllMarkets();
        assertEq(allMarkets.length, 3);
        assertEq(allMarkets[0], market1);
        assertEq(allMarkets[1], market2);
        assertEq(allMarkets[2], market3);

        vm.stopPrank();
    }

    // ============ Default Fees Tests ============

    function test_SetDefaultFees() public {
        vm.prank(owner);
        factory.setDefaultFees(-100, 500);

        assertEq(factory.defaultMakerFee(), -100);
        assertEq(factory.defaultTakerFee(), 500);

        // New market should use new defaults
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        Orderbook orderbook = Orderbook(market);
        assertEq(orderbook.makerFee(), -100);
        assertEq(orderbook.takerFee(), 500);
    }

    function test_RevertInvalidDefaultFees() public {
        vm.startPrank(owner);

        vm.expectRevert(OrderbookFactory.InvalidFee.selector);
        factory.setDefaultFees(-10010, 300);

        vm.expectRevert(OrderbookFactory.InvalidFee.selector);
        factory.setDefaultFees(10010, 300);

        vm.expectRevert(OrderbookFactory.InvalidFee.selector);
        factory.setDefaultFees(-50, 10010);

        vm.stopPrank();
    }

    // ============ Event Tests ============

    function test_EmitMarketCreated() public {
        vm.prank(owner);
        vm.expectEmit(false, true, true, true);
        emit OrderbookFactory.MarketCreated(address(0), address(tokenA), address(tokenB), owner);
        factory.createMarket(address(tokenA), address(tokenB));
    }

    function test_EmitDefaultFeesUpdated() public {
        vm.prank(owner);
        vm.expectEmit(true, true, true, true);
        emit OrderbookFactory.DefaultFeesUpdated(-100, 500);
        factory.setDefaultFees(-100, 500);
    }

    // ============ Market Fees Tests ============

    function test_SetMarketFees() public {
        vm.startPrank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        factory.setMarketFees(market, -100, 250);
        vm.stopPrank();

        Orderbook orderbook = Orderbook(market);
        assertEq(orderbook.makerFee(), -100);
        assertEq(orderbook.takerFee(), 250);
    }

    function test_RevertNonOwnerSetMarketFees() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        factory.setMarketFees(market, -100, 250);
    }

    // ============ Integration Tests ============

    function test_FullMarketConfiguration() public {
        vm.startPrank(owner);

        // Create market
        address market = factory.createMarket(address(tokenA), address(tokenB));

        // Set fees
        factory.setMarketFees(market, 0, 200); // 0% maker, 0.2% taker

        vm.stopPrank();

        // Verify all settings
        Orderbook orderbook = Orderbook(market);
        assertEq(orderbook.makerFee(), 0);
        assertEq(orderbook.takerFee(), 200);
    }

    function test_ConfigureMultipleMarkets() public {
        vm.startPrank(owner);

        address market1 = factory.createMarket(address(tokenA), address(tokenB));
        address market2 = factory.createMarket(address(tokenA), address(tokenC));

        // Configure markets with different fees
        factory.setMarketFees(market1, -50, 300);
        factory.setMarketFees(market2, 0, 500);

        vm.stopPrank();

        // Verify each market has its own configuration
        Orderbook ob1 = Orderbook(market1);
        Orderbook ob2 = Orderbook(market2);

        assertEq(ob1.makerFee(), -50);
        assertEq(ob1.takerFee(), 300);
        assertEq(ob2.makerFee(), 0);
        assertEq(ob2.takerFee(), 500);
    }

    // ============ Parameter Enforcement Tests ============

    function _setupMarketWithTrader(address market) internal {
        // Set up a trusted router (use factory as router for simplicity)
        vm.prank(owner);
        factory.setMarketRouter(market, address(factory));

        // Authorize factory as market on vault to enable locking
        // (Factory already owns vault, market is already authorized)

        // Fund alice
        tokenA.mint(alice, 1000e18);
        tokenB.mint(alice, 1000e18);

        // Alice deposits to vault
        vm.startPrank(alice);
        tokenA.approve(address(vault), type(uint256).max);
        tokenB.approve(address(vault), type(uint256).max);
        vault.deposit(address(tokenA), 500e18);
        vault.deposit(address(tokenB), 500e18);
        vm.stopPrank();

        // Skip a block to avoid flash loan protection
        vm.roll(block.number + 1);
    }

    function test_ParameterEnforcement() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        _setupMarketWithTrader(market);

        Orderbook orderbook = Orderbook(market);

        // Valid order via router
        vm.prank(address(factory));
        uint256 orderId = orderbook.createOrderFor(
            alice,
            Orderbook.Side.Sell,
            1000,
            1e16,
            Orderbook.OrderType.GTC
        );
        assertTrue(orderId > 0);
    }
}

// --- Factory Security ---

contract FactorySecurityTest is Test {
    OrderbookFactory public factory;
    LuaRexVault public vault;
    MockToken public tokenA;
    MockToken public tokenB;
    MockToken public tokenC;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public router = makeAddr("router");

    OrderbookDeployer public deployer;

    function setUp() public {
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        deployer = new OrderbookDeployer();

        vm.prank(owner);
        factory = new OrderbookFactory(address(vault), address(deployer));
        deployer.setFactory(address(factory));

        // Transfer vault ownership to factory (2-step: transferOwnership + acceptOwnership)
        vault.transferOwnership(address(factory));
        vm.prank(owner);
        factory.acceptVaultOwnership();

        tokenA = new MockToken("Token A", "TKNA");
        tokenB = new MockToken("Token B", "TKNB");
        tokenC = new MockToken("Token C", "TKNC");
    }

    // ============ Constructor Security ============

    function test_RevertConstructorWithZeroVault() public {
        vm.expectRevert(OrderbookFactory.ZeroAddress.selector);
        new OrderbookFactory(address(0), address(deployer));
    }

    function test_RevertConstructorWithZeroDeployer() public {
        vm.expectRevert(OrderbookFactory.ZeroAddress.selector);
        new OrderbookFactory(address(vault), address(0));
    }

    function test_ConstructorSetsCorrectOwner() public {
        OrderbookDeployer newDeployer = new OrderbookDeployer();
        vm.prank(alice);
        OrderbookFactory newFactory = new OrderbookFactory(address(vault), address(newDeployer));
        newDeployer.setFactory(address(newFactory));
        assertEq(newFactory.owner(), alice);
    }

    function test_VaultIsImmutable() public {
        assertEq(address(factory.vault()), address(vault));
        // Cannot change vault - it's immutable
    }

    // ============ Pair Hash Asymmetry Tests ============

    function test_AsymmetricPairHash_CanCreateBothDirections() public {
        // This tests whether A/B and B/A are treated as different markets
        // This is by design but users should be aware
        vm.startPrank(owner);

        address marketAB = factory.createMarket(address(tokenA), address(tokenB));
        address marketBA = factory.createMarket(address(tokenB), address(tokenA));

        // Both markets exist with different addresses
        assertTrue(marketAB != marketBA);
        assertEq(factory.getMarketsCount(), 2);

        // Each can be looked up with correct pair order only
        assertEq(factory.getMarketByPair(address(tokenA), address(tokenB)), marketAB);
        assertEq(factory.getMarketByPair(address(tokenB), address(tokenA)), marketBA);

        // Swapped lookup returns address(0) or the other market
        assertTrue(factory.getMarketByPair(address(tokenA), address(tokenB)) != marketBA);
        vm.stopPrank();
    }

    function test_PairHashCollision_SameTokensDifferentOrder() public {
        vm.startPrank(owner);
        factory.createMarket(address(tokenA), address(tokenB));

        // Can create reverse pair (not a collision)
        factory.createMarket(address(tokenB), address(tokenA));

        // But cannot create same pair twice
        vm.expectRevert(OrderbookFactory.MarketAlreadyExists.selector);
        factory.createMarket(address(tokenA), address(tokenB));
        vm.stopPrank();
    }

    // ============ Market Router Management ============
    // Factory now keeps ownership of markets, so these functions work

    function test_SetMarketRouterWorks() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        // Market owner is factory itself (not factory.owner())
        assertEq(Orderbook(market).owner(), address(factory));

        // Factory can set router because it owns the market
        vm.prank(owner);
        factory.setMarketRouter(market, router);

        assertEq(Orderbook(market).trustedRouter(), router);
    }

    function test_SetMarketsRouterRangeWorks() public {
        vm.startPrank(owner);
        address market1 = factory.createMarket(address(tokenA), address(tokenB));
        address market2 = factory.createMarket(address(tokenA), address(tokenC));

        factory.setMarketsRouterRange(router, 0, 2);
        vm.stopPrank();

        assertEq(Orderbook(market1).trustedRouter(), router);
        assertEq(Orderbook(market2).trustedRouter(), router);
    }

    function test_OnlyOwnerCanSetMarketRouter() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        factory.setMarketRouter(market, router);
    }

    // ============ Market Ownership Transfer ============

    function test_TransferMarketOwnership() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        assertEq(Orderbook(market).owner(), address(factory));

        vm.prank(owner);
        factory.transferMarketOwnership(market, alice);

        // Ownable2Step: owner unchanged until accepted
        assertEq(Orderbook(market).owner(), address(factory));

        vm.prank(alice);
        Orderbook(market).acceptOwnership();

        assertEq(Orderbook(market).owner(), alice);
    }

    function test_TransferMarketOwnership_EmitsEvent() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        vm.prank(owner);
        vm.expectEmit(true, true, false, false);
        emit OrderbookFactory.MarketOwnershipTransferred(market, alice);
        factory.transferMarketOwnership(market, alice);
    }

    function test_RevertTransferMarketOwnershipToZero() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        vm.prank(owner);
        vm.expectRevert(OrderbookFactory.ZeroAddress.selector);
        factory.transferMarketOwnership(market, address(0));
    }

    function test_OnlyOwnerCanTransferMarketOwnership() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        factory.transferMarketOwnership(market, alice);
    }

    function test_CannotManageMarketAfterOwnershipTransfer() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        vm.prank(owner);
        factory.transferMarketOwnership(market, alice);

        // Alice accepts ownership
        vm.prank(alice);
        Orderbook(market).acceptOwnership();

        // Factory can no longer manage this market
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(factory)));
        factory.setMarketRouter(market, router);

        // But alice can manage it directly
        vm.prank(alice);
        Orderbook(market).setTrustedRouter(router);
        assertEq(Orderbook(market).trustedRouter(), router);
    }

    // ============ Market Pause/Unpause ============

    function test_PauseMarket() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        vm.prank(owner);
        factory.pauseMarket(market);

        assertTrue(Orderbook(market).paused());
    }

    function test_UnpauseMarket() public {
        vm.startPrank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));
        factory.pauseMarket(market);
        factory.unpauseMarket(market);
        vm.stopPrank();

        assertFalse(Orderbook(market).paused());
    }

    function test_OnlyOwnerOrGuardianCanPauseMarket() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        vm.prank(alice);
        vm.expectRevert(OrderbookFactory.NotGuardian.selector);
        factory.pauseMarket(market);
    }

    // ============ Market Fees ============

    function test_SetMarketFeesSecurity() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        vm.prank(owner);
        factory.setMarketFees(market, -200, 500);

        assertEq(Orderbook(market).makerFee(), -200);
        assertEq(Orderbook(market).takerFee(), 500);
    }

    function test_OnlyOwnerCanSetMarketFees() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        factory.setMarketFees(market, -200, 500);
    }

    // ============ Trusted Router in Factory ============

    function test_TrustedRouterSetOnCreation() public {
        vm.startPrank(owner);
        factory.setTrustedRouter(router);

        address market = factory.createMarket(address(tokenA), address(tokenB));
        vm.stopPrank();

        // Router should be set during creation
        assertEq(Orderbook(market).trustedRouter(), router);
    }

    function test_TrustedRouterCanBeZero() public {
        vm.prank(owner);
        factory.setTrustedRouter(address(0));
        assertEq(factory.trustedRouter(), address(0));
    }

    function test_MarketCreatedWithoutRouterIfNotSet() public {
        assertEq(factory.trustedRouter(), address(0));

        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        assertEq(Orderbook(market).trustedRouter(), address(0));
    }

    function test_OnlyOwnerCanSetTrustedRouter() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        factory.setTrustedRouter(router);
    }

    function test_OnlyOwnerCanCreateMarkets() public {
        // Non-owner cannot create markets
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        factory.createMarket(address(tokenA), address(tokenB));

        // Owner can
        vm.prank(owner);
        factory.createMarket(address(tokenA), address(tokenC));
    }

    // ============ Vault Authorization Tests ============

    function test_MarketIsAuthorizedOnVault() public {
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        assertTrue(vault.authorizedMarkets(market));
    }

    function test_RevertIfVaultNotOwnedByFactory() public {
        // Deploy new vault that factory doesn't own
        LuaRexVault newVault = new LuaRexVault();
        OrderbookDeployer newDeployer = new OrderbookDeployer();
        // Don't transfer ownership to factory

        vm.prank(owner);
        OrderbookFactory newFactory = new OrderbookFactory(address(newVault), address(newDeployer));
        newDeployer.setFactory(address(newFactory));

        // Market creation will fail when trying to authorize
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(newFactory)));
        newFactory.createMarket(address(tokenA), address(tokenB));
    }

    // ============ Fee Boundary Tests ============

    function test_FeeBoundary_MaxMakerFee_RevertsPositive() public {
        // Positive makerFee is now rejected
        vm.prank(owner);
        vm.expectRevert(OrderbookFactory.InvalidFee.selector);
        factory.setDefaultFees(1, 300);
    }

    function test_FeeBoundary_MinMakerFee() public {
        // makerFee=-1000 requires takerFee>=1000 for non-negative net fee
        vm.prank(owner);
        factory.setDefaultFees(-10000, 10000);
        assertEq(factory.defaultMakerFee(), -10000);
    }

    function test_FeeBoundary_MaxTakerFee() public {
        vm.prank(owner);
        factory.setDefaultFees(-50, 10000);
        assertEq(factory.defaultTakerFee(), 10000);
    }

    function test_FeeBoundary_ZeroFees() public {
        vm.prank(owner);
        factory.setDefaultFees(0, 0);
        assertEq(factory.defaultMakerFee(), 0);
        assertEq(factory.defaultTakerFee(), 0);

        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));
        assertEq(Orderbook(market).makerFee(), 0);
        assertEq(Orderbook(market).takerFee(), 0);
    }

    function test_RevertFeeBoundary_MakerFeeAboveMax() public {
        vm.prank(owner);
        vm.expectRevert(OrderbookFactory.InvalidFee.selector);
        factory.setDefaultFees(10010, 300);
    }

    function test_RevertFeeBoundary_MakerFeeBelowMin() public {
        vm.prank(owner);
        vm.expectRevert(OrderbookFactory.InvalidFee.selector);
        factory.setDefaultFees(-10010, 300);
    }

    function test_RevertFeeBoundary_TakerFeeAboveMax() public {
        vm.prank(owner);
        vm.expectRevert(OrderbookFactory.InvalidFee.selector);
        factory.setDefaultFees(-50, 10010);
    }

    function test_OnlyOwnerCanSetFees() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        factory.setDefaultFees(-100, 500);
    }

    // ============ Gas Limits with Many Markets ============

    function test_GetAllMarketsGasWithManyMarkets() public {
        vm.startPrank(owner);

        // Create 50 markets
        for (uint256 i = 0; i < 50; i++) {
            address base = address(uint160(1000 + i));
            address quote = address(uint160(2000 + i));
            factory.createMarket(base, quote);
        }

        vm.stopPrank();

        uint256 gasBefore = gasleft();
        address[] memory markets = factory.getAllMarkets();
        uint256 gasUsed = gasBefore - gasleft();

        assertEq(markets.length, 50);
        // Should be reasonable gas usage
        assertLt(gasUsed, 500_000);
    }

    // ============ Token Validation Edge Cases ============

    function test_RevertBothTokensZero() public {
        vm.prank(owner);
        vm.expectRevert(OrderbookFactory.InvalidTokens.selector);
        factory.createMarket(address(0), address(0));
    }

    function test_RevertBaseTokenZero() public {
        vm.prank(owner);
        vm.expectRevert(OrderbookFactory.InvalidTokens.selector);
        factory.createMarket(address(0), address(tokenB));
    }

    function test_RevertQuoteTokenZero() public {
        vm.prank(owner);
        vm.expectRevert(OrderbookFactory.InvalidTokens.selector);
        factory.createMarket(address(tokenA), address(0));
    }

    function test_RevertSameToken() public {
        vm.prank(owner);
        vm.expectRevert(OrderbookFactory.InvalidTokens.selector);
        factory.createMarket(address(tokenA), address(tokenA));
    }

    function test_CanCreateWithNonContractAddresses() public {
        // Factory doesn't validate if addresses are contracts
        // This allows creating markets for tokens not yet deployed (rare case)
        address fakeToken1 = makeAddr("fakeToken1");
        address fakeToken2 = makeAddr("fakeToken2");

        vm.prank(owner);
        address market = factory.createMarket(fakeToken1, fakeToken2);

        assertTrue(market != address(0));
        assertEq(address(Orderbook(market).baseToken()), fakeToken1);
    }

    // ============ Ownership Transfer Tests ============

    function test_FactoryOwnershipTransfer() public {
        // Ownable2Step: transferOwnership sets pendingOwner, acceptOwnership completes it
        vm.prank(owner);
        factory.transferOwnership(alice);

        // Owner is still the original until alice accepts
        assertEq(factory.owner(), owner);
        assertEq(factory.pendingOwner(), alice);

        vm.prank(alice);
        factory.acceptOwnership();

        assertEq(factory.owner(), alice);

        // Alice can now create markets
        vm.prank(alice);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        // Market ownership stays with factory (for centralized management)
        assertEq(Orderbook(market).owner(), address(factory));
    }

    function test_FactoryOwnershipTransfer_OldOwnerCantCreate() public {
        vm.prank(owner);
        factory.transferOwnership(alice);

        vm.prank(alice);
        factory.acceptOwnership();

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        factory.createMarket(address(tokenA), address(tokenB));
    }

    function test_RenounceOwnership() public {
        vm.prank(owner);
        factory.renounceOwnership();

        assertEq(factory.owner(), address(0));

        // No one can create markets
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        factory.createMarket(address(tokenA), address(tokenB));
    }

    // ============ View Function Tests ============

    function test_GetMarketsCount_Empty() public view {
        assertEq(factory.getMarketsCount(), 0);
    }

    function test_GetAllMarkets_Empty() public view {
        address[] memory markets = factory.getAllMarkets();
        assertEq(markets.length, 0);
    }

    function test_GetMarketByPair_NonExistent() public view {
        assertEq(factory.getMarketByPair(address(tokenA), address(tokenB)), address(0));
    }

    function test_Markets_IndexAccess() public {
        vm.startPrank(owner);
        address market1 = factory.createMarket(address(tokenA), address(tokenB));
        address market2 = factory.createMarket(address(tokenA), address(tokenC));
        vm.stopPrank();

        assertEq(factory.markets(0), market1);
        assertEq(factory.markets(1), market2);
    }

    function test_Markets_IndexOutOfBounds() public {
        vm.prank(owner);
        factory.createMarket(address(tokenA), address(tokenB));

        vm.expectRevert(bytes(""));  // auto-generated array getter reverts with empty data
        factory.markets(1); // Only index 0 exists
    }

    // ============ Event Tests ============

    function test_EmitTrustedRouterUpdated() public {
        vm.prank(owner);
        vm.expectEmit(true, false, false, false);
        emit OrderbookFactory.TrustedRouterUpdated(router);
        factory.setTrustedRouter(router);
    }

    function test_EmitMarketCreated_CorrectCreator() public {
        vm.prank(owner);
        vm.expectEmit(false, true, true, true);
        emit OrderbookFactory.MarketCreated(address(0), address(tokenA), address(tokenB), owner);
        factory.createMarket(address(tokenA), address(tokenB));
    }

    // ============ Fuzz Tests ============

    function testFuzz_DefaultFees(int256 makerFee, uint256 takerFee) public {
        // Bound to valid range
        makerFee = bound(makerFee, -10000, 0);
        takerFee = bound(takerFee, 0, 10000);

        // Net fee must be non-negative (same constraint as Orderbook constructor)
        vm.assume(int256(takerFee) + makerFee >= 0);

        vm.prank(owner);
        factory.setDefaultFees(makerFee, takerFee);

        assertEq(factory.defaultMakerFee(), makerFee);
        assertEq(factory.defaultTakerFee(), takerFee);
    }

    function testFuzz_MarketCreation(address base, address quote) public {
        vm.assume(base != address(0) && quote != address(0));
        vm.assume(base != quote);
        vm.assume(base != address(factory) && quote != address(factory));
        vm.assume(base != address(vault) && quote != address(vault));

        vm.prank(owner);
        address market = factory.createMarket(base, quote);

        assertTrue(market != address(0));
        assertEq(factory.getMarketByPair(base, quote), market);
    }

    // ============ Integration Tests ============

    function test_FullWorkflow() public {
        // 1. Set trusted router
        vm.prank(owner);
        factory.setTrustedRouter(router);

        // 2. Set custom fees
        vm.prank(owner);
        factory.setDefaultFees(-100, 250);

        // 3. Create market
        vm.prank(owner);
        address market = factory.createMarket(address(tokenA), address(tokenB));

        // 4. Verify market configuration
        Orderbook ob = Orderbook(market);
        assertEq(ob.owner(), address(factory)); // Factory owns market
        assertEq(ob.trustedRouter(), router);
        assertEq(ob.makerFee(), -100);
        assertEq(ob.takerFee(), 250);
        assertEq(address(ob.baseToken()), address(tokenA));
        assertEq(address(ob.quoteToken()), address(tokenB));
        assertTrue(vault.authorizedMarkets(market));

        // 5. Verify factory state
        assertEq(factory.getMarketsCount(), 1);
        assertEq(factory.getMarketByPair(address(tokenA), address(tokenB)), market);

        // 6. Factory owner can manage market via factory
        vm.prank(owner);
        factory.setMarketFees(market, -150, 350);
        assertEq(ob.makerFee(), -150);
        assertEq(ob.takerFee(), 350);

        // 7. Optionally transfer market ownership out (2-step)
        vm.prank(owner);
        factory.transferMarketOwnership(market, alice);
        vm.prank(alice);
        ob.acceptOwnership();
        assertEq(ob.owner(), alice);
    }
}

// --- Factory Delist & Relisted ---

/// @title Factory Delist & Relisted Tests
/// @notice Tests for delistMarket behavior: tracking removal, vault deauthorization,
///         pair re-creation blocking, stuck orders, emergency unlock recovery, and double-delist revert
contract FactoryDelistRelistedTest is Test {
    OrderbookFactory public factory;
    OrderbookDeployer public deployer;
    LuaRexVault public vault;
    TestRouter public router;
    MockToken public tokenA;
    MockToken public tokenB;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");

    uint256 constant PRICE_PRECISION = 1e18;

    function setUp() public {
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);
        deployer = new OrderbookDeployer();

        vm.prank(owner);
        factory = new OrderbookFactory(address(vault), address(deployer));
        deployer.setFactory(address(factory));

        // Transfer vault ownership to factory (2-step)
        vault.transferOwnership(address(factory));
        vm.prank(owner);
        factory.acceptVaultOwnership();

        tokenA = new MockToken("Token A", "TKNA");
        tokenB = new MockToken("Token B", "TKNB");

        // Deploy a TestRouter and configure it on the vault via factory
        router = new TestRouter(address(vault));
        vm.prank(owner);
        factory.setVaultRouter(address(router));
    }

    // ============ Helpers ============

    /// @dev Create a market via factory, configure router,
    ///      then transfer ownership to `owner` so admin calls (like setTrustedRouter) work directly.
    function _createAndConfigureMarket() internal returns (address market) {
        vm.startPrank(owner);
        market = factory.createMarket(address(tokenA), address(tokenB));
        factory.setMarketRouter(market, address(router));
        vm.stopPrank();
    }

    /// @dev Fund a user with tokens, have them approve the router, and deposit into the vault
    function _fundAndDeposit(address user, address token, uint256 amount) internal {
        MockToken(token).mint(user, amount);
        vm.startPrank(user);
        ERC20(token).approve(address(router), amount);
        router.deposit(token, amount);
        vm.stopPrank();
    }

    // ============ Tests ============

    /// @notice After delisting, factory.isMarket should return false
    function test_DelistMarketRemovesFromTracking() public {
        address market = _createAndConfigureMarket();

        // Verify market is tracked
        assertTrue(factory.isMarket(market));

        // Delist
        vm.prank(owner);
        factory.delistMarket(market);

        // isMarket should be false
        assertFalse(factory.isMarket(market));
    }

    /// @notice Delisting deauthorizes the market on vault, preventing new lock operations
    function test_DelistMarketDeauthorizesOnVault() public {
        address market = _createAndConfigureMarket();

        // Fund alice and create an order (locks funds on vault)
        _fundAndDeposit(alice, address(tokenA), 100e18);
        vm.prank(alice);
        router.createOrder(Orderbook(market), Orderbook.Side.Sell, 1e18, 10e18);

        // Verify market is authorized
        assertTrue(vault.authorizedMarkets(market));

        // Delist
        vm.prank(owner);
        factory.delistMarket(market);

        // Vault should no longer authorize this market
        assertFalse(vault.authorizedMarkets(market));

        // Attempting to create a new order should revert because the market
        // can no longer call vault.lock (NotAuthorizedMarket)
        vm.prank(alice);
        vm.expectRevert(LuaRexVault.NotAuthorizedMarket.selector);
        router.createOrder(Orderbook(market), Orderbook.Side.Sell, 1e18, 5e18);
    }

    /// @notice getMarket mapping IS cleared on delist, so recreating same pair succeeds
    function test_DelistMarketCanRecreateSamePair() public {
        address market = _createAndConfigureMarket();

        // Delist
        vm.prank(owner);
        factory.delistMarket(market);

        // Pair mapping was cleared, so creating the same pair again succeeds
        vm.prank(owner);
        address newMarket = factory.createMarket(address(tokenA), address(tokenB));
        assertTrue(newMarket != address(0));
        assertTrue(factory.isMarket(newMarket));
        assertTrue(vault.authorizedMarkets(newMarket));
    }

    /// @notice Orders on a delisted market cannot be cancelled via router because
    ///         cancel triggers vault.unlock which requires an authorized market
    function test_DelistMarketExistingOrdersCancellable() public {
        address market = _createAndConfigureMarket();

        // Alice creates a sell order
        _fundAndDeposit(alice, address(tokenA), 100e18);
        vm.prank(alice);
        uint256 orderId = router.createOrder(Orderbook(market), Orderbook.Side.Sell, 1e18, 50e18);

        // Verify order is active
        Orderbook.Order memory order = Orderbook(market).getOrder(orderId);
        assertTrue(order.active);

        // Delist the market
        vm.prank(owner);
        factory.delistMarket(market);

        // Alice can cancel her order on the delisted market (skips vault.unlock)
        vm.prank(alice);
        router.cancelOrder(Orderbook(market), orderId);

        // Order should now be inactive
        order = Orderbook(market).getOrder(orderId);
        assertFalse(order.active);
    }

    /// @notice After delisting, owner can emergency unlock stuck funds via factory.emergencyUnlock,
    ///         and the user can then withdraw
    function test_DelistMarketThenEmergencyUnlock() public {
        address market = _createAndConfigureMarket();

        // Alice deposits and creates a sell order (locks base tokens)
        _fundAndDeposit(alice, address(tokenA), 100e18);
        vm.prank(alice);
        router.createOrder(Orderbook(market), Orderbook.Side.Sell, 1e18, 50e18);

        // Verify locked funds
        uint256 lockedBefore = vault.getLockedBalance(market, alice, address(tokenA));
        assertEq(lockedBefore, 50e18);

        // Delist market
        vm.prank(owner);
        factory.delistMarket(market);

        // Owner calls emergencyUnlock via factory
        vm.prank(owner);
        factory.emergencyUnlock(market, alice, address(tokenA));

        // Locked balance should now be zero
        uint256 lockedAfter = vault.getLockedBalance(market, alice, address(tokenA));
        assertEq(lockedAfter, 0);

        // Alice's full balance should be available for withdrawal
        uint256 available = vault.getAvailableBalance(alice, address(tokenA));
        assertEq(available, 100e18);

        // Alice can withdraw
        vm.prank(alice);
        vault.withdraw(address(tokenA), 100e18);
        assertEq(tokenA.balanceOf(alice), 100e18);
    }

    /// @notice Delisting a market twice should revert because isMarket is already false
    function test_DelistMarketTwiceReverts() public {
        address market = _createAndConfigureMarket();

        // First delist succeeds
        vm.prank(owner);
        factory.delistMarket(market);

        // Second delist reverts with NotFactoryMarket (onlyFactoryMarket modifier)
        vm.prank(owner);
        vm.expectRevert(OrderbookFactory.NotFactoryMarket.selector);
        factory.delistMarket(market);
    }
}
