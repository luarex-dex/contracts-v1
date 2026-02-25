// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Test, console} from "forge-std/Test.sol";
import {Orderbook} from "../src/Orderbook.sol";
import {LuaRexVault} from "../src/LuaRexVault.sol";
import {OrderbookFactory} from "../src/OrderbookFactory.sol";
import {OrderbookDeployer} from "../src/OrderbookDeployer.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract MockToken is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract RealDoSTest is Test {
    Orderbook public orderbook;
    LuaRexVault public vault;
    OrderbookFactory public factory;
    MockToken public baseToken;
    MockToken public quoteToken;

    address public owner = makeAddr("owner");
    address public attacker = makeAddr("attacker");
    address public victim = makeAddr("victim");

    function setUp() public {
        vm.startPrank(owner);
        vault = new LuaRexVault();
        vault.setTokenAllowlistEnabled(false);

        OrderbookDeployer deployer = new OrderbookDeployer();
        factory = new OrderbookFactory(address(vault), address(deployer));
        deployer.setFactory(address(factory));

        baseToken = new MockToken("Base", "BASE");
        quoteToken = new MockToken("Quote", "QUOTE");

        vault.transferOwnership(address(factory));
        factory.acceptVaultOwnership();

        address market = factory.createMarket(address(baseToken), address(quoteToken));
        orderbook = Orderbook(market);
        
        factory.setMarketMinOrderSize(address(orderbook), 10e18);
        vm.stopPrank();

        quoteToken.mint(attacker, 10_000_000e18);
        vm.startPrank(attacker);
        quoteToken.approve(address(vault), type(uint256).max);
        vault.deposit(address(quoteToken), 10_000_000e18);
        vm.stopPrank();

        baseToken.mint(victim, 1_000_000e18);
        quoteToken.mint(victim, 1_000_000e18);
        vm.startPrank(victim);
        baseToken.approve(address(vault), type(uint256).max);
        quoteToken.approve(address(vault), type(uint256).max);
        vault.deposit(address(baseToken), 1_000_000e18);
        vault.deposit(address(quoteToken), 1_000_000e18);
        vm.stopPrank();
    }

    function test_RealDoS() public {
        uint256 numLevels = 3000;

        vm.startPrank(attacker);
        for(uint256 i = 1; i <= numLevels; i++) {
            orderbook.createOrder(Orderbook.Side.Buy, i, 10e18, Orderbook.OrderType.GTC);
        }
        vm.stopPrank();

        uint256 lockedQuote = vault.getLockedBalance(address(orderbook), attacker, address(quoteToken));
        console.log("Quote tokens locked by attacker:", lockedQuote);
        
        vm.startPrank(victim);
        uint256 gasBefore = gasleft();
        // Victim places order in the middle
        orderbook.createOrder(Orderbook.Side.Buy, 1500, 10e18, Orderbook.OrderType.GTC);
        uint256 gasUsed = gasBefore - gasleft();
        vm.stopPrank();

        console.log("Gas used for victim insertion:", gasUsed);
        assertTrue(gasUsed < 500_000, "DoS mitigation failed: gas used should be low");
    }
}
