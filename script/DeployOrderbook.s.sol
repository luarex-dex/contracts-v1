// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Script, console} from "forge-std/Script.sol";
import {OrderbookFactory} from "../src/OrderbookFactory.sol";
import {Orderbook} from "../src/Orderbook.sol";

contract DeployOrderbook is Script {
    function run() external {
        // Configuration
        address factoryAddress = vm.envAddress("FACTORY_ADDRESS");
        address baseToken = vm.envAddress("BASE_TOKEN");
        address quoteToken = vm.envAddress("QUOTE_TOKEN");

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        OrderbookFactory factory = OrderbookFactory(factoryAddress);

        // Create market through factory
        address market = factory.createMarket(baseToken, quoteToken);

        Orderbook orderbook = Orderbook(market);

        console.log("Market created at:", market);
        console.log("Base token:", baseToken);
        console.log("Quote token:", quoteToken);
        console.log("Owner:", orderbook.owner());
        console.log("Taker fee (tenths of bps):", orderbook.takerFee());

        vm.stopBroadcast();
    }
}
