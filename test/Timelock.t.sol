// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @dev Simple contract to test timelock functionality
contract MockOwnable is Ownable {
    uint256 public value;
    bool public paused;

    constructor() Ownable(msg.sender) {}

    function setValue(uint256 _value) external onlyOwner {
        value = _value;
    }

    function pause() external onlyOwner {
        paused = true;
    }

    function unpause() external onlyOwner {
        paused = false;
    }
}

contract TimelockTest is Test {
    TimelockController public timelock;
    MockOwnable public mock;

    address public admin = makeAddr("admin");
    address public user = makeAddr("user");
    address public newAdmin = makeAddr("newAdmin");

    uint256 constant DELAY = 2 days;

    // OZ events
    event CallScheduled(
        bytes32 indexed id,
        uint256 indexed index,
        address target,
        uint256 value,
        bytes data,
        bytes32 predecessor,
        uint256 delay
    );
    event CallExecuted(bytes32 indexed id, uint256 indexed index, address target, uint256 value, bytes data);
    event Cancelled(bytes32 indexed id);
    event MinDelayChange(uint256 oldDuration, uint256 newDuration);

    function setUp() public {
        address[] memory proposers = new address[](1);
        proposers[0] = admin;
        address[] memory executors = new address[](1);
        executors[0] = admin;

        timelock = new TimelockController(DELAY, proposers, executors, address(0));
        mock = new MockOwnable();

        // Transfer mock ownership to timelock
        mock.transferOwnership(address(timelock));
    }

    // ============ Helper ============

    function _scheduleAndExecute(address target, uint256 value, bytes memory data, bytes32 salt) internal {
        vm.prank(admin);
        timelock.schedule(target, value, data, bytes32(0), salt, DELAY);
        vm.warp(block.timestamp + DELAY);
        vm.prank(admin);
        timelock.execute(target, value, data, bytes32(0), salt);
    }

    // ============ Constructor Tests ============

    function test_Constructor() public view {
        assertEq(timelock.getMinDelay(), DELAY);
        assertTrue(timelock.hasRole(timelock.PROPOSER_ROLE(), admin));
        assertTrue(timelock.hasRole(timelock.EXECUTOR_ROLE(), admin));
        assertTrue(timelock.hasRole(timelock.CANCELLER_ROLE(), admin));
    }

    // ============ Schedule Tests ============

    function test_Schedule() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);
        bytes32 id = timelock.hashOperation(address(mock), 0, data, bytes32(0), bytes32(0));

        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);

        assertTrue(timelock.isOperationPending(id));
        assertFalse(timelock.isOperationReady(id));
    }

    function test_Schedule_EmitsEvent() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);

        vm.expectEmit(true, true, false, true);
        emit CallScheduled(
            timelock.hashOperation(address(mock), 0, data, bytes32(0), bytes32(0)),
            0,
            address(mock),
            0,
            data,
            bytes32(0),
            DELAY
        );

        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);
    }

    function test_Schedule_RevertNotProposer() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);
        bytes32 proposerRole = timelock.PROPOSER_ROLE();

        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, user, proposerRole)
        );
        vm.prank(user);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);
    }

    function test_Schedule_RevertAlreadyScheduled() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);

        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);

        vm.prank(admin);
        vm.expectRevert(); // TimelockUnexpectedOperationState
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);
    }

    // ============ Execute Tests ============

    function test_Execute() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);

        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);

        vm.warp(block.timestamp + DELAY);

        vm.prank(admin);
        timelock.execute(address(mock), 0, data, bytes32(0), bytes32(0));

        assertEq(mock.value(), 42);
    }

    function test_Execute_EmitsEvent() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);
        bytes32 id = timelock.hashOperation(address(mock), 0, data, bytes32(0), bytes32(0));

        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);

        vm.warp(block.timestamp + DELAY);

        vm.expectEmit(true, true, false, true);
        emit CallExecuted(id, 0, address(mock), 0, data);

        vm.prank(admin);
        timelock.execute(address(mock), 0, data, bytes32(0), bytes32(0));
    }

    function test_Execute_RevertNotExecutor() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);

        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);

        vm.warp(block.timestamp + DELAY);

        vm.prank(user);
        vm.expectRevert(); // AccessControlUnauthorizedAccount
        timelock.execute(address(mock), 0, data, bytes32(0), bytes32(0));
    }

    function test_Execute_RevertNotScheduled() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);

        vm.prank(admin);
        vm.expectRevert(); // TimelockUnexpectedOperationState
        timelock.execute(address(mock), 0, data, bytes32(0), bytes32(0));
    }

    function test_Execute_RevertNotReady() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);

        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);

        // Try to execute before delay passes
        vm.warp(block.timestamp + DELAY - 1);

        vm.prank(admin);
        vm.expectRevert(); // TimelockUnexpectedOperationState
        timelock.execute(address(mock), 0, data, bytes32(0), bytes32(0));
    }

    function test_Execute_RevertTxFailed() public {
        // Try to call a function that will revert
        bytes memory data = abi.encodeWithSignature("nonExistentFunction()");

        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);

        vm.warp(block.timestamp + DELAY);

        vm.prank(admin);
        vm.expectRevert(); // FailedCall from Address library
        timelock.execute(address(mock), 0, data, bytes32(0), bytes32(0));
    }

    function test_Execute_MarksAsDone() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);
        bytes32 id = timelock.hashOperation(address(mock), 0, data, bytes32(0), bytes32(0));

        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);

        vm.warp(block.timestamp + DELAY);

        vm.prank(admin);
        timelock.execute(address(mock), 0, data, bytes32(0), bytes32(0));

        assertTrue(timelock.isOperationDone(id));
        assertFalse(timelock.isOperationPending(id));
    }

    // ============ Cancel Tests ============

    function test_Cancel() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);
        bytes32 id = timelock.hashOperation(address(mock), 0, data, bytes32(0), bytes32(0));

        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);

        assertTrue(timelock.isOperationPending(id));

        vm.prank(admin);
        timelock.cancel(id);

        assertFalse(timelock.isOperation(id));
    }

    function test_Cancel_EmitsEvent() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);
        bytes32 id = timelock.hashOperation(address(mock), 0, data, bytes32(0), bytes32(0));

        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);

        vm.expectEmit(true, false, false, false);
        emit Cancelled(id);

        vm.prank(admin);
        timelock.cancel(id);
    }

    function test_Cancel_RevertNotCanceller() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);
        bytes32 id = timelock.hashOperation(address(mock), 0, data, bytes32(0), bytes32(0));
        bytes32 cancellerRole = timelock.CANCELLER_ROLE();

        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, user, cancellerRole
            )
        );
        vm.prank(user);
        timelock.cancel(id);
    }

    function test_Cancel_RevertNotPending() public {
        bytes32 id = keccak256("not scheduled");

        vm.prank(admin);
        vm.expectRevert(); // TimelockUnexpectedOperationState
        timelock.cancel(id);
    }

    // ============ Role Management Tests ============

    function test_GrantProposerRole_ViaSelf() public {
        // Role changes must go through the timelock itself
        bytes memory data =
            abi.encodeWithSelector(timelock.grantRole.selector, timelock.PROPOSER_ROLE(), newAdmin);

        _scheduleAndExecute(address(timelock), 0, data, bytes32(0));

        assertTrue(timelock.hasRole(timelock.PROPOSER_ROLE(), newAdmin));
    }

    function test_GrantProposerRole_RevertDirectCall() public {
        // Direct call should fail since only DEFAULT_ADMIN_ROLE can grant roles,
        // and only the timelock itself has that role
        bytes32 proposerRole = timelock.PROPOSER_ROLE();
        bytes32 defaultAdminRole = timelock.DEFAULT_ADMIN_ROLE();

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, admin, defaultAdminRole
            )
        );
        vm.prank(admin);
        timelock.grantRole(proposerRole, newAdmin);
    }

    // ============ Update Delay Tests ============

    function test_UpdateDelay() public {
        uint256 newDelay = 3 days;

        bytes memory data = abi.encodeWithSelector(timelock.updateDelay.selector, newDelay);

        _scheduleAndExecute(address(timelock), 0, data, bytes32(0));

        assertEq(timelock.getMinDelay(), newDelay);
    }

    function test_UpdateDelay_RevertDirectCall() public {
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockUnauthorizedCaller.selector, admin));
        timelock.updateDelay(3 days);
    }

    // ============ View Function Tests ============

    function test_OperationState_Unset() public view {
        bytes32 id = keccak256("not scheduled");
        assertFalse(timelock.isOperation(id));
        assertFalse(timelock.isOperationPending(id));
        assertFalse(timelock.isOperationReady(id));
        assertFalse(timelock.isOperationDone(id));
    }

    function test_OperationState_Waiting() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);
        bytes32 id = timelock.hashOperation(address(mock), 0, data, bytes32(0), bytes32(0));

        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);

        assertTrue(timelock.isOperation(id));
        assertTrue(timelock.isOperationPending(id));
        assertFalse(timelock.isOperationReady(id));
        assertFalse(timelock.isOperationDone(id));
    }

    function test_OperationState_Ready() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);
        bytes32 id = timelock.hashOperation(address(mock), 0, data, bytes32(0), bytes32(0));

        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);

        vm.warp(block.timestamp + DELAY);

        assertTrue(timelock.isOperation(id));
        assertTrue(timelock.isOperationPending(id));
        assertTrue(timelock.isOperationReady(id));
        assertFalse(timelock.isOperationDone(id));
    }

    function test_OperationState_Done() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);
        bytes32 id = timelock.hashOperation(address(mock), 0, data, bytes32(0), bytes32(0));

        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);

        vm.warp(block.timestamp + DELAY);

        vm.prank(admin);
        timelock.execute(address(mock), 0, data, bytes32(0), bytes32(0));

        assertTrue(timelock.isOperation(id));
        assertFalse(timelock.isOperationPending(id));
        assertFalse(timelock.isOperationReady(id));
        assertTrue(timelock.isOperationDone(id));
    }

    function test_HashOperation() public view {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);

        bytes32 expected = keccak256(abi.encode(address(mock), 0, data, bytes32(0), bytes32(0)));
        bytes32 actual = timelock.hashOperation(address(mock), 0, data, bytes32(0), bytes32(0));

        assertEq(actual, expected);
    }

    // ============ Integration Tests ============

    function test_FullWorkflow_PauseUnpause() public {
        uint256 delay = timelock.getMinDelay();

        // Schedule and execute pause
        bytes memory pauseData = abi.encodeWithSelector(MockOwnable.pause.selector);
        vm.prank(admin);
        timelock.schedule(address(mock), 0, pauseData, bytes32(0), bytes32(0), delay);

        assertFalse(mock.paused());

        skip(delay);

        vm.prank(admin);
        timelock.execute(address(mock), 0, pauseData, bytes32(0), bytes32(0));
        assertTrue(mock.paused());

        // Schedule and execute unpause (different data → different operation id)
        bytes memory unpauseData = abi.encodeWithSelector(MockOwnable.unpause.selector);
        vm.prank(admin);
        timelock.schedule(address(mock), 0, unpauseData, bytes32(0), bytes32(0), delay);

        skip(delay);

        vm.prank(admin);
        timelock.execute(address(mock), 0, unpauseData, bytes32(0), bytes32(0));
        assertFalse(mock.paused());
    }

    function test_FullWorkflow_CancelBeforeExecute() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 999);
        bytes32 id = timelock.hashOperation(address(mock), 0, data, bytes32(0), bytes32(0));

        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);

        // Community notices malicious transaction, admin cancels
        vm.prank(admin);
        timelock.cancel(id);

        // Even after delay, cannot execute
        vm.warp(block.timestamp + DELAY);

        vm.prank(admin);
        vm.expectRevert(); // TimelockUnexpectedOperationState (not Ready)
        timelock.execute(address(mock), 0, data, bytes32(0), bytes32(0));

        // Value unchanged
        assertEq(mock.value(), 0);
    }

    // ============ Batch Execution Tests ============

    function test_ScheduleBatch() public {
        address[] memory targets = new address[](2);
        targets[0] = address(mock);
        targets[1] = address(mock);

        uint256[] memory values = new uint256[](2);
        values[0] = 0;
        values[1] = 0;

        bytes[] memory payloads = new bytes[](2);
        payloads[0] = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);
        payloads[1] = abi.encodeWithSelector(MockOwnable.pause.selector);

        vm.prank(admin);
        timelock.scheduleBatch(targets, values, payloads, bytes32(0), bytes32(0), DELAY);

        vm.warp(block.timestamp + DELAY);

        vm.prank(admin);
        timelock.executeBatch(targets, values, payloads, bytes32(0), bytes32(0));

        assertEq(mock.value(), 42);
        assertTrue(mock.paused());
    }

    // ============ Receive ETH Test ============

    function test_ReceiveETH() public {
        vm.deal(admin, 1 ether);

        vm.prank(admin);
        (bool success,) = address(timelock).call{value: 1 ether}("");

        assertTrue(success);
        assertEq(address(timelock).balance, 1 ether);
    }
}

// --- Boundary Tests ---

contract TimelockBoundaryTests is Test {
    TimelockController public timelock;
    MockOwnable public mock;

    address public admin = makeAddr("admin");
    uint256 constant DELAY = 2 days;

    function setUp() public {
        address[] memory proposers = new address[](1);
        proposers[0] = admin;
        address[] memory executors = new address[](1);
        executors[0] = admin;

        timelock = new TimelockController(DELAY, proposers, executors, address(0));
        mock = new MockOwnable();
        mock.transferOwnership(address(timelock));
    }

    // ============ Helpers ============

    function _scheduleSetValue(uint256 val, bytes32 salt) internal returns (bytes32 id, bytes memory data) {
        data = abi.encodeWithSelector(MockOwnable.setValue.selector, val);
        id = timelock.hashOperation(address(mock), 0, data, bytes32(0), salt);
        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), salt, DELAY);
    }

    // ============ Test 1: Execute exactly at ready time ============

    function test_ExecuteExactlyAtReadyTime() public {
        (bytes32 id, bytes memory data) = _scheduleSetValue(42, bytes32(0));

        uint256 readyTime = timelock.getTimestamp(id);
        vm.warp(readyTime);

        vm.prank(admin);
        timelock.execute(address(mock), 0, data, bytes32(0), bytes32(0));

        assertEq(mock.value(), 42, "Value should be 42 after execution at exact ready time");
    }

    // ============ Test 2: Execute one second early ============

    function test_ExecuteOneSecondEarly() public {
        (bytes32 id, bytes memory data) = _scheduleSetValue(42, bytes32(0));

        uint256 readyTime = timelock.getTimestamp(id);
        vm.warp(readyTime - 1);

        vm.prank(admin);
        vm.expectRevert(); // TimelockUnexpectedOperationState - not Ready yet
        timelock.execute(address(mock), 0, data, bytes32(0), bytes32(0));
    }

    // ============ Test 3: updateDelay affects future schedules only ============

    function test_UpdateDelayAffectsFutureOnly() public {
        // Step 1: Schedule op1 (setValue(111)) with current 2-day delay
        (, bytes memory data1) = _scheduleSetValue(111, bytes32(0));

        // Step 2: Schedule updateDelay(3 days) through the timelock
        bytes memory updateDelayData = abi.encodeWithSelector(timelock.updateDelay.selector, 3 days);
        vm.prank(admin);
        timelock.schedule(address(timelock), 0, updateDelayData, bytes32(0), bytes32(0), DELAY);

        // Step 3: Warp to execute updateDelay
        vm.warp(block.timestamp + DELAY);
        vm.prank(admin);
        timelock.execute(address(timelock), 0, updateDelayData, bytes32(0), bytes32(0));
        assertEq(timelock.getMinDelay(), 3 days, "Delay should now be 3 days");

        // Step 4: Execute op1 at its original ready time (still valid)
        vm.prank(admin);
        timelock.execute(address(mock), 0, data1, bytes32(0), bytes32(0));
        assertEq(mock.value(), 111, "op1 should execute at its original time despite delay change");

        // Step 5: Schedule op2 (setValue(222)) — must use new 3-day delay
        bytes memory data2 = abi.encodeWithSelector(MockOwnable.setValue.selector, 222);

        vm.prank(admin);
        vm.expectRevert(); // TimelockInsufficientDelay if we try old delay
        timelock.schedule(address(mock), 0, data2, bytes32(0), bytes32(0), DELAY);

        // Schedule with new delay
        vm.prank(admin);
        timelock.schedule(address(mock), 0, data2, bytes32(0), bytes32(0), 3 days);

        // Execute op2 at proper time
        vm.warp(block.timestamp + 3 days);
        vm.prank(admin);
        timelock.execute(address(mock), 0, data2, bytes32(0), bytes32(0));
        assertEq(mock.value(), 222, "op2 should execute with the new 3-day delay");
    }

    // ============ Test 4: Duplicate operations need different salts ============

    function test_DuplicateOperationsNeedDifferentSalts() public {
        bytes memory data = abi.encodeWithSelector(MockOwnable.setValue.selector, 42);

        // First schedule succeeds
        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);

        // Same operation without salt → reverts (already scheduled)
        vm.prank(admin);
        vm.expectRevert();
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32(0), DELAY);

        // Same operation with different salt → succeeds
        vm.prank(admin);
        timelock.schedule(address(mock), 0, data, bytes32(0), bytes32("second"), DELAY);
    }

    // ============ Test 5: Predecessor dependencies ============

    function test_PredecessorDependency() public {
        bytes memory data1 = abi.encodeWithSelector(MockOwnable.setValue.selector, 1);
        bytes memory data2 = abi.encodeWithSelector(MockOwnable.setValue.selector, 2);

        bytes32 id1 = timelock.hashOperation(address(mock), 0, data1, bytes32(0), bytes32(0));

        // Schedule op1
        vm.prank(admin);
        timelock.schedule(address(mock), 0, data1, bytes32(0), bytes32(0), DELAY);

        // Schedule op2 with op1 as predecessor
        vm.prank(admin);
        timelock.schedule(address(mock), 0, data2, id1, bytes32(0), DELAY);

        vm.warp(block.timestamp + DELAY);

        // Try to execute op2 before op1 → reverts
        vm.prank(admin);
        vm.expectRevert(); // TimelockUnexecutedPredecessor
        timelock.execute(address(mock), 0, data2, id1, bytes32(0));

        // Execute op1 first
        vm.prank(admin);
        timelock.execute(address(mock), 0, data1, bytes32(0), bytes32(0));

        // Now op2 succeeds
        vm.prank(admin);
        timelock.execute(address(mock), 0, data2, id1, bytes32(0));

        assertEq(mock.value(), 2);
    }
}
