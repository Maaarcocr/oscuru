// End-to-end check against a local server started with `npx cf dev --mode test --port 8787`, which
// trusts the test certificate authority used to sign fake App Store data and sends model requests
// to the fake AI Gateway this script runs on port 8788:
//   node test/e2e.mjs [base URL, default http://127.0.0.1:8787]
// Walks who someone is, buying credits, spending them on the assistant, refunds, and an answer the
// app stopped reading.
import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { createServer } from "node:http";
import { appTransaction, notification, payloadOf, purchase, signJWS } from "./apple-signer.mjs";

const base = process.argv[2] ?? "http://127.0.0.1:8787";
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// The fake gateway: answers like Anthropic's streaming Messages API, and keeps what it was sent.
const received = [];
const sse = (type, data) => `event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`;
const gateway = createServer((request, response) => {
  let body = "";
  request.on("data", (chunk) => (body += chunk));
  request.on("end", async () => {
    received.push({ url: request.url, headers: request.headers, body: JSON.parse(body) });
    const slow = body.includes("take your time");
    response.writeHead(200, { "content-type": "text/event-stream" });
    response.write(sse("message_start", { message: { id: "msg_test", model: "claude-sonnet-5-5", usage: { input_tokens: 1000, cache_read_input_tokens: 20_000, cache_creation_input_tokens: 0, output_tokens: 1 } } }));
    response.write(sse("content_block_start", { index: 0, content_block: { type: "text", text: "" } }));
    for (let index = 0; index < (slow ? 8 : 1); index++) {
      response.write(sse("content_block_delta", { index: 0, delta: { type: "text_delta", text: "Warmer. " } }));
      if (slow) await sleep(250);
    }
    response.write(sse("content_block_stop", { index: 0 }));
    response.write(sse("message_delta", { delta: { stop_reason: "end_turn" }, usage: { output_tokens: slow ? 500 : 300 } }));
    response.end(sse("message_stop", {}));
  });
});
await new Promise((resolve) => gateway.listen(8788, "127.0.0.1", resolve));

const someone = String(700_000_000_000_000_000n + BigInt(Date.now()));
const token = appTransaction(someone);
const call = (path, init = {}, bearer = token) =>
  fetch(`${base}${path}`, { ...init, headers: { authorization: `Bearer ${bearer}`, "content-type": "application/json", ...init.headers } });
const post = (path, value, bearer) => call(path, { method: "POST", body: JSON.stringify(value) }, bearer);
const balance = async () => (await (await call("/v1/balance")).json()).balance;
const ask = (words = "Make it warmer.", fields = {}) =>
  post("/v1/messages", { model: "claude-sonnet-5-5", max_tokens: 64_000, stream: true, messages: [{ role: "user", content: words }], ...fields });
const close = (a, b) => assert.ok(Math.abs(a - b) < 1e-9, `${a} is not ${b}`);
// 1,000 input tokens at $2 per million, 20,000 cached at $0.10, 300 output at $10.
const COST = (1000 * 2 + 20_000 * 0.1 + 300 * 10) / 1e6;

try {
  // 1. The models on offer, with no sign-in needed.
  const models = await (await fetch(`${base}/v1/models`)).json();
  assert.deepEqual(models.data.map((model) => model.id), ["claude-sonnet-5-5", "claude-opus-5-5"]);

  // 2. Who someone is: their Apple ID for this app, signed by Apple, and nothing else.
  assert.equal((await fetch(`${base}/v1/balance`)).status, 401, "no app transaction");
  const forger = generateKeyPairSync("ec", { namedCurve: "P-256" }).privateKey;
  assert.equal((await call("/v1/balance", {}, signJWS(payloadOf(token), forger))).status, 401, "a forged app transaction is refused");
  assert.equal((await call("/v1/balance", {}, appTransaction(someone, { bundleId: "com.other.app" }))).status, 401, "another app's");
  assert.equal(await balance(), 0);
  const empty = await ask();
  assert.equal(empty.status, 402, "no credit, no assistant");
  assert.equal((await empty.json()).error.type, "billing_error");

  // 3. Buying credits: only Apple-signed packs for this app count, and each counts once.
  assert.equal((await post("/v1/purchases", { transaction: "not.a.jws" })).status, 400);
  assert.equal((await post("/v1/purchases", { transaction: signJWS(payloadOf(purchase(someone)), forger) })).status, 400, "a forged purchase");
  assert.equal((await post("/v1/purchases", { transaction: purchase(someone, { productId: "com.rudilosso.oscuru.other" }) })).status, 400);
  const pack = purchase(someone);
  const bought = await post("/v1/purchases", { transaction: pack });
  assert.equal(bought.status, 200, await bought.clone().text());
  close((await bought.json()).balance, 2.5);
  close((await (await post("/v1/purchases", { transaction: pack })).json()).balance, 2.5, "sent again, it counts once");

  // 4. Another phone with the same Apple ID has the same credits: its app transaction names the same download.
  const otherPhone = appTransaction(someone, { deviceVerificationNonce: "another-phone" });
  assert.notEqual(otherPhone, token);
  close((await (await call("/v1/balance", {}, otherPhone)).json()).balance, 2.5);

  // 5. Only what Oscuru prices goes through.
  for (const [what, fields] of [
    ["a model it does not offer", { model: "claude-fable-5-2" }],
    ["fast mode", { speed: "fast" }],
    ["a server tool", { tools: [{ type: "web_search_20260209", name: "web_search" }] }],
    ["an answer that is not streamed", { stream: false }],
  ]) {
    assert.equal((await ask("Make it warmer.", fields)).status, 400, what);
  }
  assert.equal(received.length, 0, "nothing refused reached the gateway");

  // 6. Asking the assistant: the answer streams through, then what it cost and the balance left.
  const answer = await call("/v1/messages", {
    method: "POST",
    headers: { "anthropic-beta": "thinking-binding-controls-2026-08-01, fast-mode-2026-02-01" },
    body: JSON.stringify({
      model: "claude-sonnet-5-5", max_tokens: 64_000, stream: true, messages: [{ role: "user", content: "Make it warmer." }],
      tools: [{ name: "execute_edit_script", description: "Runs a script.", input_schema: { type: "object" } }],
    }),
  });
  assert.equal(answer.status, 200, await answer.clone().text());
  const events = await answer.text();
  assert.match(events, /event: message_start/);
  assert.match(events, /"text":"Warmer. "/);
  const charge = JSON.parse(/event: charge\ndata: (.*)\n\n$/.exec(events)[1]);
  close(charge.cost, COST);
  close(charge.balance, 2.5 - COST);
  close(await balance(), 2.5 - COST);
  const sent = received.at(-1);
  assert.equal(sent.url, "/anthropic/v1/messages");
  assert.equal(sent.headers["cf-aig-authorization"], "Bearer test-gateway-token");
  assert.equal(sent.headers["cf-aig-collect-log-payload"], "false");
  assert.deepEqual(JSON.parse(sent.headers["cf-aig-metadata"]), { account: someone });
  assert.equal(sent.headers.authorization, undefined, "the app transaction stays with the server");
  assert.equal(sent.headers["x-api-key"], undefined, "the gateway holds the Anthropic key");
  assert.equal(sent.headers["anthropic-beta"], "thinking-binding-controls-2026-08-01", "only the beta features that change nothing about the price");
  assert.equal(sent.body.messages[0].content, "Make it warmer.");

  // 7. An answer the app stops reading is still charged in full: the server reads it to the end.
  const before = await balance();
  const slow = await ask("take your time");
  const reader = slow.body.getReader();
  await reader.read();
  await reader.cancel();
  let after = before;
  for (let tries = 0; tries < 40 && after === before; tries++) {
    await sleep(250);
    after = await balance();
  }
  close(after, before - (1000 * 2 + 20_000 * 0.1 + 500 * 10) / 1e6);

  // 8. A refund takes the credit back; the balance can go below zero, and then the assistant waits for more.
  const notify = (signedPayload) => fetch(`${base}/apple/notifications`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ signedPayload }) });
  assert.equal((await notify(signJWS({ notificationType: "REFUND" }, forger))).status, 400, "unsigned notifications are refused");
  const refunded = purchase(someone, { transactionId: payloadOf(pack).transactionId, revocationDate: Date.now() });
  assert.equal((await notify(notification("REFUND", refunded))).status, 200);
  close(await balance(), after - 2.5);
  assert.equal((await ask()).status, 402);
  assert.equal((await notify(notification("REFUND_REVERSED", pack))).status, 200);
  close(await balance(), after);

  // 8b. A refund whose record leaves out the Apple ID is still matched, by the purchase the app sent.
  const anonymous = purchase(someone, { transactionId: payloadOf(pack).transactionId, appTransactionId: undefined, revocationDate: Date.now() });
  assert.equal((await notify(notification("REFUND", anonymous))).status, 200);
  close(await balance(), after - 2.5);
  assert.equal((await notify(notification("REFUND_REVERSED", purchase(someone, { transactionId: payloadOf(pack).transactionId, appTransactionId: undefined })))).status, 200);
  close(await balance(), after);

  // 9. A purchase Apple reports counts even if the app never sent it; sent later, it still counts once.
  const missed = purchase(someone, { productId: "com.rudilosso.oscuru.credits.500" });
  assert.equal((await notify(notification("ONE_TIME_CHARGE", missed))).status, 200);
  close(await balance(), after + 5);
  close((await (await post("/v1/purchases", { transaction: missed })).json()).balance, after + 5);

  // 10. Notifications about anything else are acknowledged, so Apple stops sending them.
  assert.equal((await notify(notification("TEST", purchase(someone, { productId: "com.other" })))).status, 200);

  console.log("End-to-end: all good.");
} finally {
  gateway.close();
}
