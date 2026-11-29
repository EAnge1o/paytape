// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {AgentRegistry} from "../src/AgentRegistry.sol";

contract AgentRegistryTest is Test {
    AgentRegistry internal agents;

    function setUp() public {
        agents = new AgentRegistry();
    }

    function test_Register_HappyPath() public {
        address a = makeAddr("agent");
        vm.prank(a);
        agents.registerAgent("shopping-agent", "https://agent.example/mcp");
        (string memory name, string memory endpoint, uint64 registeredAt, , bool active) = agents.getAgent(a);
        assertEq(name, "shopping-agent");
        assertEq(endpoint, "https://agent.example/mcp");
        assertEq(registeredAt, uint64(block.timestamp));
        assertTrue(active);
        assertTrue(agents.isRegistered(a));
        assertEq(agents.agentCount(), 1);
    }

    function test_Register_RevertEmptyName() public {
        vm.expectRevert(abi.encodeWithSelector(AgentRegistry.InvalidParameter.selector, "name is empty"));
        agents.registerAgent("", "");
    }

    function test_Register_RevertNameTooLong() public {
        vm.expectRevert(abi.encodeWithSelector(AgentRegistry.InvalidParameter.selector, "name too long"));
        agents.registerAgent(string(new bytes(65)), "");
    }

    function test_Register_RevertEndpointTooLong() public {
        vm.expectRevert(abi.encodeWithSelector(AgentRegistry.InvalidParameter.selector, "endpoint too long"));
        agents.registerAgent("agent", string(new bytes(257)));
    }

    function test_Update_ExistingAgent() public {
        address a = makeAddr("agent");
        vm.prank(a);
        agents.registerAgent("v1", "https://v1.test");
        uint64 first = uint64(block.timestamp);
        vm.warp(block.timestamp + 10);
        vm.prank(a);
        agents.registerAgent("v2", "https://v2.test"); // re-register = update

        (string memory name, string memory endpoint, uint64 registeredAt, uint64 updatedAt, ) = agents.getAgent(a);
        // Copy the timestamps through a memory array before asserting: solc
        // 0.8.28 via_ir+optimizer miscompiles sequential comparisons of
        // tuple-destructured uint64 locals (legacy pipeline is unaffected).
        uint256[2] memory stamps;
        stamps[0] = registeredAt;
        stamps[1] = updatedAt;
        assertTrue(_eq(name, "v2"), "name");
        assertTrue(_eq(endpoint, "https://v2.test"), "endpoint");
        assertEq(stamps[0], uint256(first), "registeredAt");
        assertEq(stamps[1], uint256(block.timestamp), "updatedAt");
        assertEq(agents.agentCount(), 1); // not double counted
    }

    function _eq(string memory a, string memory b) internal pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }

    function test_SetActive() public {
        address a = makeAddr("agent");
        vm.prank(a);
        agents.registerAgent("agent", "");
        vm.prank(a);
        agents.setActive(false);
        assertFalse(agents.isRegistered(a));
        vm.prank(a);
        agents.setActive(true);
        assertTrue(agents.isRegistered(a));
    }

    function test_SetActive_RevertUnregistered() public {
        vm.expectRevert(abi.encodeWithSelector(AgentRegistry.InvalidParameter.selector, "not registered"));
        agents.setActive(false);
    }

    function test_ListAgents_Paging() public {
        for (uint256 i = 0; i < 5; i++) {
            vm.prank(makeAddr(string.concat("a", vm.toString(i))));
            agents.registerAgent("agent", "");
        }
        (address[] memory owners1, AgentRegistry.Agent[] memory ags1) = agents.listAgents(0, 2);
        assertEq(owners1.length, 2);
        assertEq(ags1.length, 2);
        (address[] memory owners2, ) = agents.listAgents(2, 2);
        assertEq(owners2.length, 2);
        (address[] memory owners3, ) = agents.listAgents(4, 2);
        assertEq(owners3.length, 1);
        (address[] memory owners4, ) = agents.listAgents(10, 2);
        assertEq(owners4.length, 0);
    }
}
