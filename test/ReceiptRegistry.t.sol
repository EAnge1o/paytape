// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ReceiptRegistry} from "../src/ReceiptRegistry.sol";

/// @notice Unit tests for the receipt ledger + soulbound receipt token.
contract ReceiptRegistryTest is Test {
    ReceiptRegistry internal receipts;
    address internal authority; // the test contract itself claims authority
    address internal payer = makeAddr("payer");
    address internal payee = makeAddr("payee");
    address internal stranger = makeAddr("stranger");

    address internal constant USDC = address(0x036CbD53842c5426634e7929541eC2318f3dCF7e);

    function setUp() public {
        authority = address(this);
        receipts = new ReceiptRegistry(address(this));
        receipts.claimAuthority();
    }

    function _record() internal returns (bytes32 receiptId) {
        receiptId = keccak256(abi.encode(payer, bytes32(uint256(1)), block.chainid));
        vm.prank(authority);
        receipts.recordReceipt(
            payer, payee, USDC, 10e6, bytes32(uint256(0xAB)), "https://api.test/x", bytes32(uint256(1))
        );
    }

    function _recordFrom(address from) internal returns (bytes32 receiptId) {
        receiptId = keccak256(abi.encode(from, bytes32(uint256(1)), block.chainid));
        vm.prank(authority);
        receipts.recordReceipt(
            from, payee, USDC, 10e6, bytes32(uint256(0xAB)), "https://api.test/x", bytes32(uint256(1))
        );
    }

    // ------------------------------------------------------------------
    // Recording
    // ------------------------------------------------------------------

    function test_Record_OnlyAuthority() public {
        vm.prank(stranger);
        vm.expectRevert(ReceiptRegistry.OnlyAuthority.selector);
        receipts.recordReceipt(payer, payee, USDC, 1, bytes32(uint256(1)), "u", bytes32(uint256(1)));
    }

    function test_Record_HappyPath() public {
        bytes32 id = _record();
        ReceiptRegistry.Receipt memory rec = receipts.getReceipt(id);
        assertEq(rec.payer, payer);
        assertEq(rec.payee, payee);
        assertEq(rec.asset, USDC);
        assertEq(rec.amount, 10e6);
        assertEq(rec.resourceHash, bytes32(uint256(0xAB)));
        assertEq(rec.paymentNonce, bytes32(uint256(1)));
        assertEq(uint8(rec.status), uint8(ReceiptRegistry.Status.Settled));
    }

    function test_Record_RevertPayerEqualsPayee() public {
        vm.prank(authority);
        vm.expectRevert(abi.encodeWithSelector(ReceiptRegistry.InvalidParameter.selector, "payer equals payee"));
        receipts.recordReceipt(payer, payer, USDC, 1, bytes32(uint256(1)), "u", bytes32(uint256(1)));
    }

    function test_Record_RevertZeroAmount() public {
        vm.prank(authority);
        vm.expectRevert(abi.encodeWithSelector(ReceiptRegistry.InvalidParameter.selector, "amount is zero"));
        receipts.recordReceipt(payer, payee, USDC, 0, bytes32(uint256(1)), "u", bytes32(uint256(1)));
    }

    function test_Record_RevertDuplicateNonce() public {
        _record();
        vm.prank(authority);
        vm.expectRevert(abi.encodeWithSelector(ReceiptRegistry.InvalidParameter.selector, "receipt exists"));
        receipts.recordReceipt(payer, payee, USDC, 1, bytes32(uint256(1)), "u", bytes32(uint256(1)));
    }

    // ------------------------------------------------------------------
    // Soulbound behavior
    // ------------------------------------------------------------------

    function test_SBT_MintedToPayer() public {
        _record();
        bytes32 id = keccak256(abi.encode(payer, bytes32(uint256(1)), block.chainid));
        assertEq(receipts.ownerOf(uint256(id)), payer);
        assertEq(receipts.balanceOf(payer), 1);
        assertEq(receipts.totalSupply(), 1);
    }

    function test_SBT_TransferAlwaysReverts() public {
        _record();
        bytes32 id = keccak256(abi.encode(payer, bytes32(uint256(1)), block.chainid));
        vm.prank(payer);
        vm.expectRevert(ReceiptRegistry.Soulbound.selector);
        receipts.transferFrom(payer, stranger, uint256(id));
        vm.prank(payer);
        vm.expectRevert(ReceiptRegistry.Soulbound.selector);
        receipts.safeTransferFrom(payer, stranger, uint256(id));
        vm.prank(payer);
        vm.expectRevert(ReceiptRegistry.Soulbound.selector);
        receipts.safeTransferFrom(payer, stranger, uint256(id), "0x");
        vm.prank(payer);
        vm.expectRevert(ReceiptRegistry.Soulbound.selector);
        receipts.approve(stranger, uint256(id));
        vm.prank(payer);
        vm.expectRevert(ReceiptRegistry.Soulbound.selector);
        receipts.setApprovalForAll(stranger, true);
    }

    function test_SBT_OwnerOfUnknownReverts() public {
        vm.expectRevert(abi.encodeWithSelector(ReceiptRegistry.UnknownReceipt.selector, bytes32(uint256(5))));
        receipts.ownerOf(5);
    }

    function test_SBT_SupportsInterfaces() public {
        assertTrue(receipts.supportsInterface(0x01ffc9a7)); // ERC-165
        assertTrue(receipts.supportsInterface(0x80ac58cd)); // ERC-721
        assertTrue(receipts.supportsInterface(0x5b5e139f)); // ERC-721 metadata
        assertFalse(receipts.supportsInterface(0xffffffff));
    }

    function test_SBT_TokenURIDataURI() public {
        _record();
        bytes32 id = keccak256(abi.encode(payer, bytes32(uint256(1)), block.chainid));
        string memory uri = receipts.tokenURI(uint256(id));
        assertTrue(bytes(uri).length > 40, "uri too short");
        // data:application/json;base64, prefix
        assertTrue(_startsWith(uri, "data:application/json;base64,"), "not a data URI");
    }

    function _startsWith(string memory s, string memory p) internal pure returns (bool) {
        bytes memory sb = bytes(s);
        bytes memory pb = bytes(p);
        if (sb.length < pb.length) return false;
        for (uint256 i = 0; i < pb.length; i++) {
            if (sb[i] != pb[i]) return false;
        }
        return true;
    }

    // ------------------------------------------------------------------
    // Lifecycle transitions
    // ------------------------------------------------------------------

    function test_Transitions_HappyPath() public {
        bytes32 id = _record();
        vm.prank(authority);
        receipts.markDisputed(id, "reason");
        assertEq(uint8(receipts.statusOf(id)), uint8(ReceiptRegistry.Status.Disputed));
        vm.prank(authority);
        receipts.markReleased(id);
        assertEq(uint8(receipts.statusOf(id)), uint8(ReceiptRegistry.Status.Released));
    }

    function test_Transitions_RevertInvalidJump() public {
        bytes32 id = _record();
        vm.prank(authority);
        vm.expectRevert(
            abi.encodeWithSelector(
                ReceiptRegistry.InvalidTransition.selector, uint8(ReceiptRegistry.Status.Settled), uint8(ReceiptRegistry.Status.Refunded)
            )
        );
        receipts.markRefunded(id); // Settled -> Refunded is illegal (must dispute first)
    }

    function test_Transitions_RevertUnknownReceipt() public {
        vm.prank(authority);
        vm.expectRevert(abi.encodeWithSelector(ReceiptRegistry.UnknownReceipt.selector, bytes32(uint256(7))));
        receipts.markClaimed(bytes32(uint256(7)));
    }

    // ------------------------------------------------------------------
    // Reputation
    // ------------------------------------------------------------------

    function test_Reputation_CountersAndScore() public {
        bytes32 id = _record();
        vm.prank(authority);
        receipts.markDisputed(id, "reason");
        vm.prank(authority);
        receipts.markRefunded(id);

        (, uint256 claimed, uint256 disputed, uint256 refunded) = receipts.rep(payee);
        assertEq(claimed, 0);
        assertEq(disputed, 0);
        assertEq(refunded, 1);
        (uint256 settledPayer, , , ) = receipts.rep(payer);
        assertEq(settledPayer, 1);

        (int256 score, ) = receipts.reputationOf(payee);
        // 1 settled (+2) + 0 claimed - 0 disputed - 1 refunded (-3)
        assertEq(score, int256(-1));
    }

    function test_Reputation_UnknownAccountIsZero() public {
        (int256 score, ReceiptRegistry.Rep memory r) = receipts.reputationOf(stranger);
        assertEq(score, int256(0));
        assertEq(r.settled, 0);
    }

    // ------------------------------------------------------------------
    // Indexes
    // ------------------------------------------------------------------

    function test_Indexes_PaidAndReceived() public {
        bytes32 id = _record();
        bytes32[] memory paid = receipts.receiptsPaid(payer);
        bytes32[] memory received = receipts.receiptsReceived(payee);
        assertEq(paid.length, 1);
        assertEq(received.length, 1);
        assertEq(paid[0], id);
        assertEq(received[0], id);
    }
}
