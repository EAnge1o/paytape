// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {AgentRegistry} from "../src/AgentRegistry.sol";
import {ReceiptRegistry} from "../src/ReceiptRegistry.sol";
import {SettlementEscrow} from "../src/SettlementEscrow.sol";
import {IEIP3009} from "../src/IEIP3009.sol";
import {MockUSDC} from "./MockUSDC.sol";

/// @notice Unit tests for the paytape settlement core.
contract SettlementEscrowTest is Test {
    MockUSDC internal usdc;
    AgentRegistry internal agents;
    ReceiptRegistry internal receipts;
    SettlementEscrow internal escrow;

    uint256 internal constant PAYER_KEY = 0xA11CE;
    uint256 internal constant OTHER_KEY = 0xB0B;
    address internal payer = vm.addr(PAYER_KEY);
    address internal payee = makeAddr("payee");
    address internal arbiter = makeAddr("arbiter");
    address internal stranger = makeAddr("stranger");

    uint64 internal constant WINDOW = 1 hours;
    uint256 internal constant AMOUNT = 10e6; // 10 USDC (6 decimals)
    uint256 internal constant START = 1_730_000_000;

    function setUp() public {
        vm.warp(START);
        usdc = new MockUSDC();
        agents = new AgentRegistry();

        // ReceiptRegistry and SettlementEscrow reference each other; the
        // escrow claims registry authority from its constructor, so predict
        // its CREATE1 address one nonce ahead of the registry deployment.
        address escrowFuture = computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        receipts = new ReceiptRegistry(escrowFuture);
        escrow = new SettlementEscrow(address(usdc), address(receipts), WINDOW);
        assertEq(address(escrow), escrowFuture, "escrow address prediction");
        escrow.setArbiter(arbiter);

        usdc.mint(payer, 1_000e6);
    }

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------

    function _buildAuth(uint256 amount, bytes32 nonce)
        internal
        view
        returns (IEIP3009.TransferWithAuthorization memory auth)
    {
        auth = IEIP3009.TransferWithAuthorization({
            from: payer,
            to: address(escrow),
            value: amount,
            validAfter: block.timestamp - 1,
            validBefore: block.timestamp + 10 minutes,
            nonce: nonce
        });
    }

    function _sign(IEIP3009.TransferWithAuthorization memory auth, uint256 key)
        internal
        view
        returns (SettlementEscrow.Sig memory)
    {
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                usdc.DOMAIN_SEPARATOR(),
                keccak256(
                    abi.encode(
                        usdc.TRANSFER_WITH_AUTHORIZATION_TYPEHASH(),
                        auth.from,
                        auth.to,
                        auth.value,
                        auth.validAfter,
                        auth.validBefore,
                        auth.nonce
                    )
                )
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return SettlementEscrow.Sig(v, r, s);
    }

    function _settle(uint256 amount, bytes32 nonce) internal returns (bytes32 receiptId) {
        IEIP3009.TransferWithAuthorization memory auth = _buildAuth(amount, nonce);
        receiptId =
            escrow.settle(auth, _sign(auth, PAYER_KEY), payee, "https://api.example.test/data", bytes32(uint256(0x1234)));
    }

    // ------------------------------------------------------------------
    // Settle — happy paths
    // ------------------------------------------------------------------

    function test_Settle_HappyPath() public {
        bytes32 receiptId = _settle(AMOUNT, bytes32(uint256(1)));

        // Funds moved to escrow and locked.
        assertEq(usdc.balanceOf(address(escrow)), AMOUNT);
        assertEq(escrow.lockedAmount(), AMOUNT);

        // Receipt recorded with correct fields and minted to the payer.
        ReceiptRegistry.Receipt memory rec = receipts.getReceipt(receiptId);
        assertEq(rec.payer, payer);
        assertEq(rec.payee, payee);
        assertEq(rec.amount, AMOUNT);
        assertEq(uint8(rec.status), uint8(ReceiptRegistry.Status.Settled));

        assertEq(receipts.ownerOf(uint256(receiptId)), payer);
        assertEq(receipts.balanceOf(payer), 1);
        assertEq(receipts.totalSupply(), 1);

        // Deal mirrors the receipt and the dispute deadline is now + window.
        (address dp, address dpy, uint256 damount,, uint64 deadline,) = escrow.dealOf(receiptId);
        assertEq(dp, payer);
        assertEq(dpy, payee);
        assertEq(damount, AMOUNT);
        assertEq(deadline, uint64(block.timestamp) + WINDOW);
    }

    function test_Settle_ReceiptIdIsDeterministic() public {
        bytes32 nonce = bytes32(uint256(42));
        bytes32 expected = keccak256(abi.encode(payer, nonce, block.chainid));
        assertEq(_settle(AMOUNT, nonce), expected);
        assertEq(escrow.receiptIdOf(payer, nonce), expected);
    }

    function test_Settle_Permissionless_AnyoneCanBroadcast() public {
        IEIP3009.TransferWithAuthorization memory auth = _buildAuth(AMOUNT, bytes32(uint256(2)));
        SettlementEscrow.Sig memory sig = _sign(auth, PAYER_KEY);
        vm.prank(stranger); // neither payer nor facilitator
        escrow.settle(auth, sig, payee, "https://x.test", bytes32(uint256(1)));
        assertEq(usdc.balanceOf(address(escrow)), AMOUNT);
    }

    function test_Settle_Conservation_AcrossManySettlements() public {
        uint256 total;
        for (uint256 i = 0; i < 10; i++) {
            uint256 amount = (i + 1) * 1e6;
            _settle(amount, bytes32(uint256(i)));
            total += amount;
        }
        assertEq(usdc.balanceOf(address(escrow)), total);
        assertEq(escrow.lockedAmount(), total);
    }

    // ------------------------------------------------------------------
    // Settle — failure modes
    // ------------------------------------------------------------------

    function test_Settle_RevertWrongDestination() public {
        IEIP3009.TransferWithAuthorization memory auth = _buildAuth(AMOUNT, bytes32(uint256(3)));
        auth.to = payee; // vanilla x402-style direct payment is not accepted here
        SettlementEscrow.Sig memory sig = _sign(auth, PAYER_KEY);
        vm.expectRevert(abi.encodeWithSelector(SettlementEscrow.WrongDestination.selector, address(escrow)));
        escrow.settle(auth, sig, payee, "https://x.test", bytes32(uint256(1)));
    }

    function test_Settle_RevertExpired() public {
        IEIP3009.TransferWithAuthorization memory auth = _buildAuth(AMOUNT, bytes32(uint256(4)));
        SettlementEscrow.Sig memory sig = _sign(auth, PAYER_KEY);
        vm.warp(auth.validBefore + 1);
        vm.expectRevert(abi.encodeWithSelector(SettlementEscrow.AuthorizationExpired.selector, auth.validBefore));
        escrow.settle(auth, sig, payee, "https://x.test", bytes32(uint256(1)));
    }

    function test_Settle_RevertNotYetValid() public {
        IEIP3009.TransferWithAuthorization memory auth = _buildAuth(AMOUNT, bytes32(uint256(5)));
        auth.validAfter = block.timestamp + 1 hours;
        auth.validBefore = block.timestamp + 2 hours;
        SettlementEscrow.Sig memory sig = _sign(auth, PAYER_KEY);
        vm.expectRevert(abi.encodeWithSelector(SettlementEscrow.AuthorizationNotYetValid.selector, auth.validAfter));
        escrow.settle(auth, sig, payee, "https://x.test", bytes32(uint256(1)));
    }

    function test_Settle_RevertBadSignature() public {
        IEIP3009.TransferWithAuthorization memory auth = _buildAuth(AMOUNT, bytes32(uint256(6)));
        SettlementEscrow.Sig memory sig = _sign(auth, OTHER_KEY); // signed by someone else
        vm.expectRevert(bytes("invalid signature"));
        escrow.settle(auth, sig, payee, "https://x.test", bytes32(uint256(1)));
    }

    function test_Settle_RevertTamperedAmount() public {
        // A malicious facilitator inflates the value after the payer signed.
        IEIP3009.TransferWithAuthorization memory auth = _buildAuth(AMOUNT, bytes32(uint256(7)));
        SettlementEscrow.Sig memory sig = _sign(auth, PAYER_KEY);
        auth.value = AMOUNT * 2;
        vm.expectRevert(bytes("invalid signature"));
        escrow.settle(auth, sig, payee, "https://x.test", bytes32(uint256(1)));
    }

    function test_Settle_RevertReplaySameNonce() public {
        bytes32 nonce = bytes32(uint256(8));
        IEIP3009.TransferWithAuthorization memory auth = _buildAuth(AMOUNT, nonce);
        SettlementEscrow.Sig memory sig = _sign(auth, PAYER_KEY);
        escrow.settle(auth, sig, payee, "https://x.test", bytes32(uint256(1)));
        // Replay the exact same authorization — the token must refuse it.
        vm.expectRevert(bytes("auth already used"));
        escrow.settle(auth, sig, payee, "https://x.test", bytes32(uint256(1)));
    }

    function test_Settle_RevertZeroAmount() public {
        IEIP3009.TransferWithAuthorization memory auth = _buildAuth(0, bytes32(uint256(9)));
        SettlementEscrow.Sig memory sig = _sign(auth, PAYER_KEY);
        vm.expectRevert(abi.encodeWithSelector(ReceiptRegistry.InvalidParameter.selector, "amount is zero"));
        escrow.settle(auth, sig, payee, "https://x.test", bytes32(uint256(1)));
    }

    function test_Settle_RevertInsufficientBalance() public {
        address broke = vm.addr(0xC0DE);
        IEIP3009.TransferWithAuthorization memory auth = _buildAuth(AMOUNT, bytes32(uint256(10)));
        auth.from = broke;
        SettlementEscrow.Sig memory sig = _sign(auth, 0xC0DE);
        vm.expectRevert(bytes("insufficient balance"));
        escrow.settle(auth, sig, payee, "https://x.test", bytes32(uint256(1)));
    }

    function test_Settle_RevertPayerEqualsPayee() public {
        IEIP3009.TransferWithAuthorization memory auth = _buildAuth(AMOUNT, bytes32(uint256(11)));
        SettlementEscrow.Sig memory sig = _sign(auth, PAYER_KEY);
        vm.expectRevert(abi.encodeWithSelector(ReceiptRegistry.InvalidParameter.selector, "payer equals payee"));
        escrow.settle(auth, sig, payer, "https://x.test", bytes32(uint256(1)));
    }

    // ------------------------------------------------------------------
    // Claim
    // ------------------------------------------------------------------

    function test_Claim_HappyPath() public {
        bytes32 receiptId = _settle(AMOUNT, bytes32(uint256(20)));
        vm.warp(block.timestamp + WINDOW);
        vm.prank(payee);
        escrow.claim(receiptId);

        assertEq(usdc.balanceOf(payee), AMOUNT);
        assertEq(usdc.balanceOf(address(escrow)), 0);
        assertEq(escrow.lockedAmount(), 0);
        assertEq(uint8(receipts.statusOf(receiptId)), uint8(ReceiptRegistry.Status.Claimed));

        (, uint256 claimed, , ) = receipts.rep(payee);
        assertEq(claimed, 1);
    }

    function test_Claim_RevertBeforeWindow() public {
        bytes32 receiptId = _settle(AMOUNT, bytes32(uint256(21)));
        vm.warp(block.timestamp + WINDOW - 1);
        vm.prank(payee);
        vm.expectRevert(
            abi.encodeWithSelector(SettlementEscrow.DisputeWindowOpen.selector, uint64(block.timestamp) + 1)
        );
        escrow.claim(receiptId);
    }

    function test_Claim_RevertNotPayee() public {
        bytes32 receiptId = _settle(AMOUNT, bytes32(uint256(22)));
        vm.warp(block.timestamp + WINDOW);
        vm.prank(stranger);
        vm.expectRevert(SettlementEscrow.NotPayee.selector);
        escrow.claim(receiptId);
    }

    function test_Claim_RevertUnknownReceipt() public {
        vm.prank(payee);
        vm.expectRevert(abi.encodeWithSelector(SettlementEscrow.UnknownReceipt.selector, bytes32(uint256(999))));
        escrow.claim(bytes32(uint256(999)));
    }

    function test_Claim_RevertAfterDispute() public {
        bytes32 receiptId = _settle(AMOUNT, bytes32(uint256(23)));
        vm.prank(payer);
        escrow.dispute(receiptId, "wrong data");
        vm.warp(block.timestamp + WINDOW);
        vm.prank(payee);
        vm.expectRevert(SettlementEscrow.WrongStatus.selector);
        escrow.claim(receiptId);
    }

    // ------------------------------------------------------------------
    // Dispute
    // ------------------------------------------------------------------

    function test_Dispute_HappyPath() public {
        bytes32 receiptId = _settle(AMOUNT, bytes32(uint256(30)));
        vm.prank(payer);
        escrow.dispute(receiptId, "returned garbage instead of the dataset");

        assertEq(uint8(receipts.statusOf(receiptId)), uint8(ReceiptRegistry.Status.Disputed));
        // Funds stay frozen in escrow.
        assertEq(escrow.lockedAmount(), AMOUNT);
        assertEq(usdc.balanceOf(address(escrow)), AMOUNT);
        (, , uint256 disputed, ) = receipts.rep(payer);
        assertEq(disputed, 1);
    }

    function test_Dispute_RevertNotPayer() public {
        bytes32 receiptId = _settle(AMOUNT, bytes32(uint256(31)));
        vm.prank(stranger);
        vm.expectRevert(SettlementEscrow.NotPayer.selector);
        escrow.dispute(receiptId, "reason");
    }

    function test_Dispute_RevertAfterWindow() public {
        bytes32 receiptId = _settle(AMOUNT, bytes32(uint256(32)));
        vm.warp(block.timestamp + WINDOW);
        vm.prank(payer);
        vm.expectRevert(
            abi.encodeWithSelector(SettlementEscrow.DisputeWindowClosed.selector, uint64(block.timestamp))
        );
        escrow.dispute(receiptId, "late");
    }

    function test_Dispute_RevertEmptyReason() public {
        bytes32 receiptId = _settle(AMOUNT, bytes32(uint256(33)));
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(SettlementEscrow.InvalidParameter.selector, "reason is empty"));
        escrow.dispute(receiptId, "");
    }

    function test_Dispute_RevertAlreadyDisputed() public {
        bytes32 receiptId = _settle(AMOUNT, bytes32(uint256(34)));
        vm.prank(payer);
        escrow.dispute(receiptId, "first");
        vm.prank(payer);
        vm.expectRevert(SettlementEscrow.WrongStatus.selector);
        escrow.dispute(receiptId, "second");
    }

    // ------------------------------------------------------------------
    // Resolve
    // ------------------------------------------------------------------

    function test_Resolve_RefundPayer() public {
        bytes32 receiptId = _settle(AMOUNT, bytes32(uint256(40)));
        vm.prank(payer);
        escrow.dispute(receiptId, "service never delivered");
        vm.prank(arbiter);
        escrow.resolve(receiptId, true);

        assertEq(usdc.balanceOf(payer), 1_000e6); // fully refunded
        assertEq(usdc.balanceOf(address(escrow)), 0);
        assertEq(escrow.lockedAmount(), 0);
        assertEq(uint8(receipts.statusOf(receiptId)), uint8(ReceiptRegistry.Status.Refunded));
        // SBT survives with the honest status — history is not erased.
        assertEq(receipts.ownerOf(uint256(receiptId)), payer);
        (, , , uint256 refunded) = receipts.rep(payee);
        assertEq(refunded, 1);
    }

    function test_Resolve_ReleasePayee() public {
        bytes32 receiptId = _settle(AMOUNT, bytes32(uint256(41)));
        vm.prank(payer);
        escrow.dispute(receiptId, "frivolous");
        vm.prank(arbiter);
        escrow.resolve(receiptId, false);

        assertEq(usdc.balanceOf(payee), AMOUNT);
        assertEq(escrow.lockedAmount(), 0);
        assertEq(uint8(receipts.statusOf(receiptId)), uint8(ReceiptRegistry.Status.Released));
        (, uint256 claimed, , ) = receipts.rep(payee);
        assertEq(claimed, 1);
    }

    function test_Resolve_RevertNotArbiter() public {
        bytes32 receiptId = _settle(AMOUNT, bytes32(uint256(42)));
        vm.prank(payer);
        escrow.dispute(receiptId, "reason");
        vm.prank(stranger);
        vm.expectRevert(SettlementEscrow.NotArbiter.selector);
        escrow.resolve(receiptId, true);
    }

    function test_Resolve_RevertRequiresDisputedStatus() public {
        bytes32 receiptId = _settle(AMOUNT, bytes32(uint256(43)));
        vm.prank(arbiter); // status is still Settled
        vm.expectRevert(SettlementEscrow.WrongStatus.selector);
        escrow.resolve(receiptId, true);
    }

    // ------------------------------------------------------------------
    // Admin
    // ------------------------------------------------------------------

    function test_Admin_SetArbiterAndWindow() public {
        escrow.setArbiter(stranger);
        _settle(AMOUNT, bytes32(uint256(50))); // smoke: settlement still works
        escrow.setDisputeWindow(10 minutes);
        assertEq(escrow.disputeWindow(), 10 minutes);
    }

    function test_Admin_RevertNotOwner() public {
        vm.prank(stranger);
        vm.expectRevert(SettlementEscrow.NotOwner.selector);
        escrow.setArbiter(stranger);
    }

    function test_Admin_RevertZeroWindow() public {
        vm.expectRevert(abi.encodeWithSelector(SettlementEscrow.InvalidParameter.selector, "disputeWindow is zero"));
        escrow.setDisputeWindow(0);
    }

    function test_Admin_TransferOwnership() public {
        escrow.transferOwnership(arbiter);
        vm.prank(arbiter);
        escrow.setArbiter(stranger);
        vm.prank(payer);
        vm.expectRevert(SettlementEscrow.NotOwner.selector);
        escrow.transferOwnership(payer);
    }
}
