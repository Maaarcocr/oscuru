// End-to-end check against a local server started with `npx cf dev --mode test --port 8787`, which
// trusts the test certificate authority used to sign fake App Store data and passes model requests on
// (and asks for their logs) to the fake Cloudflare API this script runs on port 8788:
//   node test/e2e.mjs [base URL, default http://127.0.0.1:8787]
// Walks who someone is, the credit everyone starts with, buying credits, spending them on the assistant, the
// gateway saying no, refunds, and an answer the app stopped reading; then the same for a Google account on Android,
// with a fake of Google's sign-in certificates, OAuth and Play Developer API on the same port.
import assert from "node:assert/strict";
import { createHash, createPublicKey, generateKeyPairSync, randomUUID, sign, verify } from "node:crypto";
import { TEST_SERVICE_ACCOUNT } from "./google-test-service-account.ts";
import { createServer } from "node:http";
import { appTransaction, notification, payloadOf, purchase, signJWS } from "./apple-signer.mjs";

const base = process.argv[2] ?? "http://127.0.0.1:8787";
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// The fake Cloudflare API: the Responses endpoint streams the events OpenAI's Responses format sends and names
// the request's log entry in a header; AI Gateway's Logs API has the entry, with its cost, only once the answer
// has ended and a moment has passed, as the real gateway writes it. Words in the request make it answer as the
// gateway does when it says no.
const received = [];
const logged = new Map(); // log id → { cost, asked }
const event = (data) => `event: ${data.type}\ndata: ${JSON.stringify(data)}\n\n`;
const refusals = {
  "our credit is gone": [402, { errors: [{ code: 2052, message: "Insufficient unified billing balance for this request. Your available balance is $0.01." }] }],
  "over the spend limit": [429, { errors: [{ code: 2061, message: "Spend limit exceeded for this gateway" }] }],
  "a bad request": [400, { errors: [{ code: 7003, message: "Model execution failed (User Input Error): tools.0: invalid schema" }] }],
};
// Google: the key it signs ID tokens with (its certificates list it), the Play purchases it knows by token, and
// the purchases it has voided.
const google = generateKeyPairSync("rsa", { modulusLength: 2048 });
const googleKid = "test-key-1";
const playPurchases = new Map();
const playVoided = [];
const serviceKey = createPublicKey(JSON.parse(TEST_SERVICE_ACCOUNT).private_key);
const PLAY = "/google/androidpublisher/v3/applications/com.rudilosso.oscuru/purchases";
function fakeGoogle(request, response, body) {
  const json = (status, value) => response.writeHead(status, { "content-type": "application/json", "cache-control": "public, max-age=60" }).end(JSON.stringify(value));
  const url = new URL(request.url, "http://localhost");
  if (url.pathname === "/google/oauth2/v3/certs") return json(200, { keys: [{ ...google.publicKey.export({ format: "jwk" }), kid: googleKid, alg: "RS256", use: "sig" }] });
  if (url.pathname === "/google/token") {
    // The service account's assertion must be signed with its key, for Play's scope.
    const assertion = new URLSearchParams(body).get("assertion") ?? "";
    const [header, claims, signature] = assertion.split(".");
    const good = verify("sha256", Buffer.from(`${header}.${claims}`), serviceKey, Buffer.from(signature ?? "", "base64url"));
    const scope = JSON.parse(Buffer.from(claims ?? "", "base64url").toString() || "{}").scope;
    if (!good || scope !== "https://www.googleapis.com/auth/androidpublisher") return json(401, { error: "invalid_grant" });
    return json(200, { access_token: "play-access", expires_in: 3600, token_type: "Bearer" });
  }
  if (request.headers.authorization !== "Bearer play-access") return json(401, { error: { code: 401 } });
  const bought = /^\/google\/androidpublisher\/v3\/applications\/com\.rudilosso\.oscuru\/purchases\/productsv2\/tokens\/([^/]+)$/.exec(url.pathname);
  if (bought) {
    const found = playPurchases.get(decodeURIComponent(bought[1]));
    return found ? json(200, found) : json(400, { error: { code: 400, message: "Invalid Value" } });
  }
  if (url.pathname === `${PLAY}/voidedpurchases`) return json(200, { voidedPurchases: playVoided.filter((voided) => Number(voided.voidedTimeMillis) >= Number(url.searchParams.get("startTime"))) });
  return json(404, {});
}

const gateway = createServer((request, response) => {
  if (request.url.startsWith("/google/")) {
    let body = "";
    request.on("data", (part) => (body += part));
    request.on("end", () => fakeGoogle(request, response, body));
    return;
  }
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
    const answer = { id: "resp-test", model: "gpt-6.2-sol", status: "in_progress", output: [] };
    response.write(event({ type: "response.created", response: answer }));
    for (let index = 0; index < pieces; index++) {
      response.write(event({ type: "response.output_text.delta", item_id: "msg-test", output_index: 0, content_index: 0, delta: "Warmer. " }));
      if (slow) await sleep(250);
    }
    const words = { type: "message", id: "msg-test", role: "assistant", status: "completed", content: [{ type: "output_text", text: "Warmer. ".repeat(pieces) }] };
    response.write(event({ type: "response.output_item.done", output_index: 0, item: words }));
    response.end(event({ type: "response.completed", response: { ...answer, status: "completed", output: [words], usage: { input_tokens: 21_000, output_tokens: slow ? 500 : 300 } } }));
    // What Cloudflare works out the request cost, at its prices: the server knows none.
    logged.get(id).cost = body.includes("use up the starting credit") ? STARTING : slow ? 0.009 : 0.007;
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
const notify = (signedPayload) => fetch(`${base}/apple/notifications`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ signedPayload }) });
// What the server puts in front of it.
const settings = { model: "custom/oscuru", store: false, include: ["reasoning.encrypted_content"], prompt_cache_options: { mode: "implicit" } };
const close = (a, b) => assert.ok(Math.abs(a - b) < 1e-9, `${a} is not ${b}`);
// What the fake gateway logs a request as costing.
const COST = 0.007;
// What every Apple ID starts with, in US dollars: the test mode's 50 credits (STARTING_CREDITS in cloudflare.config.ts).
const STARTING = 0.5;

try {

  // 2. Who someone is: their Apple ID for this app, signed by Apple, and nothing else.
  assert.equal((await fetch(`${base}/v1/balance`)).status, 401, "no app transaction");
  const forger = generateKeyPairSync("ec", { namedCurve: "P-256" }).privateKey;
  assert.equal((await call("/v1/balance", {}, signJWS(payloadOf(token), forger))).status, 401, "a forged app transaction is refused");
  assert.equal((await call("/v1/balance", {}, appTransaction(someone, { bundleId: "com.other.app" }))).status, 401, "another app's");

  // 2b. An Apple ID's first request gives it its starting credit, spent like any other; once it is gone, the
  // assistant waits for more.
  close(await balance(), STARTING);
  const first = await ask("use up the starting credit");
  assert.equal(first.status, 200, await first.clone().text());
  assert.match(await first.text(), /"type":"charge"/);
  close(await balance(), 0);
  const empty = await ask();
  assert.equal(empty.status, 402, "no credit, no assistant");
  assert.equal((await empty.json()).error.type, "billing_error");

  // 2c. An Apple ID Oscuru already knows (here, by a purchase Apple reported before its first request) gets none.
  const known = `${someone}1`;
  assert.equal((await notify(notification("ONE_TIME_CHARGE", purchase(known)))).status, 200);
  close((await (await call("/v1/balance", {}, appTransaction(known))).json()).balance, 2.5, "the pack alone");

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
  close((await (await call("/v1/balance", {}, otherPhone)).json()).balance, 2.5, "and no second starting credit");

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

  // Only the Responses endpoint is served.
  assert.equal((await fetch(`${base}/v1/models`)).status, 404);
  assert.equal((await post("/v1/chat/completions", { messages: [] })).status, 404);
  assert.equal(received.length, before5, "nothing refused reached the gateway");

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

  // 10. Android: someone signs in with Google. Their ID token, signed by Google for Oscuru's web client ID, is traded
  // for a session token; their Google account starts with the same credit, and is an account of its own.
  const sub = String(100_000_000_000_000_000n + BigInt(Date.now()));
  const idToken = (claims = {}, key = google.privateKey, kid = googleKid) => {
    const now = Math.floor(Date.now() / 1000);
    const input = `${Buffer.from(JSON.stringify({ alg: "RS256", kid, typ: "JWT" })).toString("base64url")}.${Buffer.from(
      JSON.stringify({ iss: "https://accounts.google.com", aud: "oscuru-test.apps.googleusercontent.com", sub, email: "someone@example.com", iat: now, exp: now + 3600, ...claims }),
    ).toString("base64url")}`;
    return `${input}.${sign("sha256", Buffer.from(input), key).toString("base64url")}`;
  };
  const signIn = (token) => fetch(`${base}/v1/google/session`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ idToken: token }) });
  const stranger = generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey;
  assert.equal((await signIn(idToken({}, stranger))).status, 401, "an ID token Google did not sign");
  assert.equal((await signIn(idToken({ aud: "another-app.apps.googleusercontent.com" }))).status, 401, "another app's");
  assert.equal((await signIn(idToken({ exp: Math.floor(Date.now() / 1000) - 3600 }))).status, 401, "an expired one");
  assert.equal((await signIn(idToken({ iss: "https://evil.example.com" }))).status, 401, "not from Google");
  const signedIn = await signIn(idToken());
  assert.equal(signedIn.status, 200, await signedIn.clone().text());
  const session = await signedIn.json();
  assert.match(session.token, /^oscuru-session\./);
  assert.equal(session.account, `google:${sub}`);
  close(session.balance, STARTING);
  const asGoogle = (path, init) => call(path, init, session.token);
  const googleBalance = async (bearer = session.token) => (await (await call("/v1/balance", {}, bearer)).json()).balance;
  close(await googleBalance(), STARTING);
  assert.equal((await call("/v1/balance", {}, "oscuru-session.made-up")).status, 401, "a session the server never gave");

  // 10b. A new phone: signing in again gives another session for the same account, and no second starting credit.
  const again = await (await signIn(idToken())).json();
  assert.notEqual(again.token, session.token);
  close(again.balance, STARTING);

  // 10c. Asking the assistant is charged to the Google account, tagged with it.
  const googleAnswer = await asGoogle("/v1/responses", { method: "POST", body: JSON.stringify(written()) });
  assert.equal(googleAnswer.status, 200, await googleAnswer.clone().text());
  await googleAnswer.text();
  assert.deepEqual(JSON.parse(received.at(-1).headers["cf-aig-metadata"]), { account: `google:${sub}` });
  close(await googleBalance(), STARTING - COST);

  // 11. Buying credits on Google Play: the app sends the purchase token, and the server asks Play about it. Only a
  // pack, paid for, and bought by this account (the app names it, hashed, as the obfuscated account ID) counts, once.
  const obfuscated = createHash("sha256").update(`google:${sub}`).digest("hex");
  const playRecord = (fields = {}) => ({
    kind: "androidpublisher#productPurchaseV2",
    orderId: `GPA.${randomUUID()}`,
    obfuscatedExternalAccountId: obfuscated,
    purchaseCompletionTime: new Date().toISOString(),
    purchaseStateContext: { purchaseState: "PURCHASED" },
    testPurchaseContext: { fopType: "TEST" },
    acknowledgementState: "ACKNOWLEDGEMENT_STATE_PENDING",
    productLineItem: [{ productId: "com.rudilosso.oscuru.credits.500", productOfferDetails: { quantity: 1, consumptionState: "CONSUMPTION_STATE_YET_TO_BE_CONSUMED" } }],
    ...fields,
  });
  const buyOnPlay = (token) => asGoogle("/v1/purchases", { method: "POST", body: JSON.stringify({ transaction: token }) });
  playPurchases.set("pending", playRecord({ purchaseStateContext: { purchaseState: "PENDING" } }));
  playPurchases.set("someone-elses", playRecord({ obfuscatedExternalAccountId: "0".repeat(64) }));
  playPurchases.set("other-product", playRecord({ productLineItem: [{ productId: "com.other.coins" }] }));
  for (const token of ["unknown", "pending", "someone-elses", "other-product"]) assert.equal((await buyOnPlay(token)).status, 400, token);
  const playPack = playRecord();
  playPurchases.set("play-token-1", playPack);
  const playBought = await buyOnPlay("play-token-1");
  assert.equal(playBought.status, 200, await playBought.clone().text());
  close((await playBought.json()).balance, STARTING - COST + 5);
  close((await (await buyOnPlay("play-token-1")).json()).balance, STARTING - COST + 5, "sent again, it counts once");
  close(await googleBalance(again.token), STARTING - COST + 5, "the other phone has it too");
  close(await balance(), after + 5, "the Apple ID's credits are its own");

  // 12. A Play refund takes the credit back the next time the hourly check runs.
  playVoided.push({ purchaseToken: "play-token-1", orderId: playPack.orderId, voidedTimeMillis: String(Date.now()), voidedSource: 1, voidedReason: 1 });
  const scheduled = await fetch(`${base}/cdn-cgi/local/scheduled`);
  assert.equal(scheduled.status, 200, `the hourly check ran: ${await scheduled.text()}`);
  close(await googleBalance(), STARTING - COST);

  console.log("End-to-end: all good.");
} finally {
  gateway.close();
}
