// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Script, console} from "forge-std/Script.sol";
import {LuaRexVault} from "../src/LuaRexVault.sol";
import {LuaRexRouterV1} from "../src/LuaRexRouterV1.sol";
import {OrderbookFactory} from "../src/OrderbookFactory.sol";
import {Orderbook} from "../src/Orderbook.sol";

contract DeployRouter is Script {
    function run() external {
        // Configuration
        address wethAddress = vm.envAddress("WETH_ADDRESS");
        address factoryAddress = vm.envAddress("FACTORY_ADDRESS");

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        // Get vault from factory
        LuaRexVault vault = LuaRexVault(address(OrderbookFactory(factoryAddress).vault()));
        console.log("Vault:", address(vault));

        // Deploy router with vault, WETH, and factory
        LuaRexRouterV1 router = new LuaRexRouterV1(address(vault), wethAddress, factoryAddress);
        console.log("Router deployed at:", address(router));
        console.log("WETH address:", wethAddress);
        console.log("Factory address:", factoryAddress);

        // Set router as trusted on vault (requires caller to be vault owner)
        vault.setTrustedRouter(address(router));
        console.log("Router set as trusted on vault");

        vm.stopBroadcast();
    }

    /// @notice Helper to set router as trusted on an orderbook
    /// @dev Run separately after deploying router
    function setTrustedRouter() external {
        address orderbookAddress = vm.envAddress("ORDERBOOK_ADDRESS");
        address routerAddress = vm.envAddress("ROUTER_ADDRESS");

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        Orderbook orderbook = Orderbook(orderbookAddress);
        orderbook.setTrustedRouter(routerAddress);

        console.log("Set trusted router on orderbook:", orderbookAddress);
        console.log("Router address:", routerAddress);

        vm.stopBroadcast();
    }

    /// @notice Set fees on an orderbook
    function setFees() external {
        address orderbookAddress = vm.envAddress("ORDERBOOK_ADDRESS");
        int256 makerFee = vm.envInt("MAKER_FEE");
        uint256 takerFee = vm.envUint("TAKER_FEE");

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        Orderbook orderbook = Orderbook(orderbookAddress);
        orderbook.setFees(makerFee, takerFee);

        console.log("Set fees on orderbook:", orderbookAddress);
        console.log("Taker fee (tenths of bps):", takerFee);

        vm.stopBroadcast();
    }

    /// @notice Pause an orderbook
    function pauseOrderbook() external {
        address orderbookAddress = vm.envAddress("ORDERBOOK_ADDRESS");

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        Orderbook orderbook = Orderbook(orderbookAddress);
        orderbook.pause();

        console.log("Paused orderbook:", orderbookAddress);

        vm.stopBroadcast();
    }

    /// @notice Unpause an orderbook
    function unpauseOrderbook() external {
        address orderbookAddress = vm.envAddress("ORDERBOOK_ADDRESS");

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        Orderbook orderbook = Orderbook(orderbookAddress);
        orderbook.unpause();

        console.log("Unpaused orderbook:", orderbookAddress);

        vm.stopBroadcast();
    }
}
