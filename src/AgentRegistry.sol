// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title AgentRegistry
/// @notice Lightweight on-chain identity for autonomous agents, in the spirit
///         of ERC-8004 (trustless agent identity). An agent is a control
///         address (the EIP-3009 signer) plus a human-readable name and an
///         optional service endpoint (e.g. an MCP or HTTP URL). Registration
///         is voluntary; the escrow works for anonymous agents too, but
///         registered agents make the reputation layer meaningful.
contract AgentRegistry {
    error InvalidParameter(string reason);

    struct Agent {
        string name;
        string endpoint;
        uint64 registeredAt;
        uint64 updatedAt;
        bool active;
    }

    mapping(address => Agent) internal _agents;
    address[] internal _allOwners;

    event AgentRegistered(address indexed owner, string name, string endpoint);
    event AgentUpdated(address indexed owner, string name, string endpoint);
    event AgentActiveChanged(address indexed owner, bool active);

    /// @notice Registers `msg.sender` as an agent. Re-registering updates in place.
    function registerAgent(string calldata name, string calldata endpoint) external {
        if (bytes(name).length == 0) revert InvalidParameter("name is empty");
        if (bytes(name).length > 64) revert InvalidParameter("name too long");
        if (bytes(endpoint).length > 256) revert InvalidParameter("endpoint too long");

        Agent storage a = _agents[msg.sender];
        if (a.registeredAt == 0) {
            a.registeredAt = uint64(block.timestamp);
            _allOwners.push(msg.sender);
            emit AgentRegistered(msg.sender, name, endpoint);
        } else {
            emit AgentUpdated(msg.sender, name, endpoint);
        }
        a.name = name;
        a.endpoint = endpoint;
        a.updatedAt = uint64(block.timestamp);
        a.active = true;
    }

    function setActive(bool active) external {
        Agent storage a = _agents[msg.sender];
        if (a.registeredAt == 0) revert InvalidParameter("not registered");
        a.active = active;
        emit AgentActiveChanged(msg.sender, active);
    }

    /// @notice Flattened getter (avoids struct-copy ABI pitfalls with mixed
    ///         dynamic/static fields; friendly to tooling and clients too).
    function getAgent(address owner_)
        external
        view
        returns (string memory name, string memory endpoint, uint64 registeredAt, uint64 updatedAt, bool active)
    {
        Agent storage a = _agents[owner_];
        return (a.name, a.endpoint, a.registeredAt, a.updatedAt, a.active);
    }

    function isRegistered(address owner_) external view returns (bool) {
        return _agents[owner_].registeredAt != 0 && _agents[owner_].active;
    }

    /// @notice Total number of registrations ever.
    function agentCount() external view returns (uint256) {
        return _allOwners.length;
    }

    /// @notice Paged listing of registered agents.
    function listAgents(uint256 offset, uint256 limit)
        external
        view
        returns (address[] memory owners, Agent[] memory agents)
    {
        uint256 n = _allOwners.length;
        if (offset >= n) return (new address[](0), new Agent[](0));
        uint256 end = offset + limit;
        if (end > n) end = n;
        uint256 count = end - offset;
        owners = new address[](count);
        agents = new Agent[](count);
        for (uint256 i = 0; i < count; i++) {
            owners[i] = _allOwners[offset + i];
            agents[i] = _agents[_allOwners[offset + i]];
        }
    }
}
