// paytape end-to-end demo.
//
//   cd server && npm run demo
//
// Spawns a private anvil, deploys the paytape stack, starts the facilitator
// + paid-API, then drives a real coding-agent-style MCP session:
//
//   agent registers identity -> wallet_status -> x402_fetch (pays 0.01 USDC,
//   funds land in escrow + on-chain receipt + soulbound SBT) -> a second
//   fetch that the agent DISPUTES -> arbiter refunds -> reputation read.
//
// Every step prints on-chain facts, not simulations.
import { spawn } from "node:child_process";
import { readFileSync, existsSync, mkdirSync, writeFileSync } from "node:fs";
import { join, dirname } from "node:path";
import { homedir } from "node:os";
import { fileURLToPath } from "node:url";
import { getContractAddress } from "viem/utils";
import { privateKeyToAccount } from "viem/accounts";

const here = dirname(fileURLToPath(import.meta.url));
const root = join(here, "..", "..");
const DEMO_PORT = 8546;
const RPC = `http://127.0.0.1:${DEMO_PORT}`;
const MNEMONIC = "test test test test test test test test test test test junk";
const WINDOW = 300; // 5-minute dispute window in the demo

const c = (s) => `\x1b[36m${s}\x1b[0m`;
const g = (s) => `\x1b[32m${s}\x1b[0m`;
const y = (s) => `\x1b[33m${s}\x1b[0m`;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/// Resolve a foundry binary: PATH first, then the default foundry install dir
/// (needed on Windows where GUI-launched shells may miss ~/.foundry/bin).
function bin(name) {
  const exe = process.platform === "win32" ? `${name}.exe` : name;
  const local = join(homedir(), ".foundry", "bin", exe);
  return existsSync(local) ? local : name;
}

async function main() {
  console.log(c("\n  paytape — agent payments with receipts, escrow and disputes\n"));

  // ---------------------------------------------------------------- anvil
  console.log(y("[1/6] spawning private anvil..."));
  const anvil = spawn(bin("anvil"), ["--port", String(DEMO_PORT), "--chain-id", "31337"], { stdio: ["ignore", "pipe", "pipe"] });
  const keys = [];
  anvil.stdout.on("data", (d) => {
    const s = d.toString();
    // anvil banner: "(0) 0xabc..." — one numbered private key per line
    for (const m of s.matchAll(/\(\d+\)\s*(0x[0-9a-fA-F]{64})/g)) keys.push(m[1]);
  });
  let up = false;
  for (let i = 0; i < 150 && !(up && keys.length >= 4); i++) {
    await sleep(200);
    up =
      up ||
      (await fetch(RPC, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_chainId", params: [] }) })
        .then((r) => r.ok)
        .catch(() => false));
  }
  if (!up || keys.length < 4) {
    console.error(`anvil failed to start properly (rpc=${up}, keys=${keys.length}) — is \`anvil\` on PATH? is port 8546 free?`);
    process.exit(1);
  }
  const [deployerKey, agentKey, facilitatorKey, merchantKey] = keys;
  console.log(g(`      anvil up on ${RPC}, 4 wallets loaded`));

  // ------------------------------------------------------------ contracts
  console.log(y("[2/6] deploying paytape stack..."));
  const outDir = join(root, "out");
  if (!existsSync(join(outDir, "SettlementEscrow.sol"))) {
    console.log("      forge build (first run)...");
    await new Promise((resolve, reject) => {
      const p = spawn(bin("forge"), ["build"], { cwd: root, stdio: "inherit" });
      p.on("exit", (code) => (code === 0 ? resolve() : reject(new Error("forge build failed"))));
    });
  }
  const artifact = (name) => JSON.parse(readFileSync(join(outDir, `${name}.sol`, `${name}.json`), "utf8"));

  const { createPublicClient, createWalletClient, http, getContract, getAddress } = await import("viem");
  const anvilChain = { id: 31337, name: "anvil", nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 }, rpcUrls: { default: { http: [RPC] } } };
  const publicClient = createPublicClient({ chain: anvilChain, transport: http(RPC) });
  const deployerAccount = privateKeyToAccount(deployerKey);
  const deployer = createWalletClient({ account: deployerAccount, chain: anvilChain, transport: http(RPC) });

  async function deploy(name, args = [], abi) {
    const art = artifact(name);
    const hash = await deployer.deployContract({ abi: art.abi, bytecode: art.bytecode.object || art.bytecode, args });
    const rec = await publicClient.waitForTransactionReceipt({ hash });
    return rec.contractAddress;
  }

  const usdc = await deploy("MockUSDC");
  const agents = await deploy("AgentRegistry");
  // +1: the escrow deploys right AFTER the registry, and it claims registry
  // authority from its constructor — so predict one nonce ahead.
  const escrowFuture = getContractAddress({ opcode: "create", from: deployerAccount.address, nonce: (await publicClient.getTransactionCount({ address: deployerAccount.address })) + 1 });
  const receipts = await deploy("ReceiptRegistry", [escrowFuture]);
  const escrow = await deploy("SettlementEscrow", [usdc, receipts, WINDOW]);
  if (getAddress(escrow) !== getAddress(escrowFuture)) {
    throw new Error(`escrow address prediction failed: predicted ${escrowFuture}, actual ${escrow}`);
  }
  console.log(g(`      USDC(mock)   ${usdc}`));
  console.log(g(`      Escrow       ${escrow}`));
  console.log(g(`      Receipts     ${receipts}  (soulbound receipt SBTs)`));
  console.log(g(`      Agents       ${agents}`));

  // Publish the deployment for the dashboard (frontend/public/deployments.json).
  // Kept on disk after the demo so `npm run dev` can replay the same addresses.
  mkdirSync(join(root, "frontend", "public"), { recursive: true });
  writeFileSync(
    join(root, "frontend", "public", "deployments.json"),
    JSON.stringify({ network: "eip155:31337", chainId: 31337, rpcUrl: RPC, usdc, agents, receipts, escrow }, null, 2)
  );

  // Seed the agent with 100 test USDC.
  const usdcContract = getContract({ address: usdc, abi: artifact("MockUSDC").abi, client: { public: publicClient, wallet: deployer } });
  const agentAccount = privateKeyToAccount(agentKey);
  await usdcContract.write.mint([agentAccount.address, 100_000_000n]); // 100 USDC
  console.log(g(`      minted 100 USDC to agent ${agentAccount.address}`));

  // Register the merchant (data vendor) as an on-chain agent too.
  const merchantAccount = privateKeyToAccount(merchantKey);
  const merchant = createWalletClient({ account: merchantAccount, chain: anvilChain, transport: http(RPC) });
  const agentsContract = getContract({ address: agents, abi: artifact("AgentRegistry").abi, client: { public: publicClient, wallet: merchant } });
  await agentsContract.write.registerAgent(["data-vendor", `${RPC}`]);

  // ------------------------------------------------------------ services
  console.log(y("[3/6] starting facilitator + paid API..."));
  const childEnv = {
    ...process.env,
    RPC_URL: RPC,
    CHAIN_ID: "31337",
    NETWORK: "eip155:31337",
    AGENT_KEY: agentKey,
    FACILITATOR_KEY: facilitatorKey,
    MERCHANT_KEY: merchantKey,
    ESCROW: escrow,
    RECEIPTS: receipts,
    AGENTS: agents,
    USDC: usdc,
  };
  const fac = spawn("node", [join(here, "facilitator.js")], { env: childEnv, stdio: ["ignore", "pipe", "pipe"] });
  const api = spawn("node", [join(here, "paid-api.js")], { env: childEnv, stdio: ["ignore", "pipe", "pipe"] });
  fac.stdout.on("data", (d) => process.stdout.write(`  ${c("[fac]")} ${d}`));
  api.stdout.on("data", (d) => process.stdout.write(`  ${c("[api]")} ${d}`));
  fac.stderr.on("data", (d) => process.stdout.write(`  ${c("[fac]")} ${d}`));
  api.stderr.on("data", (d) => process.stdout.write(`  ${c("[api]")} ${d}`));

  let healthy = false;
  for (let i = 0; i < 50 && !healthy; i++) {
    await sleep(200);
    healthy = await fetch("http://127.0.0.1:8080/health").then((r) => r.ok).catch(() => false);
  }
  if (!healthy) throw new Error("facilitator did not become healthy");
  await fetch("http://127.0.0.1:8090/data/weather").catch(() => {});
  console.log(g("      facilitator :8080  paid-api :8090  ready"));

  // ----------------------------------------------------------- MCP agent
  console.log(y("[4/6] launching MCP server (agent wallet) and driving a real session..."));
  const { McpClient } = await import("./mcp-client.js");
  const mcp = new McpClient("node", [join(here, "mcp-server.js")], {
    ...childEnv,
    PAYTAPE_QUIET: "1",
  });
  await mcp.initialize();
  const tools = await mcp.listTools();
  console.log(g(`      MCP handshake ok — ${tools.tools.length} tools: ${tools.tools.map((t) => t.name).join(", ")}`));

  const show = async (label, name, args) => {
    const res = await mcp.callTool(name, args);
    const body = res?.content?.[0]?.text || JSON.stringify(res);
    console.log(`\n${c(`  agent > ${label}`)}`);
    console.log(body.split("\n").map((l) => `    ${l}`).join("\n"));
    return body;
  };

  await show("wallet_status", "wallet_status", {});
  await show("agent_register('explorer-agent')", "agent_register", { name: "explorer-agent", endpoint: "stdio://demo" });

  // Payment 1 — happy path: pay, funds land in escrow, receipt + SBT minted.
  await show("x402_fetch(weather feed — pays 0.01 USDC)", "x402_fetch", { url: "http://127.0.0.1:8090/data/weather" });

  // Payment 2 — the agent gets garbage and self-advocates with a dispute.
  await show("x402_fetch(crypto feed)", "x402_fetch", { url: "http://127.0.0.1:8090/data/crypto" });
  const receiptsBody = await show("receipts_list", "receipts_list", {});
  const receiptIds = [...receiptsBody.matchAll(/\b(0x[0-9a-f]{64})\b/g)].map((m) => m[1]);
  const cryptoReceipt = receiptIds[receiptIds.length - 1];
  await show("dispute_payment(crypto feed returned garbage)", "dispute_payment", {
    receipt_id: cryptoReceipt,
    reason: "crypto feed returned a weather snapshot — wrong resource",
  });

  // ------------------------------------------------------------- resolve
  console.log(y("\n[5/6] arbiter resolves the dispute (refund the agent)..."));
  const escrowContract = getContract({ address: escrow, abi: artifact("SettlementEscrow").abi, client: { public: publicClient, wallet: deployer } });
  const refundTx = await escrowContract.write.resolve([cryptoReceipt, true]);
  await publicClient.waitForTransactionReceipt({ hash: refundTx });
  console.log(g(`      resolve(tx: ${refundTx}) -> agent refunded 0.01 USDC`));

  await show("receipts_list (final state)", "receipts_list", {});
  await show("reputation_of(agent)", "reputation_of", { address: agentAccount.address });
  mcp.kill();

  // -------------------------------------------------------------- report
  console.log(y("[6/6] wrap-up"));
  const [score, rep] = await publicClient.readContract({
    address: receipts,
    abi: artifact("ReceiptRegistry").abi,
    functionName: "reputationOf",
    args: [agentAccount.address],
  });
  const locked = await publicClient.readContract({ address: escrow, abi: artifact("SettlementEscrow").abi, functionName: "lockedAmount" });
  console.log(g(`      escrow locked: ${Number(locked) / 1e6} USDC (payment 1 waits for the merchant to claim in ${WINDOW}s)`));
  console.log(g(`      agent reputation score: ${score} (settled ${rep.settled}, disputed ${rep.disputed}, refunded-on-vendor: 1)`));
  console.log(g("      merchant can now `claim` payment 1 once the dispute window passes.\n"));

  for (const p of [mcp, fac, api]) p.kill?.();
  anvil.kill();
  process.exit(0);
}

main().catch((err) => {
  console.error("\ndemo failed:", err.stack || err.message || err);
  process.exit(1);
});
