<div align="center">

# 🧾 paytape

**The receipt layer for the agent economy.**

*AI agents pay over x402 — paytape makes every payment provable, disputable, and reputation-bearing.*

`Solidity · Foundry · x402 v2 · EIP-3009 · MCP`

</div>

---

## The problem

[x402](https://x402.org) lets AI agents pay for APIs with stablecoins: the server answers `402`, the agent signs an EIP-3009 (USDC) authorization, a facilitator broadcasts it. Payment done.

But once the facilitator broadcasts, **the agent has zero recourse**:

- ❌ no proof of what was paid for or what was delivered
- ❌ no way to get a refund when the resource is garbage
- ❌ no persistent reputation — a merchant that rips off agents keeps selling
- ❌ and conversely: a reliable merchant has no way to *prove* it is reliable

Humans get chargebacks and reviews. Agents get nothing.

## What paytape adds

paytape routes the **same signed x402 authorization** into an on-chain settlement layer instead of a direct transfer:

```
                       ┌──────────────────────────────────────────────────────────┐
                       │                     vanilla x402                          │
   agent signs EIP-3009 ─► facilitator broadcasts ─► payTo merchant ─► done. final. no recourse
                       └──────────────────────────────────────────────────────────┘

                       ┌──────────────────────────────────────────────────────────┐
                       │                     paytape (this repo)                   │
   agent signs EIP-3009 ─► facilitator broadcasts ─► SettlementEscrow              │
                            (to = escrow is signed into the auth,                  │
                             amount is immutable, gas is the only lever)           │
                                   │                                               │
                                   ▼                                               │
                        ┌─ ReceiptRegistry ──────────────┐                          │
                        │  • immutable on-chain receipt  │                          │
                        │  • soulbound receipt SBT ──────┼──► agent reputation      │
                        │  • status: Settled → Claimed / │                          │
                        │    Disputed → Refunded|Released│                          │
                        └────────────────────────────────┘                          │
                                   │                                               │
                        disputeWindow ─► payer can dispute                                  │
                                        ─► arbiter resolves (refund / release)             │
                                        ─► or payee claims after the window                │
                       └──────────────────────────────────────────────────────────┘
```

**The payer's signature fixes `to = escrow` and the exact amount.** The facilitator — who in paytape is fully permissionless, like x402's — can only relay; it cannot redirect funds, inflate the price, or skip the receipt.

### What you get

| Layer | Contract | What it does |
|---|---|---|
| Identity | `AgentRegistry` | on-chain agent identities (name + endpoint), ERC-8004 spirit |
| Ledger | `ReceiptRegistry` | immutable receipts + **soulbound** receipt NFTs (SBT) + on-chain reputation scores |
| Settlement | `SettlementEscrow` | trust-minimized escrow: dispute window, arbiter resolution, refund or release |
| Protocol | `IEIP3009` | the exact primitive x402's `exact` scheme builds on (USDC-compatible) |

Plus a **zero-dependency TypeScript stack**:

- `facilitator.js` — spec-shaped x402 `/verify` + `/settle`; a pure broadcaster that pays gas
- `mcp-server.js` — a hand-rolled MCP server (JSON-RPC over stdio, no SDK) giving **any coding agent** an x402 wallet: `x402_fetch`, `wallet_status`, `receipts_list`, `reputation_of`, `agent_register`, `dispute_payment`
- `paid-api.js` — a per-call paid resource server implementing the full 402 dance
- `demo.js` — the entire lifecycle in one command

## Quickstart

```bash
# contracts — 56 tests, all green
forge test -vvv
forge coverage   # ~97% statement coverage on src/

# end-to-end demo (spawns anvil, deploys, drives a real MCP agent session)
cd server && npm install && npm run demo
```

### What the demo prints (abridged, real output)

```
  agent > x402_fetch(weather feed — pays 0.01 USDC)
    RESOURCE (HTTP 200):
    {"topic":"weather","servedAt":"...","note":"Simulated forecast: 21C, partly cloudy..."}
    SETTLEMENT (via paytape escrow):
      receiptId : 0xf8fd0284d5b57b403fdbab124a051529796de22c2a4e3bb0090b4ce53d129e8e
      tx        : 0x3c14d51be85de8026a1f43026c6a0b697d62662fc91e42b1b1cda6e259b6b593

  agent > dispute_payment("crypto feed returned garbage")
    Funds frozen until the arbiter resolves.

  [arbiter] resolve(...) -> agent refunded 0.01 USDC

  agent > reputation_of(agent)
    score -1 (settled 2, claimed 0, disputed 1, refunded 0)
```

The merchant's funds sit in escrow for the dispute window, then `claim`. A disputed payment freezes; the arbiter refunds the payer or releases to the payee. The SBT receipt survives either way with its honest final status — history is not erased.

## Why it wins

1. **Rides the biggest wave, doesn't fight it.** x402 is the dominant agentic payment rail in 2026 (Google AP2 uses it as its crypto leg; AWS, Stripe, Cloudflare, Vercel all ship it). paytape is a *compatible* extension, not a competing protocol.
2. **Trust-minimized by construction.** Escrow verifies the EIP-3009 signature itself on-chain; the relayer is permissionless and powerless. No new trust assumptions beyond the arbiter.
3. **The MCP integration is the wedge.** Any Claude/Cursor/agent session can gain a paying wallet by adding one MCP server entry — adoption is a config line, not an integration project.
4. **Reputation is soulbound.** Receipt NFTs cannot be sold or transferred, so an agent's payment history is unforgeable and unbuyable.
5. **Zero-dependency discipline.** No OpenZeppelin, no MCP SDK, no HTTP framework — the whole stack is hand-rolled, audited-by-reading, and covered by 56 tests including handler-based invariants (`escrow balance == lockedAmount`, `supply == settles`, ghost accounting).

## Architecture

```
paytape/
├── src/                    # Solidity (Foundry)
│   ├── SettlementEscrow.sol   # escrow + dispute lifecycle
│   ├── ReceiptRegistry.sol    # receipts + soulbound SBT + reputation
│   ├── AgentRegistry.sol      # agent identities
│   └── IEIP3009.sol           # USDC-compatible transfer authorization
├── script/Deploy.s.sol     # deterministic deploy (CREATE2-cycle-free via claimAuthority)
├── test/                   # unit + fuzz + invariant (handler-based)
├── server/                 # zero-dependency TypeScript (plain ESM Node)
│   ├── src/x402.js            # x402 v2 protocol primitives (base64url, EIP-712)
│   ├── src/facilitator.js     # /verify + /settle broadcaster
│   ├── src/paid-api.js        # 402-charging resource server
│   ├── src/mcp-server.js      # MCP tools for coding agents
│   └── src/demo.js            # full lifecycle in one command
└── frontend/               # Vite + React + viem read-only dashboard
```

## x402 compatibility

paytape implements **x402 v2**:

- headers `PAYMENT-REQUIRED` / `PAYMENT-SIGNATURE` / `PAYMENT-RESPONSE` (base64url JSON)
- scheme `exact`, `assetTransferMethod: eip3009`, CAIP-2 network ids (`eip155:84532` on Base Sepolia)
- EIP-3009 `TransferWithAuthorization` with the USDC EIP-712 domain (`"USD Coin"` / `"2"`)

The one deliberate difference: `payTo` is the escrow, not the merchant. Everything else a vanilla x402 client does works unchanged — a client that ignores `PAYMENT-RESPONSE` still gets its resource.

## Threat model

| Actor | Powers | Cannot |
|---|---|---|
| Payer (agent) | signs authorization, disputes inside window | get refunded outside the window without arbiter |
| Facilitator / anyone | broadcast `settle`, pay gas | change amount (signed), change destination (`to` must be escrow), skip the receipt, replay (nonce) |
| Merchant (payee) | claim after window | touch funds of a disputed deal, self-claim early |
| Arbiter | resolve disputes (refund / release) | resolve un-disputed deals, touch funds directly |

Known limitation (v1, by design): the arbiter is a trusted role set by the escrow owner. A reputation-staked or multi-sig arbiter is the obvious v2.

## Deploying to Base Sepolia

```bash
export BASE_SEPOLIA_RPC_URL=https://sepolia.base.org
export PRIVATE_KEY=0x...            # funded testnet key (never commit)
export DISPUTE_WINDOW=3600          # seconds
forge script script/Deploy.s.sol --rpc-url base_sepolia --broadcast --verify
```

Then point `server/.env` at the printed addresses (see `.env.example`).

## Testing

```text
SettlementEscrowTest   22 tests — settle/claim/dispute/resolve + 8 adversarial paths
ReceiptRegistryTest    13 tests — soulbound enforcement, transitions, reputation math
AgentRegistryTest       8 tests — identity lifecycle + paging
EscrowInvariantTest     4 invariants × 128 runs × 128 depth — handler-driven lifecycles
                        (balance==lockedAmount, ghost accounting, supply==settles)
```

Invariants hold under random interleavings of settle → claim → dispute → resolve with time warps, replay attempts and 3 concurrent payers.

## License

MIT
