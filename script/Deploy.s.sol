// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {AgentRegistry} from "../src/AgentRegistry.sol";
import {ReceiptRegistry} from "../src/ReceiptRegistry.sol";
import {SettlementEscrow} from "../src/SettlementEscrow.sol";
import {MockUSDC} from "../test/MockUSDC.sol";

/// @notice Deploys the full paytape stack.
///
///   forge script script/Deploy.s.sol --broadcast
///
/// Environment (via .env or exported):
///   PRIVATE_KEY       Deployer key (never commit).
///   ASSET             EIP-3009 token address. Empty on a local/anvil run
///                     deploys MockUSDC instead. On Base Sepolia main use the
///                     native USDC: 0x036CbD53842c5426634e7929541eC2318f3dCF7e
///   DISPUTE_WINDOW    Seconds a settlement stays disputable (default 3600).
contract Deploy is Script {
    function run() external returns (AgentRegistry agents, ReceiptRegistry receipts, SettlementEscrow escrow) {
        uint64 window = uint64(vm.envOr("DISPUTE_WINDOW", uint256(3600)));

        vm.startBroadcast();

        address asset = vm.envOr("ASSET", address(0));
        if (asset == address(0)) {
            asset = address(new MockUSDC());
        }

        // The escrow claims registry authority from its constructor, so we can
        // predict its address before deploying either contract.
        address escrowFuture = computeCreateAddress(msg.sender, vm.getNonce(msg.sender) + 1);

        agents = new AgentRegistry();
        receipts = new ReceiptRegistry(escrowFuture);
        escrow = new SettlementEscrow(asset, address(receipts), window);
        require(address(escrow) == escrowFuture, "address prediction failed");

        vm.stopBroadcast();

        console2.log("paytape deployed");
        console2.log("  asset           :", asset);
        console2.log("  AgentRegistry   :", address(agents));
        console2.log("  ReceiptRegistry :", address(receipts));
        console2.log("  SettlementEscrow:", address(escrow));
        console2.log("  dispute window  :", window, "seconds");
    }
}
