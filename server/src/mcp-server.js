// paytape MCP server — gives ANY coding agent an x402 wallet on stdio.
//
// Hand-rolled MCP (newline-delimited JSON-RPC 2.0 over stdio, zero deps):
// implements initialize, tools/list and tools/call. Wire it into any MCP
// client (Claude Code, Cursor, ...) with:
//
//   { "mcpServers": { "paytape": { "command": "node", "args": ["<path>/server/src/mcp-server.js"] } } }
//
// Tools:
//   x402_fetch(url, opts?)    fetch a paid resource; auto-handles 402 by
//                             signing an EIP-3009 authorization and retrying
//   wallet_status()           agent address, ETH + USDC balances
//   receipts_list()           this agent's on-chain payment receipts
//   reputation_of(address)    on-chain reputation score
//   agent_register(name, endpoint)  register this agent's identity on-chain
import readline from "node:readline";
import { config, requireContracts } from "./env.js";
import { clients, wallet, usdcAbi, receiptsAbi, STATUS_NAMES } from "./chain.js";
import {
  buildAuthorization,
  signAuthorization,
  usdcDomain,
  buildPaymentPayload,
  buildPaymentRequirements,
  unb64u,
  b64u,
  X402_VERSION,
} from "./x402.js";

requireContracts();

const { account, walletClient, publicClient } = wallet(config.agentKey);
const { publicClient: pc } = clients();

const TOOLS = [
  {
    name: "x402_fetch",
    description:
      "Fetch any x402-paid HTTP resource. If the server answers 402, this tool signs an EIP-3009 (USDC) authorization for the quoted price, retries with PAYMENT-SIGNATURE, and returns the resource body plus the on-chain settlement (receiptId, tx hash). Funds go through the paytape SettlementEscrow and an on-chain receipt is written.",
    inputSchema: {
      type: "object",
      properties: {
        url: { type: "string", description: "HTTP(S) URL of the paid resource" },
        max_price: { type: "string", description: "Optional max spend in base units (e.g. '10000' = 0.01 USDC). Abort if quoted price exceeds it." },
      },
      required: ["url"],
    },
  },
  {
    name: "wallet_status",
    description: "This agent's wallet: address, native gas balance and USDC balance.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "receipts_list",
    description: "On-chain receipts where this agent was the payer (status, amount, resource URL, tx-visible receipt id).",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "reputation_of",
    description: "On-chain reputation score for an address from the paytape ReceiptRegistry.",
    inputSchema: { type: "object", properties: { address: { type: "string" } }, required: ["address"] },
  },
  {
    name: "dispute_payment",
    description:
      "Open a dispute on one of this agent's payments while the dispute window is open. Funds freeze in escrow until the arbiter resolves (refund or release).",
    inputSchema: {
      type: "object",
      properties: { receipt_id: { type: "string" }, reason: { type: "string" } },
      required: ["receipt_id", "reason"],
    },
  },
  {
    name: "agent_register",
    description: "Register this agent's on-chain identity (name + endpoint) in the paytape AgentRegistry (ERC-8004 spirit). Costs gas.",
    inputSchema: { type: "object", properties: { name: { type: "string" }, endpoint: { type: "string" } }, required: ["name"] },
  },
];

// ---------------------------------------------------------------------------
// Tool implementations
// ---------------------------------------------------------------------------

async function toolX402Fetch({ url, max_price }) {
  const first = await fetch(url, { headers: { accept: "application/json" } });
  if (first.status !== 402) {
    return text(first.status === 200 ? await first.text() : `HTTP ${first.status}`);
  }

  const required = unb64u(first.headers.get("payment-required") || "");
  const req = required?.accepts?.[0];
  if (!req) return text("402 without a usable PAYMENT-REQUIRED header");
  if (max_price && BigInt(req.amount) > BigInt(max_price)) {
    return text(`quoted price ${req.amount} exceeds max_price ${max_price} — aborting`);
  }

  // Payer signs the authorization; payTo is the paytape escrow.
  const authorization = buildAuthorization({ from: account.address, to: req.payTo, value: req.amount });
  const domain = usdcDomain(
    publicClient.chain.id,
    req.asset,
    req.extra?.name || config.usdcName,
    req.extra?.version || config.usdcVersion
  );
  const signature = await signAuthorization(authorization, account, domain);
  const payload = buildPaymentPayload({
    resource: required.resource,
    requirements: req,
    authorization,
    signature,
  });

  const second = await fetch(url, { headers: { "payment-signature": b64u(payload), accept: "application/json" } });
  const settlement = second.headers.get("payment-response");
  const body = await second.text();

  if (second.status !== 200 || !settlement) {
    return text(`payment attempt failed: HTTP ${second.status}\n${body.slice(0, 500)}`);
  }
  const s = unb64u(settlement);
  return text(
    [
      `RESOURCE (HTTP ${second.status}):`,
      body,
      "",
      "SETTLEMENT (via paytape escrow):",
      `  receiptId : ${s.receiptId}`,
      `  tx        : ${s.transaction}`,
      `  payer     : ${s.payer}`,
      `  network   : ${s.network}`,
      "",
      "An on-chain receipt + soulbound SBT were written to the ReceiptRegistry.",
    ].join("\n")
  );
}

async function toolWalletStatus() {
  const eth = await publicClient.getBalance({ address: account.address });
  const usdc = await publicClient.readContract({ address: config.usdc, abi: usdcAbi, functionName: "balanceOf", args: [account.address] });
  return text(
    [
      `address : ${account.address}`,
      `ETH     : ${Number(eth) / 1e18}`,
      `USDC    : ${Number(usdc) / 1e6}`,
      `escrow  : ${config.escrow}`,
    ].join("\n")
  );
}

async function toolReceiptsList() {
  const ids = await publicClient.readContract({
    address: config.receipts,
    abi: receiptsAbi,
    functionName: "receiptsPaid",
    args: [account.address],
  });
  if (ids.length === 0) return text("no receipts yet — the agent hasn't paid anyone");
  const lines = [];
  for (const id of ids) {
    const r = await publicClient.readContract({ address: config.receipts, abi: receiptsAbi, functionName: "getReceipt", args: [id] });
    lines.push(`${id} | ${STATUS_NAMES[r.status]} | ${Number(r.amount) / 1e6} USDC | ${r.resourceUrl}`);
  }
  return text(lines.join("\n"));
}

async function toolReputationOf({ address }) {
  const [score, rep] = await publicClient.readContract({
    address: config.receipts,
    abi: receiptsAbi,
    functionName: "reputationOf",
    args: [address],
  });
  return text(
    `score ${score} (settled ${rep.settled}, claimed ${rep.claimed}, disputed ${rep.disputed}, refunded ${rep.refunded})`
  );
}

async function toolAgentRegister({ name, endpoint = "" }) {
  const hash = await walletClient.writeContract({
    address: config.agents,
    abi: (await import("./chain.js")).agentsAbi,
    functionName: "registerAgent",
    args: [name, endpoint],
  });
  return text(`registered agent "${name}" on-chain. tx: ${hash}`);
}

async function toolDisputePayment({ receipt_id, reason }) {
  const { escrowAbi } = await import("./chain.js");
  const hash = await walletClient.writeContract({
    address: config.escrow,
    abi: escrowAbi,
    functionName: "dispute",
    args: [receipt_id, reason],
  });
  return text(`dispute opened on ${receipt_id}: "${reason}". tx: ${hash}\nFunds frozen until the arbiter resolves.`);
}

function text(s) {
  return { content: [{ type: "text", text: s }] };
}

const HANDLERS = {
  x402_fetch: toolX402Fetch,
  wallet_status: toolWalletStatus,
  receipts_list: toolReceiptsList,
  reputation_of: toolReputationOf,
  agent_register: toolAgentRegister,
  dispute_payment: toolDisputePayment,
};

// ---------------------------------------------------------------------------
// Minimal MCP transport: newline-delimited JSON-RPC 2.0 on stdio
// ---------------------------------------------------------------------------

const rl = readline.createInterface({ input: process.stdin, terminal: false });
function send(msg) {
  process.stdout.write(JSON.stringify(msg) + "\n");
}

rl.on("line", async (line) => {
  if (!line.trim()) return;
  let msg;
  try {
    msg = JSON.parse(line);
  } catch {
    return;
  }
  const { id, method, params } = msg;

  try {
    if (method === "initialize") {
      send({
        jsonrpc: "2.0",
        id,
        result: {
          protocolVersion: params?.protocolVersion || "2025-06-18",
          capabilities: { tools: {} },
          serverInfo: { name: "paytape-mcp", version: "1.0.0" },
        },
      });
    } else if (method === "notifications/initialized" || method?.startsWith("notifications/")) {
      // no response for notifications
    } else if (method === "tools/list") {
      send({ jsonrpc: "2.0", id, result: { tools: TOOLS } });
    } else if (method === "tools/call") {
      const tool = HANDLERS[params?.name];
      if (!tool) {
        send({ jsonrpc: "2.0", id, error: { code: -32602, message: `unknown tool: ${params?.name}` } });
        return;
      }
      const result = await tool(params?.arguments || {});
      send({ jsonrpc: "2.0", id, result });
    } else if (method === "ping") {
      send({ jsonrpc: "2.0", id, result: {} });
    } else {
      send({ jsonrpc: "2.0", id, error: { code: -32601, message: `method not found: ${method}` } });
    }
  } catch (err) {
    send({
      jsonrpc: "2.0",
      id,
      result: { content: [{ type: "text", text: `error: ${String(err.message || err).slice(0, 400)}` }], isError: true },
    });
  }
});

console.error(`[paytape-mcp] ready — agent wallet ${account.address}, escrow ${config.escrow}`);
