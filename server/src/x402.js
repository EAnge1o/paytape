// x402 v2 protocol primitives for paytape.
//
// Spec-conformant structures per https://github.com/coinbase/x402 (v2):
//   - 402 responses carry a `PAYMENT-REQUIRED` header: base64url JSON of a
//     PaymentRequired { x402Version, error?, accepts: PaymentRequirements[], resource }.
//   - The client retries with a `PAYMENT-SIGNATURE` header: base64url JSON of a
//     PaymentPayload { x402Version, resource, accepted, payload }.
//   - Settlement is returned in a `PAYMENT-RESPONSE` header (base64url JSON).
//   - The `exact` scheme with `eip3009` assetTransferMethod: the payload wraps
//     an EIP-3009 TransferWithAuthorization signature (USDC-style).
//
// paytape's twist: `payTo` is the SettlementEscrow, so settlement locks funds
// in escrow and writes an on-chain receipt instead of paying the merchant
// directly. The payer's signature still fixes the amount — the relayer can
// only change WHERE the flow goes, never HOW MUCH leaves the payer.

import { Buffer } from "node:buffer";
import { randomBytes } from "node:crypto";

export const X402_VERSION = 2;

// ---------------------------------------------------------------------------
// base64url helpers (spec uses base64url without padding)
// ---------------------------------------------------------------------------

export function b64u(obj) {
  return Buffer.from(JSON.stringify(obj)).toString("base64url");
}

export function unb64u(str) {
  return JSON.parse(Buffer.from(str, "base64url").toString("utf8"));
}

// ---------------------------------------------------------------------------
// EIP-3009 (exact / eip3009)
// ---------------------------------------------------------------------------

export const EIP3009_TYPES = {
  TransferWithAuthorization: [
    { name: "from", type: "address" },
    { name: "to", type: "address" },
    { name: "value", type: "uint256" },
    { name: "validAfter", type: "uint256" },
    { name: "validBefore", type: "uint256" },
    { name: "nonce", type: "bytes32" },
  ],
};

/// Build an unsigned EIP-3009 authorization object with fresh nonce/windows.
export function buildAuthorization({ from, to, value, now = Math.floor(Date.now() / 1000) }) {
  return {
    from,
    to,
    value: String(value),
    validAfter: String(now - 60), // small clock-skew allowance
    validBefore: String(now + 300),
    nonce: "0x" + randomBytes(32).toString("hex"),
  };
}

/// Sign the authorization with an EIP-712 typed signature (viem account).
export async function signAuthorization(authorization, account, domain) {
  const signature = await account.signTypedData({
    domain,
    types: EIP3009_TYPES,
    primaryType: "TransferWithAuthorization",
    message: {
      from: authorization.from,
      to: authorization.to,
      value: authorization.value,
      validAfter: authorization.validAfter,
      validBefore: authorization.validBefore,
      nonce: authorization.nonce,
    },
  });
  return signature;
}

/// USDC-style EIP-712 domain for the asset.
export function usdcDomain(chainId, verifyingContract, name, version) {
  return { name, version, chainId, verifyingContract };
}

// ---------------------------------------------------------------------------
// x402 v2 message builders
// ---------------------------------------------------------------------------

/// PaymentRequirements for the exact/eip3009 scheme, routed through escrow.
export function buildPaymentRequirements({ network, asset, amount, payTo, usdcName, usdcVersion, timeoutSeconds = 60 }) {
  return {
    scheme: "exact",
    network,
    asset,
    amount: String(amount),
    payTo,
    maxTimeoutSeconds: timeoutSeconds,
    extra: {
      assetTransferMethod: "eip3009",
      name: usdcName,
      version: usdcVersion,
    },
  };
}

/// The PaymentRequired object a resource server returns on a 402.
export function buildPaymentRequired({ accepts, resource }) {
  return { x402Version: X402_VERSION, accepts, resource };
}

/// The PaymentPayload the client sends on the retried request.
export function buildPaymentPayload({ resource, requirements, authorization, signature }) {
  return {
    x402Version: X402_VERSION,
    resource,
    accepted: requirements,
    payload: { authorization, signature },
  };
}

export function paymentRequiredHeader(paymentRequired) {
  return b64u(paymentRequired);
}

export function paymentSignatureHeader(paymentPayload) {
  return b64u(paymentPayload);
}

export function paymentResponseHeader(settlement) {
  return b64u(settlement);
}

// ---------------------------------------------------------------------------
// Verification (used by both the facilitator /verify and the paid-API)
// ---------------------------------------------------------------------------

/// Pure checks + signature recovery. `token` is a viem PublicClient-bound
/// contract object exposing balanceOf + authorizationState.
export async function verifyPaymentPayload({ publicClient, payload, requirements, escrowAddress, token }) {
  const reasons = { BAD_SIG: "invalid_signature", BAD_WINDOW: "authorization_window_invalid", LOW_BALANCE: "insufficient_balance", REPLAY: "authorization_already_used", WRONG_TO: "wrong_destination" };

  const auth = payload?.payload?.authorization;
  const signature = payload?.payload?.signature;
  if (!auth || !signature) return { isValid: false, invalidReason: "malformed_payload" };

  const now = Math.floor(Date.now() / 1000);
  if (BigInt(auth.validBefore) <= BigInt(now)) return { isValid: false, invalidReason: reasons.BAD_WINDOW };
  if (BigInt(auth.validAfter) > BigInt(now)) return { isValid: false, invalidReason: reasons.BAD_WINDOW };

  // The escrow route is mandatory in paytape: funds must land in escrow.
  if (auth.to.toLowerCase() !== escrowAddress.toLowerCase()) {
    return { isValid: false, invalidReason: reasons.WRONG_TO };
  }
  if (BigInt(auth.value) < BigInt(requirements.amount)) {
    return { isValid: false, invalidReason: "amount_below_required" };
  }

  // EIP-712 signature must recover to auth.from.
  const domain = usdcDomain(
    publicClient.chain.id,
    requirements.asset,
    requirements.extra?.name || "USD Coin",
    requirements.extra?.version || "2"
  );
  const valid = await publicClient.verifyTypedData({
    address: auth.from,
    domain,
    types: EIP3009_TYPES,
    primaryType: "TransferWithAuthorization",
    message: {
      from: auth.from,
      to: auth.to,
      value: auth.value,
      validAfter: auth.validAfter,
      validBefore: auth.validBefore,
      nonce: auth.nonce,
    },
    signature,
  });
  if (!valid) return { isValid: false, invalidReason: reasons.BAD_SIG };

  // Balance and single-use nonce.
  const balance = await publicClient.readContract({
    address: requirements.asset,
    abi: [{ name: "balanceOf", type: "function", stateMutability: "view", inputs: [{ type: "address" }], outputs: [{ type: "uint256" }] }],
    functionName: "balanceOf",
    args: [auth.from],
  });
  if (BigInt(balance) < BigInt(auth.value)) return { isValid: false, invalidReason: reasons.LOW_BALANCE };

  if (token?.authorizationState) {
    const used = await publicClient.readContract({
      address: requirements.asset,
      abi: [{ name: "authorizationState", type: "function", stateMutability: "view", inputs: [{ type: "bytes32" }], outputs: [{ type: "bool" }] }],
      functionName: "authorizationState",
      args: [auth.nonce],
    });
    if (used) return { isValid: false, invalidReason: reasons.REPLAY };
  }

  return { isValid: true, payer: auth.from };
}
