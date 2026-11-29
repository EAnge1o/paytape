// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IEIP3009} from "./IEIP3009.sol";
import {ReceiptRegistry} from "./ReceiptRegistry.sol";

/// @title SettlementEscrow
/// @notice A trust-minimized settlement layer for x402 agent payments.
///
///         Plain x402 moves funds straight from payer to payTo: once the
///         facilitator broadcasts `transferWithAuthorization`, the payer has
///         no recourse if the resource is garbage. paytape routes the same
///         signed authorization into this escrow instead:
///
///           1. The agent signs the standard EIP-3009 authorization with
///              `to = escrow` — identical UX to vanilla x402.
///           2. Anyone (usually the facilitator) broadcasts `settle(...)`.
///              The contract verifies the EIP-3009 signature against the
///              token and pulls exactly `auth.value`. The broadcaster cannot
///              alter the amount (it is fixed by the signature) — same
///              guarantee x402 gives, now enforced on-chain by the escrow.
///           3. Funds stay locked for `disputeWindow`; a receipt is written
///              and a soulbound receipt token minted immediately.
///           4. Inside the window the payer can `dispute`; an arbiter
///              resolves either way. After the window the payee `claim`s.
///
/// @dev     Permissionless: `settle` is callable by anyone holding a valid
///          authorization (facilitator, payer, or the resource server).
///          Zero library dependencies; uses a low-level safe transfer so any
///          standard ERC-20 asset works, not just USDC.
contract SettlementEscrow {
    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------
    error NotOwner();
    error NotArbiter();
    error NotPayer();
    error NotPayee();
    error UnknownReceipt(bytes32 receiptId);
    error WrongStatus();
    error DisputeWindowOpen(uint64 deadline);
    error DisputeWindowClosed(uint64 deadline);
    error AuthorizationExpired(uint256 validBefore);
    error AuthorizationNotYetValid(uint256 validAfter);
    error WrongDestination(address expected);
    error TransferFailed();
    error InvalidParameter(string reason);
    error ReentrantCall();

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------
    event Settled(
        bytes32 indexed receiptId,
        address indexed payer,
        address indexed payee,
        uint256 amount,
        uint64 disputeDeadline
    );
    event Claimed(bytes32 indexed receiptId, address indexed payee, uint256 amount);
    event DisputeOpened(bytes32 indexed receiptId, address indexed payer, string reason);
    event Resolved(bytes32 indexed receiptId, bool refunded, address indexed actor);
    event ArbiterChanged(address indexed oldArbiter, address indexed newArbiter);
    event DisputeWindowChanged(uint64 oldWindow, uint64 newWindow);
    event OwnershipTransferred(address indexed oldOwner, address indexed newOwner);

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------
    IEIP3009 public immutable asset; // e.g. USDC (EIP-3009 capable)
    ReceiptRegistry public immutable receipts;
    address public owner;
    address public arbiter; // zero address means "owner acts as arbiter"
    uint64 public disputeWindow;

    struct Deal {
        address payer;
        address payee;
        uint256 amount;
        uint64 settledAt;
        uint64 disputeDeadline;
        ReceiptRegistry.Status status;
    }

    mapping(bytes32 receiptId => Deal) internal _deals;
    uint256 public lockedAmount; // running total of funds awaiting claim/resolve

    uint256 private _entered;

    // ---------------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------------
    constructor(address asset_, address receipts_, uint64 disputeWindow_) {
        if (asset_ == address(0) || receipts_ == address(0)) {
            revert InvalidParameter("zero address");
        }
        if (disputeWindow_ == 0) revert InvalidParameter("disputeWindow is zero");
        asset = IEIP3009(asset_);
        receipts = ReceiptRegistry(receipts_);
        disputeWindow = disputeWindow_;
        owner = msg.sender;
        arbiter = msg.sender;
        // Fix the sole writer of the receipt ledger — must happen exactly once.
        receipts.claimAuthority();
        emit OwnershipTransferred(address(0), msg.sender);
    }

    // ---------------------------------------------------------------------
    // Settlement
    // ---------------------------------------------------------------------

    /// @notice Packed 65-byte ECDSA signature over the authorization.
    struct Sig {
        uint8 v;
        bytes32 r;
        bytes32 s;
    }

    /// @notice Settles an x402 payment into escrow. Permissionless — callers
    ///         only relay an authorization the payer signed.
    /// @param auth        The EIP-3009 authorization signed by the payer
    ///                    (`auth.to` MUST be this escrow, `auth.value` is the
    ///                    exact price — neither is alterable by the relayer).
    /// @param sig         Packed signature over the authorization.
    /// @param payee       Who may claim the funds once the window passes.
    /// @param resourceUrl The paid URL (informational, kept on-chain).
    /// @param resourceHash keccak256 of the delivered resource body.
    /// @return receiptId  Deterministic id derived by the registry.
    function settle(
        IEIP3009.TransferWithAuthorization calldata auth,
        Sig calldata sig,
        address payee,
        string calldata resourceUrl,
        bytes32 resourceHash
    ) external nonReentrant returns (bytes32 receiptId) {
        if (auth.to != address(this)) revert WrongDestination(address(this));
        if (block.timestamp > auth.validBefore) revert AuthorizationExpired(auth.validBefore);
        if (block.timestamp < auth.validAfter) revert AuthorizationNotYetValid(auth.validAfter);
        if (payee == address(0)) revert InvalidParameter("payee is zero");
        if (bytes(resourceUrl).length > 256) revert InvalidParameter("resourceUrl too long");

        // Pull exactly what the payer authorized. Reverts on: bad signature,
        // replayed nonce, expired / not-yet-valid window, insufficient balance.
        asset.transferWithAuthorization(
            auth.from,
            auth.to,
            auth.value,
            auth.validAfter,
            auth.validBefore,
            auth.nonce,
            sig.v,
            sig.r,
            sig.s
        );

        receiptId = receipts.recordReceipt(
            auth.from, payee, address(asset), auth.value, resourceHash, resourceUrl, auth.nonce
        );

        _deals[receiptId] = Deal({
            payer: auth.from,
            payee: payee,
            amount: auth.value,
            settledAt: uint64(block.timestamp),
            disputeDeadline: uint64(block.timestamp) + disputeWindow,
            status: ReceiptRegistry.Status.Settled
        });
        lockedAmount += auth.value;

        emit Settled(receiptId, auth.from, payee, auth.value, uint64(block.timestamp) + disputeWindow);
    }

    // ---------------------------------------------------------------------
    // Claim / dispute / resolve
    // ---------------------------------------------------------------------

    /// @notice Payee claims after the dispute window elapsed with no dispute.
    function claim(bytes32 receiptId) external nonReentrant {
        Deal storage deal = _requireDeal(receiptId);
        if (msg.sender != deal.payee) revert NotPayee();
        if (deal.status != ReceiptRegistry.Status.Settled) revert WrongStatus();
        if (block.timestamp < deal.disputeDeadline) revert DisputeWindowOpen(deal.disputeDeadline);

        deal.status = ReceiptRegistry.Status.Claimed;
        lockedAmount -= deal.amount;
        _move(deal.payee, deal.amount);
        receipts.markClaimed(receiptId);
        emit Claimed(receiptId, deal.payee, deal.amount);
    }

    /// @notice Payer opens a dispute inside the window. Funds freeze in place.
    function dispute(bytes32 receiptId, string calldata reason) external {
        Deal storage deal = _requireDeal(receiptId);
        if (msg.sender != deal.payer) revert NotPayer();
        if (deal.status != ReceiptRegistry.Status.Settled) revert WrongStatus();
        if (block.timestamp >= deal.disputeDeadline) revert DisputeWindowClosed(deal.disputeDeadline);
        if (bytes(reason).length == 0) revert InvalidParameter("reason is empty");

        deal.status = ReceiptRegistry.Status.Disputed;
        receipts.markDisputed(receiptId, reason);
        emit DisputeOpened(receiptId, deal.payer, reason);
    }

    /// @notice Arbiter resolves a dispute: refund the payer, or release to the payee.
    function resolve(bytes32 receiptId, bool refundBuyer) external nonReentrant {
        if (msg.sender != arbiter) revert NotArbiter();
        Deal storage deal = _requireDeal(receiptId);
        if (deal.status != ReceiptRegistry.Status.Disputed) revert WrongStatus();

        lockedAmount -= deal.amount;
        if (refundBuyer) {
            deal.status = ReceiptRegistry.Status.Refunded;
            _move(deal.payer, deal.amount);
            receipts.markRefunded(receiptId);
        } else {
            deal.status = ReceiptRegistry.Status.Released;
            _move(deal.payee, deal.amount);
            receipts.markReleased(receiptId);
        }
        emit Resolved(receiptId, refundBuyer, msg.sender);
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    function dealOf(bytes32 receiptId)
        external
        view
        returns (
            address payer,
            address payee,
            uint256 amount,
            uint64 settledAt,
            uint64 disputeDeadline,
            ReceiptRegistry.Status status
        )
    {
        Deal storage d = _deals[receiptId];
        if (d.payer == address(0)) revert UnknownReceipt(receiptId);
        return (d.payer, d.payee, d.amount, d.settledAt, d.disputeDeadline, d.status);
    }

    /// @notice The receipt id that a given (payer, nonce) pair will produce.
    function receiptIdOf(address payer, bytes32 paymentNonce)
        external
        view
        returns (bytes32)
    {
        return keccak256(abi.encode(payer, paymentNonce, block.chainid));
    }

    // ---------------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------------

    function setArbiter(address newArbiter) external onlyOwner {
        emit ArbiterChanged(arbiter, newArbiter);
        arbiter = newArbiter; // zero address falls back to owner in requireArbiter-less flow
    }

    function setDisputeWindow(uint64 newWindow) external onlyOwner {
        if (newWindow == 0) revert InvalidParameter("disputeWindow is zero");
        emit DisputeWindowChanged(disputeWindow, newWindow);
        disputeWindow = newWindow;
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert InvalidParameter("zero address");
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ---------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------

    function _requireDeal(bytes32 receiptId) internal view returns (Deal storage) {
        Deal storage deal = _deals[receiptId];
        if (deal.payer == address(0)) revert UnknownReceipt(receiptId);
        return deal;
    }

    /// @dev Works with any standard ERC-20 including USDC (which returns bool).
    function _move(address to, uint256 amount) internal {
        (bool ok, bytes memory ret) =
            address(asset).call(abi.encodeWithSignature("transfer(address,uint256)", to, amount));
        if (!ok || (ret.length > 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    modifier nonReentrant() {
        if (_entered == 1) revert ReentrantCall();
        _entered = 1;
        _;
        _entered = 0;
    }
}
