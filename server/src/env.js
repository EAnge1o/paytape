// Minimal .env loader — zero dependencies, like the rest of paytape's tooling.
// Reads a .env file next to the server/ directory (never committed) and
// exports typed config with sensible local defaults.
import { readFileSync, existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const here = dirname(fileURLToPath(import.meta.url));
const envPath = join(here, "..", ".env");

if (existsSync(envPath)) {
  for (const line of readFileSync(envPath, "utf8").split("\n")) {
    const m = line.match(/^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)\s*$/);
    if (!m) continue;
    let v = m[2];
    if (
      (v.startsWith('"') && v.endsWith('"')) ||
      (v.startsWith("'") && v.endsWith("'"))
    )
      v = v.slice(1, -1);
    if (process.env[m[1]] === undefined) process.env[m[1]] = v;
  }
}

export const config = {
  // RPC endpoint: local anvil by default; export RPC_URL for Base Sepolia.
  rpcUrl: process.env.RPC_URL || "http://127.0.0.1:8545",

  // x402 v2 CAIP-2 network identifier.
  network: process.env.NETWORK || "eip155:31337", // 84532 = Base Sepolia

  chainId: Number(process.env.CHAIN_ID || 31337),

  // Keys (hex). On anvil these default to the well-known prefunded keys;
  // on testnets set them in .env — never commit real keys.
  agentKey: process.env.AGENT_KEY || "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80",
  facilitatorKey:
    process.env.FACILITATOR_KEY || "0x59c6995e998f97a5a0034919d1f7e3a4b98f0f2bb2f0d3ee3eaff1de4d19accd",
  merchantKey: process.env.MERCHANT_KEY || "0x8181a5a26f3a27bec2e2eb1a1a3a3a3a4a2d1a0f9c7e8b6a5d4c3b2a1908070",

  // Contract addresses (filled by demo.js after deploying, or in .env for testnet).
  escrow: process.env.ESCROW || "",
  receipts: process.env.RECEIPTS || "",
  agents: process.env.AGENTS || "",
  usdc: process.env.USDC || "",

  // Services
  facilitatorUrl: process.env.FACILITATOR_URL || "http://127.0.0.1:8080",
  paidApiUrl: process.env.PAID_API_URL || "http://127.0.0.1:8090",
  facilitatorPort: Number(process.env.FACILITATOR_PORT || 8080),
  paidApiPort: Number(process.env.PAID_API_PORT || 8090),

  usdcName: process.env.USDC_NAME || "USD Coin",
  usdcVersion: process.env.USDC_VERSION || "2",
};

export function requireContracts() {
  for (const k of ["escrow", "receipts", "agents", "usdc"]) {
    if (!config[k]) throw new Error(`missing contract address: ${k} (set it in server/.env)`);
  }
}
