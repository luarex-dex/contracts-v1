// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Script, console} from "forge-std/Script.sol";
import {LuaRexVault} from "../src/LuaRexVault.sol";

contract DeployVault is Script {
    function run() external {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        // Deploy vault
        LuaRexVault vault = new LuaRexVault();
        console.log("LuaRexVault deployed at:", address(vault));
        console.log("Owner:", vault.owner());

        vm.stopBroadcast();
    }

    /// @notice Set trusted router on an existing vault
    function setTrustedRouter() external {
        address vaultAddress = vm.envAddress("VAULT_ADDRESS");
        address routerAddress = vm.envAddress("ROUTER_ADDRESS");

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        LuaRexVault vault = LuaRexVault(vaultAddress);
        vault.setTrustedRouter(routerAddress);

        console.log("Set trusted router on vault:", vaultAddress);
        console.log("Router address:", routerAddress);

        vm.stopBroadcast();
    }

    /// @notice Authorize a market on an existing vault
    function authorizeMarket() external {
        address vaultAddress = vm.envAddress("VAULT_ADDRESS");
        address marketAddress = vm.envAddress("MARKET_ADDRESS");

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        LuaRexVault vault = LuaRexVault(vaultAddress);
        vault.authorizeMarket(marketAddress);

        console.log("Authorized market on vault:", vaultAddress);
        console.log("Market address:", marketAddress);

        vm.stopBroadcast();
    }

    /// @notice Deauthorize a market on an existing vault
    function deauthorizeMarket() external {
        address vaultAddress = vm.envAddress("VAULT_ADDRESS");
        address marketAddress = vm.envAddress("MARKET_ADDRESS");

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        LuaRexVault vault = LuaRexVault(vaultAddress);
        vault.deauthorizeMarket(marketAddress);

        console.log("Deauthorized market on vault:", vaultAddress);
        console.log("Market address:", marketAddress);

        vm.stopBroadcast();
    }

    /// @notice Withdraw collected fees from an existing vault
    function withdrawFees() external {
        address vaultAddress = vm.envAddress("VAULT_ADDRESS");
        address tokenAddress = vm.envAddress("TOKEN_ADDRESS");

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        LuaRexVault vault = LuaRexVault(vaultAddress);
        uint256 feesBefore = vault.collectedFees(tokenAddress);
        vault.withdrawFees(tokenAddress, vm.addr(deployerPrivateKey));

        console.log("Withdrew fees from vault:", vaultAddress);
        console.log("Token:", tokenAddress);
        console.log("Amount:", feesBefore);

        vm.stopBroadcast();
    }

    /// @notice Pause the vault
    function pause() external {
        address vaultAddress = vm.envAddress("VAULT_ADDRESS");

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        LuaRexVault vault = LuaRexVault(vaultAddress);
        vault.pause();

        console.log("Paused vault:", vaultAddress);

        vm.stopBroadcast();
    }

    /// @notice Unpause the vault
    function unpause() external {
        address vaultAddress = vm.envAddress("VAULT_ADDRESS");

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        LuaRexVault vault = LuaRexVault(vaultAddress);
        vault.unpause();

        console.log("Unpaused vault:", vaultAddress);

        vm.stopBroadcast();
    }

    /// @notice Enable or disable token allowlist
    function setTokenAllowlistEnabled() external {
        address vaultAddress = vm.envAddress("VAULT_ADDRESS");
        bool enabled = vm.envBool("ENABLED");

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        LuaRexVault vault = LuaRexVault(vaultAddress);
        vault.setTokenAllowlistEnabled(enabled);

        console.log("Token allowlist enabled:", enabled);

        vm.stopBroadcast();
    }

    /// @notice Allow a single token
    function allowToken() external {
        address vaultAddress = vm.envAddress("VAULT_ADDRESS");
        address tokenAddress = vm.envAddress("TOKEN_ADDRESS");

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        LuaRexVault vault = LuaRexVault(vaultAddress);
        vault.allowToken(tokenAddress);

        console.log("Allowed token:", tokenAddress);

        vm.stopBroadcast();
    }

    /// @notice Disallow a token
    function disallowToken() external {
        address vaultAddress = vm.envAddress("VAULT_ADDRESS");
        address tokenAddress = vm.envAddress("TOKEN_ADDRESS");

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        LuaRexVault vault = LuaRexVault(vaultAddress);
        vault.disallowToken(tokenAddress);

        console.log("Disallowed token:", tokenAddress);

        vm.stopBroadcast();
    }

    /// @notice Emergency unlock funds from a deauthorized market
    function emergencyUnlock() external {
        address vaultAddress = vm.envAddress("VAULT_ADDRESS");
        address marketAddress = vm.envAddress("MARKET_ADDRESS");
        address userAddress = vm.envAddress("USER_ADDRESS");
        address tokenAddress = vm.envAddress("TOKEN_ADDRESS");

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        LuaRexVault vault = LuaRexVault(vaultAddress);
        vault.emergencyUnlock(marketAddress, userAddress, tokenAddress);

        console.log("Emergency unlocked funds for user:", userAddress);
        console.log("From market:", marketAddress);
        console.log("Token:", tokenAddress);

        vm.stopBroadcast();
    }

    /// @notice Rescue tokens accidentally sent to the vault
    function rescueTokens() external {
        address vaultAddress = vm.envAddress("VAULT_ADDRESS");
        address tokenAddress = vm.envAddress("TOKEN_ADDRESS");
        address toAddress = vm.envAddress("TO_ADDRESS");

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        LuaRexVault vault = LuaRexVault(vaultAddress);
        vault.rescueTokens(tokenAddress, toAddress);

        console.log("Rescued tokens:", tokenAddress);
        console.log("Sent to:", toAddress);

        vm.stopBroadcast();
    }
}
