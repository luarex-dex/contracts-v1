// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Script, console} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {OrderbookFactory} from "../src/OrderbookFactory.sol";
import {LuaRexRouterV1} from "../src/LuaRexRouterV1.sol";

/// @title Deploy Timelock
/// @notice Deploys an OpenZeppelin TimelockController for LuaRex governance
contract DeployTimelock is Script {
    function run() external returns (TimelockController) {
        address admin = vm.envOr("TIMELOCK_ADMIN", msg.sender);
        uint256 delay = vm.envOr("TIMELOCK_DELAY", uint256(2 days));

        console.log("Deploying TimelockController...");
        console.log("Admin (proposer + executor):", admin);
        console.log("Min delay:", delay, "seconds");

        vm.startBroadcast();

        address[] memory proposers = new address[](1);
        proposers[0] = admin;
        address[] memory executors = new address[](1);
        executors[0] = admin;

        // admin param = address(0) means no extra admin role; the timelock is self-administered.
        // The proposer/executor roles are sufficient for normal operation.
        TimelockController timelock = new TimelockController(delay, proposers, executors, address(0));

        vm.stopBroadcast();

        console.log("TimelockController deployed at:", address(timelock));

        return timelock;
    }
}

/// @title Secure Ownership Setup
/// @notice Deploys TimelockController, sets guardian, and transfers Factory + Router ownership to Timelock
/// @dev This is the recommended post-deployment hardening script.
///
/// Ownership architecture:
///   Timelock -> Factory -> Vault (+ all Markets)
///   Timelock -> Router
///
/// The Factory is the admin hub — it owns the Vault and all Markets via typed admin wrappers.
/// The Router has its own independent ownership.
/// Both use 2-step transfers, so this script initiates the transfer and the Timelock
/// must call acceptOwnership() on both to complete (scheduled as the first two Timelock ops).
///
/// Required env vars:
///   PRIVATE_KEY       - deployer private key (must own Factory and Router)
///   FACTORY_ADDRESS   - the OrderbookFactory address
///   ROUTER_ADDRESS    - the LuaRexRouterV1 address
///   GUARDIAN_ADDRESS  - the guardian address for emergency pausing
///   TIMELOCK_DELAY    - (optional) delay in seconds, default 2 days
contract SecureOwnership is Script {
    function run() external {
        address factoryAddress = vm.envAddress("FACTORY_ADDRESS");
        address routerAddress = vm.envAddress("ROUTER_ADDRESS");
        address guardianAddress = vm.envAddress("GUARDIAN_ADDRESS");
        uint256 timelockDelay = vm.envOr("TIMELOCK_DELAY", uint256(2 days));
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerPrivateKey);

        OrderbookFactory factory = OrderbookFactory(factoryAddress);
        LuaRexRouterV1 router = LuaRexRouterV1(payable(routerAddress));

        // Verify caller owns both contracts
        require(factory.owner() == deployer, "Caller must own Factory");
        require(router.owner() == deployer, "Caller must own Router");

        vm.startBroadcast(deployerPrivateKey);

        // 1. Deploy TimelockController with deployer as proposer+executor
        //    Also grant deployer DEFAULT_ADMIN_ROLE temporarily for setup
        address[] memory proposers = new address[](1);
        proposers[0] = deployer;
        address[] memory executors = new address[](1);
        executors[0] = deployer;

        TimelockController timelock = new TimelockController(timelockDelay, proposers, executors, deployer);
        console.log("TimelockController deployed at:", address(timelock));
        console.log("Min delay:", timelockDelay, "seconds");

        // 2. Set guardian on Factory (before transferring ownership)
        factory.setGuardian(guardianAddress);
        console.log("Guardian set on Factory:", guardianAddress);

        // 3. Transfer Factory ownership to Timelock (2-step: initiate)
        factory.transferOwnership(address(timelock));
        console.log("Factory ownership transfer initiated to Timelock");

        // 4. Transfer Router ownership to Timelock (2-step: initiate)
        router.transferOwnership(address(timelock));
        console.log("Router ownership transfer initiated to Timelock");

        // 5. Schedule acceptOwnership txs on Timelock (will be executable after delay)
        bytes memory acceptData = abi.encodeWithSignature("acceptOwnership()");

        timelock.schedule(factoryAddress, 0, acceptData, bytes32(0), bytes32(0), timelockDelay);
        console.log("Scheduled Factory acceptOwnership on Timelock");

        timelock.schedule(routerAddress, 0, acceptData, bytes32(0), bytes32("router_accept"), timelockDelay);
        console.log("Scheduled Router acceptOwnership on Timelock");

        // 6. Renounce the temporary DEFAULT_ADMIN_ROLE now that setup is complete
        timelock.renounceRole(timelock.DEFAULT_ADMIN_ROLE(), deployer);
        console.log("Renounced DEFAULT_ADMIN_ROLE for deployer");

        vm.stopBroadcast();

        // Log summary
        console.log("\n=== Secure Ownership Summary ===");
        console.log("TimelockController:", address(timelock));
        console.log("Proposer + Executor:", deployer);
        console.log("Min delay:", timelockDelay, "seconds");
        console.log("Guardian:", guardianAddress);
        console.log("");
        console.log("Factory:", factoryAddress);
        console.log("  -> pendingOwner: Timelock (call acceptOwnership after delay)");
        console.log("Router:", routerAddress);
        console.log("  -> pendingOwner: Timelock (call acceptOwnership after delay)");
        console.log("");
        console.log("NEXT STEPS:");
        console.log("1. Wait for timelock delay to pass");
        console.log("2. Execute Factory acceptOwnership:");
        console.log(
            "   cast send <TIMELOCK> 'execute(address,uint256,bytes,bytes32,bytes32)' <FACTORY> 0 <ACCEPT_DATA> 0x0 0x0"
        );
        console.log("3. Execute Router acceptOwnership:");
        console.log(
            "   cast send <TIMELOCK> 'execute(address,uint256,bytes,bytes32,bytes32)' <ROUTER> 0 <ACCEPT_DATA> 0x0 <SALT>"
        );
        console.log("4. (Optional) Transfer proposer/executor roles to a multisig via timelocked operations");
    }
}

/// @title Complete Ownership Transfer
/// @notice Executes the scheduled acceptOwnership operations on the TimelockController
/// @dev Run this after the timelock delay has passed
///
/// Required env vars:
///   PRIVATE_KEY       - timelock executor private key
///   TIMELOCK_ADDRESS  - the TimelockController address
///   FACTORY_ADDRESS   - the OrderbookFactory address
///   ROUTER_ADDRESS    - the LuaRexRouterV1 address
contract CompleteOwnershipTransfer is Script {
    function run() external {
        address timelockAddress = vm.envAddress("TIMELOCK_ADDRESS");
        address factoryAddress = vm.envAddress("FACTORY_ADDRESS");
        address routerAddress = vm.envAddress("ROUTER_ADDRESS");
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        TimelockController timelock = TimelockController(payable(timelockAddress));
        bytes memory acceptData = abi.encodeWithSignature("acceptOwnership()");

        vm.startBroadcast(deployerPrivateKey);

        // Execute Factory acceptOwnership
        timelock.execute(factoryAddress, 0, acceptData, bytes32(0), bytes32(0));
        console.log("Factory ownership accepted by Timelock");

        // Execute Router acceptOwnership (uses salt to differentiate from factory op)
        timelock.execute(routerAddress, 0, acceptData, bytes32(0), bytes32("router_accept"));
        console.log("Router ownership accepted by Timelock");

        vm.stopBroadcast();

        // Verify
        OrderbookFactory factory = OrderbookFactory(factoryAddress);
        LuaRexRouterV1 router = LuaRexRouterV1(payable(routerAddress));

        console.log("\n=== Ownership Verified ===");
        console.log("Factory owner:", factory.owner());
        console.log("Router owner:", router.owner());
    }
}
