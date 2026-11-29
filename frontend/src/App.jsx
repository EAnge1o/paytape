// paytape dashboard — read-only view over the deployed settlement layer.
// Config comes from public/deployments.json (written by demo.js or the
// testnet deploy script). No wallet needed: everything is public state.
import React, { useEffect, useState } from "react";
import { createPublicClient, http, formatUnits } from "viem";

const STATUS = ["Settled", "Claimed", "Disputed", "Refunded", "Released"];
const STATUS_CLASS = ["settled", "settled", "disputed", "refunded", "released"];

const escrowAbi = [
  {
    name: "Settled",
    type: "event",
    inputs: [
      { name: "receiptId", type: "bytes32", indexed: true },
      { name: "payer", type: "address", indexed: true },
      { name: "payee", type: "address", indexed: true },
      { name: "amount", type: "uint256", indexed: false },
      { name: "disputeDeadline", type: "uint64", indexed: false },
    ],
  },
  {
    name: "lockedAmount",
    type: "function",
    stateMutability: "view",
    inputs: [],
    outputs: [{ type: "uint256" }],
  },
  {
    name: "disputeWindow",
    type: "function",
    stateMutability: "view",
    inputs: [],
    outputs: [{ type: "uint64" }],
  },
  {
    name: "arbiter",
    type: "function",
    stateMutability: "view",
    inputs: [],
    outputs: [{ type: "address" }],
  },
  {
    name: "dealOf",
    type: "function",
    stateMutability: "view",
    inputs: [{ type: "bytes32" }],
    outputs: [
      { type: "address" },
      { type: "address" },
      { type: "uint256" },
      { type: "uint64" },
      { type: "uint64" },
      { type: "uint8" },
    ],
  },
];

const receiptsAbi = [
  {
    name: "getReceipt",
    type: "function",
    stateMutability: "view",
    inputs: [{ type: "bytes32" }],
    outputs: [
      { type: "address" },
      { type: "address" },
      { type: "address" },
      { type: "uint256" },
      { type: "bytes32" },
      { type: "string" },
      { type: "bytes32" },
      { type: "uint64" },
      { type: "uint8" },
    ],
  },
  {
    name: "reputationOf",
    type: "function",
    stateMutability: "view",
    inputs: [{ type: "address" }],
    outputs: [
      { type: "int256" },
      {
        type: "tuple",
        components: [
          { type: "uint256" },
          { type: "uint256" },
          { type: "uint256" },
          { type: "uint256" },
        ],
      },
    ],
  },
  {
    name: "receiptsPaid",
    type: "function",
    stateMutability: "view",
    inputs: [{ type: "address" }],
    outputs: [{ type: "bytes32[]" }],
  },
];

const agentsAbi = [
  {
    name: "listAgents",
    type: "function",
    stateMutability: "view",
    inputs: [
      { type: "uint256" },
      { type: "uint256" },
    ],
    outputs: [
      { type: "address[]" },
      {
        type: "tuple[]",
        components: [
          { type: "string" },
          { type: "string" },
          { type: "uint64" },
          { type: "uint64" },
          { type: "bool" },
        ],
      },
    ],
  },
];

const short = (a) => (a ? `${a.slice(0, 6)}…${a.slice(-4)}` : "—");
const fmtUsdc = (v) => formatUnits(BigInt(v), 6);

export default function App() {
  const [deploy, setDeploy] = useState(null);
  const [client, setClient] = useState(null);
  const [stats, setStats] = useState(null);
  const [feed, setFeed] = useState([]);
  const [leaders, setLeaders] = useState([]);
  const [error, setError] = useState(null);

  useEffect(() => {
    fetch("/deployments.json")
      .then((r) => (r.ok ? r.json() : Promise.reject(new Error("no deployments.json in frontend/public — run the demo or deploy first"))))
      .then(async (cfg) => {
        setDeploy(cfg);
        const pc = createPublicClient({ transport: http(cfg.rpcUrl) });
        setClient(pc);

        const [locked, window_, arbiter, logs] = await Promise.all([
          pc.readContract({ address: cfg.escrow, abi: escrowAbi, functionName: "lockedAmount" }),
          pc.readContract({ address: cfg.escrow, abi: escrowAbi, functionName: "disputeWindow" }),
          pc.readContract({ address: cfg.escrow, abi: escrowAbi, functionName: "arbiter" }),
          pc.getLogs({ address: cfg.escrow, event: escrowAbi[0], fromBlock: 0n, toBlock: "latest" }),
        ]);
        setStats({ locked, window_, arbiter });

        // Receipt feed: settle logs + live status from the registry.
        const feed = await Promise.all(
          logs.slice(-20).map(async (log) => {
            const args = log.args;
            const r = await pc.readContract({
              address: cfg.receipts,
              abi: receiptsAbi,
              functionName: "getReceipt",
              args: [args.receiptId],
            });
            return {
              receiptId: args.receiptId,
              payer: args.payer,
              payee: args.payee,
              amount: args.amount,
              status: r[8],
              resourceUrl: r[5],
              settledAt: Number(r[7]),
            };
          })
        );
        setFeed(feed.reverse());

        // Reputation leaderboard from registered agents.
        const [owners] = await pc.readContract({ address: cfg.agents, abi: agentsAbi, functionName: "listAgents", args: [0n, 50n] });
        const leaders = await Promise.all(
          owners.map(async (addr) => {
            const [score, rep] = await pc.readContract({ address: cfg.receipts, abi: receiptsAbi, functionName: "reputationOf", args: [addr] });
            return { addr, score: Number(score), rep };
          })
        );
        setLeaders(leaders.sort((a, b) => b.score - a.score));
      })
      .catch((e) => setError(String(e.message || e)));
  }, []);

  if (error) {
    return (
      <div className="wrap">
        <header><span className="logo">🧾 paytape</span></header>
        <div className="card empty">
          <h2>No deployment found</h2>
          <p>{error}</p>
          <p className="dim">
            Run <code>cd server && npm run demo</code> (local, spawns anvil) or deploy to a
            testnet — both write <code>frontend/public/deployments.json</code>.
          </p>
        </div>
      </div>
    );
  }

  return (
    <div className="wrap">
      <header>
        <span className="logo">🧾 paytape</span>
        <span className="sub">the receipt layer for the agent economy</span>
        <span className="chain">
          {deploy?.network} · escrow {short(deploy?.escrow)}
        </span>
      </header>

      <section className="grid">
        <div className="card">
          <h3>Escrow</h3>
          <div className="kv">
            <span>locked</span><b>{stats ? fmtUsdc(stats.locked) : "…"} USDC</b>
            <span>dispute window</span><b>{stats ? `${Number(stats.window_)}s` : "…"}</b>
            <span>arbiter</span><b>{stats ? short(stats.arbiter) : "…"}</b>
          </div>
        </div>
        <div className="card">
          <h3>Settlements</h3>
          <div className="kv">
            <span>receipts on-chain</span><b>{feed.length}</b>
            <span>disputed</span><b>{feed.filter((f) => f.status === 2).length}</b>
            <span>refunded</span><b>{feed.filter((f) => f.status === 3).length}</b>
          </div>
        </div>
        <div className="card wide">
          <h3>Reputation leaderboard</h3>
          {leaders.length === 0 && <p className="dim">No registered agents yet.</p>}
          <table>
            <thead><tr><th>agent</th><th>score</th><th>settled</th><th>claimed</th><th>disputed</th><th>refunded</th></tr></thead>
            <tbody>
              {leaders.map((l) => (
                <tr key={l.addr}>
                  <td className="mono">{short(l.addr)}</td>
                  <td className={l.score < 0 ? "neg" : "pos"}>{l.score}</td>
                  <td>{Number(l.rep[0])}</td>
                  <td>{Number(l.rep[1])}</td>
                  <td>{Number(l.rep[2])}</td>
                  <td>{Number(l.rep[3])}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
        <div className="card wide">
          <h3>Receipt feed</h3>
          {feed.length === 0 && <p className="dim">No settlements yet — run the demo.</p>}
          <table>
            <thead><tr><th>receipt</th><th>payer</th><th>payee</th><th>amount</th><th>status</th><th>resource</th></tr></thead>
            <tbody>
              {feed.map((f) => (
                <tr key={f.receiptId}>
                  <td className="mono">{short(f.receiptId)}</td>
                  <td className="mono">{short(f.payer)}</td>
                  <td className="mono">{short(f.payee)}</td>
                  <td>{fmtUsdc(f.amount)} USDC</td>
                  <td><span className={`badge ${STATUS_CLASS[f.status]}`}>{STATUS[f.status]}</span></td>
                  <td className="mono dim">{f.resourceUrl}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </section>

      <footer className="dim">
        Read-only view of public on-chain state · disputes & claims are contract calls · MIT
      </footer>
    </div>
  );
}
