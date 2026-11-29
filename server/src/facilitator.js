// paytape x402 facilitator — POST /verify and POST /settle.
//
// In vanilla x402 the facilitator moves funds straight to the merchant. In
// paytape the facilitator is a pure broadcaster: it relays the payer's
// EIP-3009 authorization into SettlementEscrow.settle(...). The contract
// verifies the signature itself, so the facilitator cannot change the amount
// or the destination — it only pays the gas.
import { createServer } from "node:http";
import { config, requireContracts } from "./env.js";
import { clients, escrowSettle, usdcAbi } from "./chain.js";
import { verifyPaymentPayload } from "./x402.js";

requireContracts();

const { publicClient } = clients();

function json(res, status, body) {
  const data = JSON.stringify(body);
  res.writeHead(status, { "content-type": "application/json" });
  res.end(data);
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    let data = "";
    req.on("data", (c) => (data += c));
    req.on("end", () => {
      try {
        resolve(data ? JSON.parse(data) : {});
      } catch (e) {
        reject(new Error("invalid JSON body"));
      }
    });
    req.on("error", reject);
  });
}

const server = createServer(async (req, res) => {
  if (req.url === "/health") {
    try {
      const block = await publicClient.getBlockNumber();
      return json(res, 200, { ok: true, block: String(block), escrow: config.escrow });
    } catch (err) {
      return json(res, 503, { ok: false, error: String(err.message || err).slice(0, 200) });
    }
  }

  if (req.method !== "POST") return json(res, 405, { error: "POST only" });

  try {
    const body = await readBody(req);

    if (req.url === "/verify") {
      const { paymentPayload, paymentRequirements } = body;
      const result = await verifyPaymentPayload({
        publicClient,
        payload: paymentPayload,
        requirements: paymentRequirements,
        escrowAddress: config.escrow,
        token: { authorizationState: true },
      });
      return json(res, 200, result);
    }

    if (req.url === "/settle") {
      const { paymentPayload, paymentRequirements, resourceUrl, resourceHash, payee } = body;
      const auth = paymentPayload?.payload?.authorization;
      if (!auth || !paymentPayload?.payload?.signature) {
        return json(res, 400, { success: false, error: "malformed payment payload" });
      }

      // Re-verify immediately before settling (verify-then-settle race guard).
      const check = await verifyPaymentPayload({
        publicClient,
        payload: paymentPayload,
        requirements: paymentRequirements,
        escrowAddress: config.escrow,
        token: { authorizationState: true },
      });
      if (!check.isValid) {
        return json(res, 200, { success: false, error: check.invalidReason, payer: check.payer });
      }

      const settled = await escrowSettle({
        payerAuth: auth,
        signature: paymentPayload.payload.signature,
        payee: payee || paymentRequirements.payTo,
        resourceUrl: resourceUrl || paymentPayload?.resource?.url || "",
        resourceHash,
      });
      return json(res, 200, {
        success: true,
        transaction: settled.transaction,
        receiptId: settled.receiptId,
        payer: auth.from,
        network: paymentRequirements.network,
      });
    }

    if (req.url === "/health") {
      const block = await publicClient.getBlockNumber();
      return json(res, 200, { ok: true, block: String(block), escrow: config.escrow });
    }

    return json(res, 404, { error: "unknown path" });
  } catch (err) {
    return json(res, 500, { success: false, error: String(err.message || err).slice(0, 300) });
  }
});

server.listen(config.facilitatorPort, () => {
  console.log(`[facilitator] listening on ${config.facilitatorUrl}`);
  console.log(`[facilitator] escrow: ${config.escrow}  (broadcaster only — cannot alter amount/destination)`);
});
