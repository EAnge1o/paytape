// paytape paid-API demo — a resource server that charges per request via x402.
//
// GET /data/<topic>?format=json
//   no payment  -> 402 + PAYMENT-REQUIRED header (price: 0.01 USDC = 10000)
//   valid x402  -> 200 + resource + PAYMENT-RESPONSE header (settlement receipt)
//
// The merchant receives funds only after the escrow dispute window passes
// (or immediately if the arbiter releases). Payment settles THROUGH the
// escrow, which writes the on-chain receipt and mints the soulbound SBT.
import { createServer } from "node:http";
import { keccak256, toBytes } from "viem";
import { config, requireContracts } from "./env.js";
import { paymentRequiredHeader, paymentResponseHeader, buildPaymentRequired, buildPaymentRequirements, unb64u } from "./x402.js";
import { wallet } from "./chain.js";

requireContracts();

const PRICE = 10_000; // 0.01 USDC (6 decimals) per call

const topics = {
  crypto: "Aggregated market snapshot: BTC dominance 52.4%, ETH/BTC 0.041, total3 cap $1.84T.",
  weather: "Simulated forecast: 21C, partly cloudy, wind 12km/h NE, precip 10%.",
  kaggle: "Leaderboard delta: rank 42 -> 39 (+3), top gap 0.0123, 2 overtakes in 24h.",
};

function json(res, status, body, headers = {}) {
  res.writeHead(status, { "content-type": "application/json", ...headers });
  res.end(JSON.stringify(body));
}

const server = createServer(async (req, res) => {
  const url = new URL(req.url, config.paidApiUrl);
  const topic = url.pathname.replace(/^\/data\//, "").split("/")[0];

  if (req.method !== "GET" || !topics[topic]) {
    return json(res, 404, { error: "unknown resource", available: Object.keys(topics) });
  }

  const resourceUrl = `${config.paidApiUrl}/data/${topic}`;
  const requirements = buildPaymentRequirements({
    network: config.network,
    asset: config.usdc,
    amount: PRICE,
    payTo: config.escrow, // <- paytape: payments route into escrow, not to us
    usdcName: config.usdcName,
    usdcVersion: config.usdcVersion,
  });

  const sigHeader = req.headers["payment-signature"];
  if (!sigHeader) {
    // First touch: tell the agent what a payment must look like.
    const required = buildPaymentRequired({
      accepts: [requirements],
      resource: { url: resourceUrl, description: `paytape demo API: ${topic} feed (0.01 USDC per call)`, mimeType: "application/json" },
    });
    return json(
      res,
      402,
      { error: "payment required", accepts: [requirements] },
      { "payment-required": paymentRequiredHeader(required) }
    );
  }

  // Second touch: the agent paid. Verify + settle through the facilitator.
  try {
    const payload = unb64u(sigHeader);
    const bodyText = JSON.stringify({ topic, servedAt: new Date().toISOString(), note: topics[topic] });
    const resourceHash = keccak256(toBytes(bodyText)); // matches contract doc: keccak of delivered body

    // payee = merchant wallet address (the party that can later claim).
    const { wallet: merchantWallet } = await import("./chain.js");
    const { account: merchantAccount } = merchantWallet(config.merchantKey);

    const resp = await fetch(`${config.facilitatorUrl}/settle`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        x402Version: payload.x402Version,
        paymentPayload: payload,
        paymentRequirements: requirements,
        resourceUrl,
        resourceHash,
        payee: merchantAccount.address,
      }),
    });
    const settlement = await resp.json();

    if (!settlement.success) {
      return json(res, 402, { error: "settlement failed", detail: settlement }, {
        "payment-required": paymentRequiredHeader(
          buildPaymentRequired({
            accepts: [requirements],
            resource: { url: resourceUrl, description: `paytape demo API: ${topic} feed`, mimeType: "application/json" },
          })
        ),
      });
    }

    const settlementHeader = paymentResponseHeader({
      success: true,
      transaction: settlement.transaction,
      receiptId: settlement.receiptId,
      network: requirements.network,
      payer: settlement.payer,
      resourceUrl,
      resourceHash,
    });

    return json(res, 200, JSON.parse(bodyText), { "payment-response": settlementHeader });
  } catch (err) {
    return json(res, 500, { error: "settlement error", detail: String(err.message || err).slice(0, 300) });
  }
});

server.listen(config.paidApiPort, () => {
  console.log(`[paid-api] ${config.paidApiUrl}/data/{crypto|weather|kaggle} — 0.01 USDC per call via x402`);
  console.log(`[paid-api] payTo = escrow ${config.escrow} (funds go to escrow, merchant claims after window)`);
});
