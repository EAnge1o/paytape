// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title IEIP3009
/// @notice Minimal EIP-3009 (Transfer With Authorization) interface, matching
///         Circle's USDC (TokenV2). The payer signs an EIP-712 authorization;
///         any relayer can then execute exactly one transfer covered by it.
///         This is the primitive x402's `exact` scheme builds on.
/// @dev    Signature parameters use the packed {v,r,s} variant. The EIP-712
///         domain of real USDC is name="USD Coin", version="2".
interface IEIP3009 {
    /// @notice One authorization, signed by `from`.
    struct TransferWithAuthorization {
        address from;
        address to;
        uint256 value;
        uint256 validAfter;
        uint256 validBefore;
        bytes32 nonce;
    }

    /// @notice Emitted when an authorization is consumed.
    event AuthorizationUsed(address indexed authorizer, bytes32 indexed nonce);

    /// @notice Executes the transfer covered by the authorization. Reverts if
    ///         the signature is invalid, the nonce was already used, or the
    ///         current time is outside [validAfter, validBefore].
    function transferWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;
}
