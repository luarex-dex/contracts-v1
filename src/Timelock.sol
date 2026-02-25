// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

// LuaRex governance uses OpenZeppelin's audited TimelockController.
// See: https://docs.openzeppelin.com/contracts/5.x/api/governance#TimelockController
//
// This replaces the previous custom Timelock implementation.
// Import TimelockController from here or directly from OpenZeppelin.
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
