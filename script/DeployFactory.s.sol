// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Script, console} from "forge-std/Script.sol";
import {LuaRexVault} from "../src/LuaRexVault.sol";
import {LuaRexRouterV1} from "../src/LuaRexRouterV1.sol";
import {OrderbookFactory} from "../src/OrderbookFactory.sol";
import {OrderbookDeployer} from "../src/OrderbookDeployer.sol";
import {OrderbookLens} from "../src/OrderbookLens.sol";

contract DeployFactory is Script {

    /// @notice Deploy complete system: vault, router, and factory
    /// @dev This is the recommended deployment method for fresh deployments
    function run() external {
        address wethAddress = vm.envAddress("WETH_ADDRESS");
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        // 1. Deploy vault
        LuaRexVault vault = new LuaRexVault();
        console.log("LuaRexVault deployed at:", address(vault));

        // 2. Deploy deployer and factory
        OrderbookDeployer deployer = new OrderbookDeployer();
        console.log("OrderbookDeployer deployed at:", address(deployer));

        OrderbookFactory factory = new OrderbookFactory(address(vault), address(deployer));
        console.log("OrderbookFactory deployed at:", address(factory));

        // 3. Set factory on deployer (required before any market creation)
        deployer.setFactory(address(factory));
        console.log("Factory set on deployer");

        // 4. Deploy router (needs factory address)
        LuaRexRouterV1 router = new LuaRexRouterV1(address(vault), wethAddress, address(factory));
        console.log("LuaRexRouterV1 deployed at:", address(router));

        // 5. Set trusted router on vault (MUST be done before transferring ownership)
        vault.setTrustedRouter(address(router));
        console.log("Router set as trusted on vault");

        // 6. Set trusted router on factory (for new markets)
        factory.setTrustedRouter(address(router));
        console.log("Router set as trusted on factory");

        // 7. Deploy lens (stateless periphery for aggregated view functions)
        OrderbookLens lens = new OrderbookLens();
        console.log("OrderbookLens deployed at:", address(lens));

        // 8. Transfer vault ownership to factory (2-step: transferOwnership + acceptOwnership)
        vault.transferOwnership(address(factory));
        factory.acceptVaultOwnership();
        console.log("Vault ownership transferred to factory");

        // Log final state
        console.log("\n=== Deployment Summary ===");
        console.log("VAULT_ADDRESS=", address(vault));
        console.log("ROUTER_ADDRESS=", address(router));
        console.log("FACTORY_ADDRESS=", address(factory));
        console.log("LENS_ADDRESS=", address(lens));
        console.log("Factory owner:", factory.owner());
        console.log("Vault owner:", vault.owner());
        console.log("Default taker fee (tenths of bps):", factory.defaultTakerFee());

        vm.stopBroadcast();
    }

    /// @notice Deploy factory with an existing vault (vault must have trusted router set)
    /// @dev Use this if you already deployed vault and router separately
    function deployWithExistingVault() external {
        address vaultAddress = vm.envAddress("VAULT_ADDRESS");
        address routerAddress = vm.envAddress("ROUTER_ADDRESS");
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        LuaRexVault vault = LuaRexVault(vaultAddress);

        // Verify caller owns the vault
        require(vault.owner() == vm.addr(deployerPrivateKey), "Caller must own the vault");

        // Deploy deployer and factory
        OrderbookDeployer deployer = new OrderbookDeployer();
        console.log("OrderbookDeployer deployed at:", address(deployer));

        OrderbookFactory factory = new OrderbookFactory(vaultAddress, address(deployer));
        console.log("OrderbookFactory deployed at:", address(factory));

        // Set factory on deployer (required before any market creation)
        deployer.setFactory(address(factory));
        console.log("Factory set on deployer");

        // Set trusted router on factory
        factory.setTrustedRouter(routerAddress);
        console.log("Router set as trusted on factory");

        // Deploy lens (stateless periphery for aggregated view functions)
        OrderbookLens lens = new OrderbookLens();
        console.log("OrderbookLens deployed at:", address(lens));

        // Transfer vault ownership to factory (2-step: transferOwnership + acceptOwnership)
        vault.transferOwnership(address(factory));
        factory.acceptVaultOwnership();
        console.log("Vault ownership transferred to factory");

        console.log("\n=== Deployment Summary ===");
        console.log("Vault:", vaultAddress);
        console.log("Router:", routerAddress);
        console.log("Factory:", address(factory));
        console.log("Lens:", address(lens));
        console.log("Factory owner:", factory.owner());

        vm.stopBroadcast();
    }

    /// @notice Create a new market via the factory
    function createMarket() external {
        address factoryAddress = vm.envAddress("FACTORY_ADDRESS");
        address baseToken = vm.envAddress("BASE_TOKEN");
        address quoteToken = vm.envAddress("QUOTE_TOKEN");
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        OrderbookFactory factory = OrderbookFactory(factoryAddress);
        address market = factory.createMarket(baseToken, quoteToken);

        console.log("Market created at:", market);
        console.log("Base token:", baseToken);
        console.log("Quote token:", quoteToken);

        vm.stopBroadcast();
    }

    /// @notice Set default fees for new markets
    function setDefaultFees() external {
        address factoryAddress = vm.envAddress("FACTORY_ADDRESS");
        int256 makerFee = vm.envInt("MAKER_FEE");
        uint256 takerFee = vm.envUint("TAKER_FEE");
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        OrderbookFactory factory = OrderbookFactory(factoryAddress);
        factory.setDefaultFees(makerFee, takerFee);

        console.log("Default fees updated on factory:", factoryAddress);
        console.log("Taker fee (tenths of bps):", takerFee);

        vm.stopBroadcast();
    }

    /// @notice Set fees on an existing market
    function setMarketFees() external {
        address factoryAddress = vm.envAddress("FACTORY_ADDRESS");
        address marketAddress = vm.envAddress("MARKET_ADDRESS");
        int256 makerFee = vm.envInt("MAKER_FEE");
        uint256 takerFee = vm.envUint("TAKER_FEE");
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        OrderbookFactory factory = OrderbookFactory(factoryAddress);
        factory.setMarketFees(marketAddress, makerFee, takerFee);

        console.log("Set fees on market:", marketAddress);
        console.log("Taker fee (tenths of bps):", takerFee);

        vm.stopBroadcast();
    }

    /// @notice Pause a market
    function pauseMarket() external {
        address factoryAddress = vm.envAddress("FACTORY_ADDRESS");
        address marketAddress = vm.envAddress("MARKET_ADDRESS");
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        OrderbookFactory factory = OrderbookFactory(factoryAddress);
        factory.pauseMarket(marketAddress);

        console.log("Paused market:", marketAddress);

        vm.stopBroadcast();
    }

    /// @notice Unpause a market
    function unpauseMarket() external {
        address factoryAddress = vm.envAddress("FACTORY_ADDRESS");
        address marketAddress = vm.envAddress("MARKET_ADDRESS");
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        OrderbookFactory factory = OrderbookFactory(factoryAddress);
        factory.unpauseMarket(marketAddress);

        console.log("Unpaused market:", marketAddress);

        vm.stopBroadcast();
    }

    /// @notice Transfer market ownership (for special cases)
    function transferMarketOwnership() external {
        address factoryAddress = vm.envAddress("FACTORY_ADDRESS");
        address marketAddress = vm.envAddress("MARKET_ADDRESS");
        address newOwner = vm.envAddress("NEW_OWNER");
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        OrderbookFactory factory = OrderbookFactory(factoryAddress);
        factory.transferMarketOwnership(marketAddress, newOwner);

        console.log("Transferred ownership of market:", marketAddress);
        console.log("New owner:", newOwner);

        vm.stopBroadcast();
    }

    /// @notice Set trusted router on all existing markets
    function setAllMarketsRouter() external {
        address factoryAddress = vm.envAddress("FACTORY_ADDRESS");
        address routerAddress = vm.envAddress("ROUTER_ADDRESS");
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        OrderbookFactory factory = OrderbookFactory(factoryAddress);
        uint256 marketsCount = factory.getMarketsCount();
        factory.setMarketsRouterRange(routerAddress, 0, marketsCount);

        console.log("Set router on all markets");
        console.log("Router:", routerAddress);
        console.log("Markets updated:", marketsCount);

        vm.stopBroadcast();
    }

    /// @notice Get market address by token pair (view function, no gas cost)
    function getMarketByPair() external view {
        address factoryAddress = vm.envAddress("FACTORY_ADDRESS");
        address baseToken = vm.envAddress("BASE_TOKEN");
        address quoteToken = vm.envAddress("QUOTE_TOKEN");

        OrderbookFactory factory = OrderbookFactory(factoryAddress);
        address market = factory.getMarketByPair(baseToken, quoteToken);

        console.log("Factory:", factoryAddress);
        console.log("Base token:", baseToken);
        console.log("Quote token:", quoteToken);
        console.log("Market address:", market);

        if (market == address(0)) {
            console.log("Status: Market does not exist");
        } else {
            console.log("Status: Market found");
        }
    }

    /// @notice List all markets in the factory
    function listMarkets() external view {
        address factoryAddress = vm.envAddress("FACTORY_ADDRESS");

        OrderbookFactory factory = OrderbookFactory(factoryAddress);
        uint256 count = factory.getMarketsCount();

        console.log("Factory:", factoryAddress);
        console.log("Total markets:", count);
        console.log("");

        address[] memory markets = factory.getAllMarkets();
        for (uint256 i = 0; i < markets.length; i++) {
            console.log("Market", i, ":", markets[i]);
        }
    }

    /// @notice Allow a token on the vault
    function allowToken() external {
        address factoryAddress = vm.envAddress("FACTORY_ADDRESS");
        address tokenAddress = vm.envAddress("TOKEN_ADDRESS");
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        OrderbookFactory factory = OrderbookFactory(factoryAddress);
        factory.allowVaultToken(tokenAddress);

        console.log("Allowed token on vault via factory:", factoryAddress);
        console.log("Token:", tokenAddress);

        vm.stopBroadcast();
    }

    /// @notice Disallow a token on the vault
    function disallowToken() external {
        address factoryAddress = vm.envAddress("FACTORY_ADDRESS");
        address tokenAddress = vm.envAddress("TOKEN_ADDRESS");
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        OrderbookFactory factory = OrderbookFactory(factoryAddress);
        factory.disallowVaultToken(tokenAddress);

        console.log("Disallowed token on vault via factory:", factoryAddress);
        console.log("Token:", tokenAddress);

        vm.stopBroadcast();
    }

    /// @notice Withdraw collected protocol fees from vault
    /// @dev Set env vars: FACTORY_ADDRESS, TOKEN_ADDRESS, FEE_RECIPIENT (optional, defaults to deployer)
    function withdrawFees() external {
        address factoryAddress = vm.envAddress("FACTORY_ADDRESS");
        address tokenAddress = vm.envAddress("TOKEN_ADDRESS");
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address recipient = vm.envOr("FEE_RECIPIENT", vm.addr(deployerPrivateKey));

        OrderbookFactory factory = OrderbookFactory(factoryAddress);
        address vaultAddress = address(factory.vault());
        uint256 fees = LuaRexVault(vaultAddress).collectedFees(tokenAddress);

        console.log("Vault:", vaultAddress);
        console.log("Token:", tokenAddress);
        console.log("Collected fees:", fees);
        console.log("Recipient:", recipient);

        if (fees == 0) {
            console.log("No fees to withdraw");
            return;
        }

        vm.startBroadcast(deployerPrivateKey);
        factory.withdrawVaultFees(tokenAddress, recipient);
        vm.stopBroadcast();

        console.log("Fees withdrawn successfully");
    }
}
