// End-to-end check against a local server started with `npx cf dev --mode test --port 8787`, which
// trusts the test certificate authority used to sign fake App Store data and passes model requests on
// (and asks for their logs) to the fake Cloudflare API this script runs on port 8788:
//   node test/e2e.mjs [base URL, default http://127.0.0.1:8787]
// Walks who someone is, buying credits, spending them on the assistant, the gateway saying no, refunds,
// and an answer the app stopped reading.
import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { createServer } from "node:http";
import { appTransaction, notification, payloadOf, purchase, signJWS } from "./apple-signer.mjs";

const base = process.argv[2] ?? "http://127.0.0.1:8787";
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// The fake Cloudflare API: the Responses endpoint streams the events OpenAI's Responses format sends (and the
// Chat Completions endpoint, for TestFlight build 59, its chunks) and names the request's log entry in a header;
// AI Gateway's Logs API has the entry, with its cost, only once the answer has ended and a moment has passed, as
// the real gateway writes it. Words in the request make it answer as the gateway does when it says no.
const received = [];
const logged = new Map(); // log id → { cost, asked }
const chunk = (data) => `data: ${JSON.stringify({ id: "chatcmpl-test", object: "chat.completion.chunk", model: "gpt-6.2-sol", ...data })}\n\n`;
const event = (data) => `event: ${data.type}\ndata: ${JSON.stringify(data)}\n\n`;
const refusals = {
  "our credit is gone": [402, { errors: [{ code: 2052, message: "Insufficient unified billing balance for this request. Your available balance is $0.01." }] }],
  "over the spend limit": [429, { errors: [{ code: 2061, message: "Spend limit exceeded for this gateway" }] }],
  "a bad request": [400, { errors: [{ code: 7003, message: "Model execution failed (User Input Error): tools.0: invalid schema" }] }],
};
const gateway = createServer((request, response) => {
  const log = /^\/client\/v4\/accounts\/test\/ai-gateway\/gateways\/oscuru\/logs\/([^/]+)$/.exec(request.url);
  if (log) {
    const entry = logged.get(log[1]);
    // Not written yet the first time it is asked for.
    if (!entry || entry.asked++ === 0 || entry.cost === undefined) return response.writeHead(404).end("{}");
    response.writeHead(200, { "content-type": "application/json" });
    return response.end(JSON.stringify({ success: true, result: { id: log[1], cost: entry.cost, model: "openai/gpt-6.2-sol", provider: "openai" } }));
  }
  let body = "";
  request.on("data", (part) => (body += part));
  request.on("end", async () => {
    received.push({ url: request.url, headers: request.headers, text: body, body: JSON.parse(body) });
    const refusal = Object.entries(refusals).find(([words]) => body.includes(words));
    if (refusal) {
      response.writeHead(refusal[1][0], { "content-type": "application/json" });
      return response.end(JSON.stringify(refusal[1][1]));
    }
    const slow = body.includes("take your time");
    const id = `log-${received.length}`;
    logged.set(id, { asked: 0 });
    response.writeHead(200, { "content-type": "text/event-stream", "cf-aig-log-id": id });
    const pieces = slow ? 8 : 1;
    if (request.url.endsWith("/ai/v1/responses")) {
      const answer = { id: "resp-test", model: "gpt-6.2-sol", status: "in_progress", output: [] };
      response.write(event({ type: "response.created", response: answer }));
      for (let index = 0; index < pieces; index++) {
        response.write(event({ type: "response.output_text.delta", item_id: "msg-test", output_index: 0, content_index: 0, delta: "Warmer. " }));
        if (slow) await sleep(250);
      }
      const words = { type: "message", id: "msg-test", role: "assistant", status: "completed", content: [{ type: "output_text", text: "Warmer. ".repeat(pieces) }] };
      response.write(event({ type: "response.output_item.done", output_index: 0, item: words }));
      response.end(event({ type: "response.completed", response: { ...answer, status: "completed", output: [words], usage: { input_tokens: 21_000, output_tokens: slow ? 500 : 300 } } }));
    } else {
      for (let index = 0; index < pieces; index++) {
        response.write(chunk({ choices: [{ index: 0, delta: { content: "Warmer. " } }] }));
        if (slow) await sleep(250);
      }
      response.write(chunk({ choices: [{ index: 0, delta: {}, finish_reason: "stop" }] }));
      response.write(chunk({ choices: [], usage: { prompt_tokens: 21_000, completion_tokens: slow ? 500 : 300 } }));
      response.end("data: [DONE]\n\n");
    }
    // What Cloudflare works out the request cost, at its prices: the server knows none.
    logged.get(id).cost = slow ? 0.009 : 0.007;
  });
});
await new Promise((resolve) => gateway.listen(8788, "127.0.0.1", resolve));

const someone = String(700_000_000_000_000_000n + BigInt(Date.now()));
const token = appTransaction(someone);
const call = (path, init = {}, bearer = token) =>
  fetch(`${base}${path}`, { ...init, headers: { authorization: `Bearer ${bearer}`, "content-type": "application/json", ...init.headers } });
const post = (path, value, bearer) => call(path, { method: "POST", body: JSON.stringify(value) }, bearer);
const balance = async () => (await (await call("/v1/balance")).json()).balance;
// What the app sends, as OscuruServer.swift writes it: the conversation in OpenAI's Responses format, and no model.
const written = (words = "Make it warmer.", fields = {}) => ({ input: [{ role: "user", content: [{ type: "input_text", text: words }] }], stream: true, ...fields });
const ask = (words, fields) => post("/v1/responses", written(words, fields));
// What the server puts in front of it.
const settings = { model: "custom/oscuru", store: false, include: ["reasoning.encrypted_content"], prompt_cache_options: { mode: "implicit" } };
const close = (a, b) => assert.ok(Math.abs(a - b) < 1e-9, `${a} is not ${b}`);
// What the fake gateway logs a request as costing.
const COST = 0.007;

try {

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

  // 5. Asking the assistant: the request goes on to Cloudflare as the app wrote it, with the server's settings
  // (the model above all) put in front; the answer streams through, then what Cloudflare logged it as costing and
  // the balance left.
  const tools = [{ type: "function", name: "execute_edit_script", description: "Runs a script.", parameters: { type: "object" } }];
  const app = written("Make it warmer. {braces} “quotes”", { tools, tool_choice: "auto", parallel_tool_calls: false });
  const answer = await post("/v1/responses", app);
  assert.equal(answer.status, 200, await answer.clone().text());
  const events = await answer.text();
  assert.match(events, /"delta":"Warmer. "/);
  assert.match(events, /event: response\.completed/);
  const charge = JSON.parse(/data: (\{"type":"charge".*)\n\n$/.exec(events)[1]);
  close(charge.cost, COST);
  close(charge.balance, 2.5 - COST);
  close(await balance(), 2.5 - COST);
  const sent = received.at(-1);
  assert.equal(sent.url, "/client/v4/accounts/test/ai/v1/responses");
  assert.equal(sent.text, JSON.stringify(settings).slice(0, -1) + "," + JSON.stringify(app).slice(1), "the settings, then the app's own bytes");
  assert.deepEqual(sent.body, { ...settings, ...app });
  assert.equal(Number(sent.headers["content-length"]), Buffer.byteLength(sent.text), "sent with its length, as a request not touched would be");
  assert.equal(sent.headers.authorization, "Bearer test-api-token", "Cloudflare's token, not the app transaction");
  assert.equal(sent.headers["cf-aig-gateway-id"], "oscuru");
  assert.equal(sent.headers["cf-aig-collect-log-payload"], "false", "the photos stay out of the gateway's logs");
  assert.deepEqual(JSON.parse(sent.headers["cf-aig-metadata"]), { account: someone });

  // What is not a JSON object goes nowhere.
  const before5 = received.length;
  assert.equal((await call("/v1/responses", { method: "POST", body: "[1,2,3]" })).status, 400);
  assert.equal(received.length, before5, "nothing refused reached the gateway");

  // TestFlight build 59 asks which model to name, and its Chat Completions requests go on as they come.
  assert.deepEqual(await (await fetch(`${base}/v1/models`)).json(), { data: [{ id: "custom/oscuru", context_window: 200_000 }] });
  const old = { model: "custom/oscuru", messages: [{ role: "user", content: "Make it warmer." }], stream: true, stream_options: { include_usage: true } };
  const chunks = await (await post("/v1/chat/completions", old)).text();
  assert.match(chunks, /"content":"Warmer. "/);
  assert.match(chunks, /data: \{"type":"charge"/);
  assert.equal(received.at(-1).url, "/client/v4/accounts/test/ai/v1/chat/completions");
  assert.equal(received.at(-1).text, JSON.stringify(old), "not opened on the way");
  close(await balance(), 2.5 - 2 * COST);

  // 5b. When the gateway says no, nothing is charged, and what only Oscuru can fix is not put on the person.
  const unchanged = await balance();
  const noCredit = await ask("our credit is gone");
  assert.equal(noCredit.status, 503, "Oscuru's credit with Cloudflare is not the person's");
  assert.doesNotMatch((await noCredit.json()).error.message, /balance|unified/i);
  const limited = await ask("over the spend limit");
  assert.equal(limited.status, 429);
  assert.match((await limited.json()).error.message, /limit/);
  const bad = await ask("a bad request");
  assert.equal(bad.status, 400);
  assert.match((await bad.json()).error.message, /invalid schema/, "what the model's provider said about the request");
  close(await balance(), unchanged);

  // 6. An answer the app stops reading is still charged in full: the server reads it to the end.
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
  close(after, before - 0.009);

  // 7. A refund takes the credit back; the balance can go below zero, and then the assistant waits for more.
  const notify = (signedPayload) => fetch(`${base}/apple/notifications`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ signedPayload }) });
  assert.equal((await notify(signJWS({ notificationType: "REFUND" }, forger))).status, 400, "unsigned notifications are refused");
  const refunded = purchase(someone, { transactionId: payloadOf(pack).transactionId, revocationDate: Date.now() });
  assert.equal((await notify(notification("REFUND", refunded))).status, 200);
  close(await balance(), after - 2.5);
  assert.equal((await ask()).status, 402);
  assert.equal((await notify(notification("REFUND_REVERSED", pack))).status, 200);
  close(await balance(), after);

  // 7b. A refund whose record leaves out the Apple ID is still matched, by the purchase the app sent.
  const anonymous = purchase(someone, { transactionId: payloadOf(pack).transactionId, appTransactionId: undefined, revocationDate: Date.now() });
  assert.equal((await notify(notification("REFUND", anonymous))).status, 200);
  close(await balance(), after - 2.5);
  assert.equal((await notify(notification("REFUND_REVERSED", purchase(someone, { transactionId: payloadOf(pack).transactionId, appTransactionId: undefined })))).status, 200);
  close(await balance(), after);

  // 8. A purchase Apple reports counts even if the app never sent it; sent later, it still counts once.
  const missed = purchase(someone, { productId: "com.rudilosso.oscuru.credits.500" });
  assert.equal((await notify(notification("ONE_TIME_CHARGE", missed))).status, 200);
  close(await balance(), after + 5);
  close((await (await post("/v1/purchases", { transaction: missed })).json()).balance, after + 5);

  // 9. Notifications about anything else are acknowledged, so Apple stops sending them.
  assert.equal((await notify(notification("TEST", purchase(someone, { productId: "com.other" })))).status, 200);

  console.log("End-to-end: all good.");
} finally {
  gateway.close();
}
