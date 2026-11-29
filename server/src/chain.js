// Chain bindings: minimal hand-written ABIs (zero external ABI packages).
import { createPublicClient, createWalletClient, http, defineChain, parseAbi } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { config } from "./env.js";

export const localChain = defineChain({
  id: 31337,
  name: "anvil",
  network: "anvil",
  nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
  rpcUrls: { default: { http: ["http://127.0.0.1:8545"] } },
});

export function chainFor() {
  if (config.chainId === 31337) return localChain;
  if (config.chainId === 84532) {
    return defineChain({
      id: 84532,
      name: "Base Sepolia",
      nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
      rpcUrls: { default: { http: [config.rpcUrl] } },
      blockExplorers: { default: { name: "BaseScan", url: "https://sepolia.basescan.org" } },
    });
  }
  return defineChain({
    id: config.chainId,
    name: `chain-${config.chainId}`,
    nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
    rpcUrls: { default: { http: [config.rpcUrl] } },
  });
}

export function clients() {
  const chain = chainFor();
  const publicClient = createPublicClient({ chain, transport: http(config.rpcUrl) });
  return { chain, publicClient };
}

export function wallet(keyHex) {
  const chain = chainFor();
  const account = privateKeyToAccount(keyHex.startsWith("0x") ? keyHex : `0x${keyHex}`);
  const { publicClient } = clients();
  return { account, walletClient: createWalletClient({ account, chain, transport: http(config.rpcUrl) }), publicClient };
}

// ---------------------------------------------------------------------------
// ABIs — the exact subset each service needs. (Matches paytape's contracts;
// the escrow settles with a packed Sig struct, see SettlementEscrow.sol.)
// ---------------------------------------------------------------------------

export const escrowAbi = parseAbi([
  "function settle((address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce) auth,(uint8 v,bytes32 r,bytes32 s) sig,address payee,string resourceUrl,bytes32 resourceHash) returns (bytes32 receiptId)",
  "function claim(bytes32 receiptId)",
  "function dispute(bytes32 receiptId,string reason)",
  "function resolve(bytes32 receiptId,bool refundBuyer)",
  "function disputeWindow() view returns (uint64)",
  "function lockedAmount() view returns (uint256)",
  "function asset() view returns (address)",
  "function receipts() view returns (address)",
  "function dealOf(bytes32 receiptId) view returns (address payer,address payee,uint256 amount,uint64 settledAt,uint64 disputeDeadline,uint8 status)",
]);

export const receiptsAbi = parseAbi([
  "function getReceipt(bytes32 receiptId) view returns ((address payer,address payee,address asset,uint256 amount,bytes32 resourceHash,string resourceUrl,bytes32 paymentNonce,uint64 settledAt,uint8 status))",
  "function statusOf(bytes32 receiptId) view returns (uint8)",
  "function receiptsPaid(address) view returns (bytes32[])",
  "function receiptsReceived(address) view returns (bytes32[])",
  "function reputationOf(address) view returns (int256 score,(uint256 settled,uint256 claimed,uint256 disputed,uint256 refunded))",
  "function ownerOf(uint256 tokenId) view returns (address)",
  "function balanceOf(address) view returns (uint256)",
  "function totalSupply() view returns (uint256)",
]);

export const agentsAbi = parseAbi([
  "function registerAgent(string name,string endpoint)",
  "function isRegistered(address) view returns (bool)",
  "function getAgent(address) view returns (string name,string endpoint,uint64 registeredAt,uint64 updatedAt,bool active)",
  "function agentCount() view returns (uint256)",
  "function listAgents(uint256 offset,uint256 limit) view returns (address[] owners,(string name,string endpoint,uint64 registeredAt,uint64 updatedAt,bool active)[] agents)",
]);

export const usdcAbi = parseAbi([
  "function mint(address to,uint256 amount)",
  "function balanceOf(address) view returns (uint256)",
  "function transferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce,uint8 v,bytes32 r,bytes32 s)",
  "function authorizationState(bytes32) view returns (bool)",
  "function DOMAIN_SEPARATOR() view returns (bytes32)",
  "function name() view returns (string)",
  "function version() view returns (string)",
  "function decimals() view returns (uint8)",
]);

export const STATUS_NAMES = ["Settled", "Claimed", "Disputed", "Refunded", "Released"];

/// Broadcast escrow.settle from the facilitator wallet. Returns tx hash and
/// the deterministic receiptId derived the same way the registry does.
export async function escrowSettle({ payerAuth, signature, payee, resourceUrl, resourceHash }) {
  const { walletClient, publicClient } = wallet(config.facilitatorKey);
  const auth = {
    from: payerAuth.from,
    to: payerAuth.to,
    value: BigInt(payerAuth.value),
    validAfter: BigInt(payerAuth.validAfter),
    validBefore: BigInt(payerAuth.validBefore),
    nonce: payerAuth.nonce,
  };
  const sig = splitSignature(signature);
  const hash = await walletClient.writeContract({
    address: config.escrow,
    abi: escrowAbi,
    functionName: "settle",
    args: [auth, sig, payee, resourceUrl, resourceHash],
  });
  const receipt = await publicClient.waitForTransactionReceipt({ hash });
  const receiptId = await deriveReceiptId(payerAuth.from, payerAuth.nonce, publicClient.chain.id);
  return { transaction: hash, receiptId, blockNumber: receipt.blockNumber };
}

/// keccak256(abi.encode(payer, nonce, chainid)) — mirrors ReceiptRegistry.
export async function deriveReceiptId(payer, nonce, chainId) {
  const { keccak256, encodeAbiParameters, toHex } = await import("viem");
  return keccak256(
    encodeAbiParameters(
      [{ type: "address" }, { type: "bytes32" }, { type: "uint256" }],
      [payer, nonce, BigInt(chainId)]
    )
  );
}

export function splitSignature(signature) {
  const hex = signature.startsWith("0x") ? signature.slice(2) : signature;
  const r = `0x${hex.slice(0, 64)}`;
  const s = `0x${hex.slice(64, 128)}`;
  const v = parseInt(hex.slice(128, 130), 16);
  return { v, r, s };
}
