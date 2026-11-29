// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title ReceiptRegistry
/// @notice The ledger of paytape: every x402 settlement routed through the
///         escrow writes an immutable on-chain receipt here and mints a
///         Soulbound receipt token (SBT) to the payer. Receipts are
///         non-transferable by design — an agent's payment history is its
///         reputation and must not be tradable.
/// @dev    Zero library dependencies by choice: the minimal ERC-721 surface
///         plus an on-chain base64 data-URI metadata builder. Only the
///         settlement authority (the escrow) can write.
contract ReceiptRegistry {
    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------
    error OnlyAuthority();
    error Soulbound();
    error InvalidTransition(uint8 from, uint8 to);
    error UnknownReceipt(bytes32 receiptId);
    error InvalidParameter(string reason);

    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------

    /// @notice Lifecycle of a settlement, mirrored by the escrow.
    enum Status {
        Settled, // 0: funds locked in escrow, dispute window open
        Claimed, // 1: payee claimed after the window passed
        Disputed, // 2: payer opened a dispute inside the window
        Refunded, // 3: arbiter ruled for the payer — funds returned
        Released // 4: arbiter ruled for the payee — funds released
    }

    /// @notice One settled x402 payment.
    struct Receipt {
        address payer;
        address payee;
        address asset;
        uint256 amount;
        bytes32 resourceHash; // keccak256 of the delivered resource body
        string resourceUrl;
        bytes32 paymentNonce; // EIP-3009 nonce of the underlying authorization
        uint64 settledAt;
        Status status;
    }

    /// @notice Reputation counters, updated on every lifecycle transition.
    struct Rep {
        uint256 settled;
        uint256 claimed;
        uint256 disputed; // opened by this address as a payer
        uint256 refunded; // ruled against this address as a payee
    }

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------
    event ReceiptRecorded(
        bytes32 indexed receiptId,
        address indexed payer,
        address indexed payee,
        address asset,
        uint256 amount,
        string resourceUrl
    );
    event ReceiptClaimed(bytes32 indexed receiptId);
    event ReceiptDisputed(bytes32 indexed receiptId, address indexed payer, string reason);
    event ReceiptRefunded(bytes32 indexed receiptId);
    event ReceiptReleased(bytes32 indexed receiptId);

    // ERC-721 surface (soulbound: only mint/burn Transfer events exist)
    event Transfer(address indexed from, address indexed to, uint256 indexed tokenId);
    event Approval(address indexed owner, address indexed approved, uint256 indexed tokenId);
    event ApprovalForAll(address indexed owner, address indexed operator, bool approved);

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    /// @notice The only writer: the SettlementEscrow. Fixed exactly once via
    ///         claimAuthority() — the escrow calls it from its constructor,
    ///         which breaks the escrow<->registry deployment cycle without
    ///         leaving the authority mutable afterwards.
    address public authority;
    address public immutable pendingAuthority;
    bool internal _authorityClaimed;

    mapping(bytes32 receiptId => Receipt) internal _receipts;
    mapping(address => Rep) public rep;
    mapping(address => bytes32[]) internal _paidBy;
    mapping(address => bytes32[]) internal _receivedBy;

    // Soulbound token storage — tokenId == receiptId
    mapping(uint256 tokenId => address owner) internal _ownerOf;
    mapping(address owner => uint256 balance) internal _balanceOf;
    uint256 internal _totalSupply;

    // ---------------------------------------------------------------------
    // Constructor / authority bootstrap
    // ---------------------------------------------------------------------
    constructor(address _pendingAuthority) {
        if (_pendingAuthority == address(0)) revert InvalidParameter("authority is zero");
        pendingAuthority = _pendingAuthority;
    }

    /// @notice Called once by the SettlementEscrow from its constructor.
    function claimAuthority() external {
        if (msg.sender != pendingAuthority || _authorityClaimed) {
            revert OnlyAuthority();
        }
        _authorityClaimed = true;
        authority = msg.sender;
    }

    modifier onlyAuthority() {
        if (msg.sender != authority) revert OnlyAuthority();
        _;
    }

    // ---------------------------------------------------------------------
    // Ledger writes (escrow only)
    // ---------------------------------------------------------------------

    /// @notice Records a settled payment and mints the soulbound receipt.
    /// @param payer    The agent that paid (authorization signer).
    /// @param payee    The party receiving the funds after escrow release.
    /// @param asset    Token address (EIP-3009 asset, e.g. USDC).
    /// @param amount   Amount locked in escrow.
    /// @param resourceHash keccak256 of the delivered resource body.
    /// @param resourceUrl The paid URL that was requested.
    /// @param paymentNonce The EIP-3009 nonce — makes receiptId unique.
    /// @return receiptId keccak256(payer, paymentNonce, chainid) — deterministic.
    function recordReceipt(
        address payer,
        address payee,
        address asset,
        uint256 amount,
        bytes32 resourceHash,
        string calldata resourceUrl,
        bytes32 paymentNonce
    ) external onlyAuthority returns (bytes32 receiptId) {
        if (payer == address(0) || payee == address(0)) revert InvalidParameter("zero address");
        if (payer == payee) revert InvalidParameter("payer equals payee");
        if (amount == 0) revert InvalidParameter("amount is zero");

        receiptId = keccak256(abi.encode(payer, paymentNonce, block.chainid));
        if (_ownerOf[uint256(receiptId)] != address(0)) revert InvalidParameter("receipt exists");

        _receipts[receiptId] = Receipt({
            payer: payer,
            payee: payee,
            asset: asset,
            amount: amount,
            resourceHash: resourceHash,
            resourceUrl: resourceUrl,
            paymentNonce: paymentNonce,
            settledAt: uint64(block.timestamp),
            status: Status.Settled
        });

        _paidBy[payer].push(receiptId);
        _receivedBy[payee].push(receiptId);
        rep[payer].settled += 1;
        rep[payee].settled += 1;

        _mint(payer, uint256(receiptId));

        emit ReceiptRecorded(receiptId, payer, payee, asset, amount, resourceUrl);
    }

    function markClaimed(bytes32 receiptId) external onlyAuthority {
        _transition(receiptId, Status.Settled, Status.Claimed);
        address payee = _receipts[receiptId].payee;
        rep[payee].claimed += 1;
        emit ReceiptClaimed(receiptId);
    }

    function markDisputed(bytes32 receiptId, string calldata reason) external onlyAuthority {
        _transition(receiptId, Status.Settled, Status.Disputed);
        address payer = _receipts[receiptId].payer;
        rep[payer].disputed += 1;
        emit ReceiptDisputed(receiptId, payer, reason);
    }

    function markRefunded(bytes32 receiptId) external onlyAuthority {
        _transition(receiptId, Status.Disputed, Status.Refunded);
        address payee = _receipts[receiptId].payee;
        rep[payee].refunded += 1;
        emit ReceiptRefunded(receiptId);
    }

    function markReleased(bytes32 receiptId) external onlyAuthority {
        _transition(receiptId, Status.Disputed, Status.Released);
        address payee = _receipts[receiptId].payee;
        rep[payee].claimed += 1;
        emit ReceiptReleased(receiptId);
    }

    function _transition(bytes32 receiptId, Status from, Status to) internal {
        Receipt storage r = _receipts[receiptId];
        if (r.payer == address(0)) revert UnknownReceipt(receiptId);
        if (r.status != from) revert InvalidTransition(uint8(r.status), uint8(to));
        r.status = to;
    }

    // ---------------------------------------------------------------------
    // Reads
    // ---------------------------------------------------------------------

    function getReceipt(bytes32 receiptId) external view returns (Receipt memory) {
        Receipt memory r = _receipts[receiptId];
        if (r.payer == address(0)) revert UnknownReceipt(receiptId);
        return r;
    }

    function statusOf(bytes32 receiptId) external view returns (Status) {
        return _receipts[receiptId].status;
    }

    /// @notice All receipts where `account` was the payer.
    function receiptsPaid(address account) external view returns (bytes32[] memory) {
        return _paidBy[account];
    }

    /// @notice All receipts where `account` was the payee.
    function receiptsReceived(address account) external view returns (bytes32[] memory) {
        return _receivedBy[account];
    }

    /// @notice Deterministic reputation score from lifecycle counters.
    /// @return score 2·settled + claimed − 5·disputed − 3·refunded (int, may be negative).
    /// @return r   The raw counters.
    function reputationOf(address account)
        external
        view
        returns (int256 score, Rep memory r)
    {
        r = rep[account];
        score =
            int256(r.settled) * 2 +
            int256(r.claimed) -
            int256(r.disputed) * 5 -
            int256(r.refunded) * 3;
    }

    function totalSupply() external view returns (uint256) {
        return _totalSupply;
    }

    // ---------------------------------------------------------------------
    // Minimal soulbound ERC-721 (tokenId == receiptId)
    // ---------------------------------------------------------------------

    function balanceOf(address owner_) external view returns (uint256) {
        if (owner_ == address(0)) revert InvalidParameter("zero address");
        return _balanceOf[owner_];
    }

    function ownerOf(uint256 tokenId) external view returns (address) {
        address owner_ = _ownerOf[tokenId];
        if (owner_ == address(0)) revert UnknownReceipt(bytes32(tokenId));
        return owner_;
    }

    /// @dev Always reverts — receipt tokens are soulbound.
    function transferFrom(address, address, uint256) public pure {
        revert Soulbound();
    }

    /// @dev Always reverts — receipt tokens are soulbound.
    function safeTransferFrom(address, address, uint256) public pure {
        revert Soulbound();
    }

    /// @dev Always reverts — receipt tokens are soulbound.
    function safeTransferFrom(address, address, uint256, bytes calldata) public pure {
        revert Soulbound();
    }

    /// @dev Always reverts — approvals are meaningless for soulbound tokens.
    function approve(address, uint256) public pure {
        revert Soulbound();
    }

    /// @dev Always reverts — approvals are meaningless for soulbound tokens.
    function setApprovalForAll(address, bool) public pure {
        revert Soulbound();
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        // ERC-165, ERC-721, ERC-721-metadata
        return interfaceId == 0x01ffc9a7 || interfaceId == 0x80ac58cd || interfaceId == 0x5b5e139f;
    }

    /// @notice Fully on-chain metadata as a base64 data URI JSON document.
    function tokenURI(uint256 tokenId) external view returns (string memory) {
        address owner_ = _ownerOf[tokenId];
        if (owner_ == address(0)) revert UnknownReceipt(bytes32(tokenId));
        Receipt storage r = _receipts[bytes32(tokenId)];

        string memory json = string.concat(
            '{"name":"Paytape Receipt #',
            _utoa(uint256(tokenId) % 1000000),
            '","description":"Soulbound x402 settlement receipt. Status: ',
            _statusName(r.status),
            '.","attributes":['
            '{"trait_type":"amount","value":"',
            _utoa(r.amount),
            '"},'
            '{"trait_type":"status","value":"',
            _statusName(r.status),
            '"},'
            '{"trait_type":"settledAt","value":',
            _utoa(r.settledAt),
            "},"
            '{"trait_type":"payer","value":"',
            _addrToHex(r.payer),
            '"},'
            '{"trait_type":"payee","value":"',
            _addrToHex(r.payee),
            '"}]}'
        );
        return string.concat("data:application/json;base64,", _encode(json));
    }

    // ---------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------

    function _mint(address to, uint256 tokenId) internal {
        _ownerOf[tokenId] = to;
        _balanceOf[to] += 1;
        _totalSupply += 1;
        emit Transfer(address(0), to, tokenId);
    }

    function _statusName(Status s) internal pure returns (string memory) {
        if (s == Status.Settled) return "Settled";
        if (s == Status.Claimed) return "Claimed";
        if (s == Status.Disputed) return "Disputed";
        if (s == Status.Refunded) return "Refunded";
        return "Released";
    }

    function _utoa(uint256 v) internal pure returns (string memory) {
        if (v == 0) return "0";
        uint256 digits;
        for (uint256 t = v; t != 0; t /= 10) digits += 1;
        bytes memory buf = new bytes(digits);
        while (v != 0) {
            buf[--digits] = bytes1(uint8(48 + (v % 10)));
            v /= 10;
        }
        return string(buf);
    }

    function _addrToHex(address a) internal pure returns (string memory) {
        bytes20 b = bytes20(a);
        bytes memory out = new bytes(42);
        out[0] = "0";
        out[1] = "x";
        for (uint256 i = 0; i < 20; i++) {
            out[2 + i * 2] = _nibbleHex(uint8(b[i]) >> 4);
            out[3 + i * 2] = _nibbleHex(uint8(b[i]) & 0x0f);
        }
        return string(out);
    }

    function _nibbleHex(uint8 n) internal pure returns (bytes1) {
        return bytes1(n < 10 ? 48 + n : 87 + n); // '0'+n / 'a'+(n-10)
    }

    // Standard base64 alphabet, no padding — enough for data URIs.
    function _encode(string memory raw) internal pure returns (string memory) {
        bytes memory data = bytes(raw);
        bytes memory table = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        uint256 len = data.length;
        uint256 outLen = 4 * ((len + 2) / 3);
        bytes memory out = new bytes(outLen);
        uint256 j;
        for (uint256 i = 0; i < len; i += 3) {
            uint256 b0 = uint8(data[i]);
            uint256 b1 = i + 1 < len ? uint8(data[i + 1]) : 0;
            uint256 b2 = i + 2 < len ? uint8(data[i + 2]) : 0;
            out[j++] = table[b0 >> 2];
            out[j++] = table[((b0 & 0x03) << 4) | (b1 >> 4)];
            out[j++] = i + 1 < len ? table[((b1 & 0x0f) << 2) | (b2 >> 6)] : bytes1(uint8(61)); // '='
            out[j++] = i + 2 < len ? table[b2 & 0x3f] : bytes1(uint8(61)); // '='
        }
        return string(out);
    }
}
