import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { test } from "node:test";
import worker from "./index.mjs";

function database() {
  const sqlite = new DatabaseSync(":memory:");
  sqlite.exec(readFileSync(new URL("./schema.sql", import.meta.url), "utf8"));
  const prepare = (sql, parameters = []) => ({
    bind: (...args) => prepare(sql, args),
    first: async () => sqlite.prepare(sql).get(...parameters),
    run: async () => {
      if (/^SELECT/.test(sql)) return { results: sqlite.prepare(sql).all(...parameters), meta: { changes: 0 } };
      return { meta: sqlite.prepare(sql).run(...parameters) };
    },
    all: async () => ({ results: sqlite.prepare(sql).all(...parameters) }),
  });
  return {
    prepare,
    batch: async queries => {
      sqlite.exec("BEGIN");
      try {
        const results = [];
        for (const query of queries) results.push(await query.run());
        sqlite.exec("COMMIT");
        return results;
      } catch (error) {
        sqlite.exec("ROLLBACK");
        throw error;
      }
    },
  };
}

const origin = "https://mymoney.test";
const client = "https://chatgpt.com/oauth/client.json";
const callback = "https://chatgpt.com/connector_platform_oauth_redirect";
const hash = input => createHash("sha256").update(input).digest("base64url");
const key = () => randomBytes(32).toString("base64url");

test("enrollment, PKCE, scoped read, durable request status and revocation", async () => {
  const env = { ORIGIN: origin, DATA_KEY: key(), DB: database() };
  const request = (path, payload, access, headers = {}) => worker.fetch(new Request(origin + path, {
    method: payload === undefined ? "GET" : "POST", body: payload === undefined ? undefined : JSON.stringify(payload),
    headers: { "Content-Type": "application/json", ...(access ? { Authorization: "Bearer " + access } : {}), ...headers },
  }), env);
  const rpc = (name, args, access) => request("/mcp", { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name, arguments: args } }, access);
  const device = key();
  assert.equal((await request("/device/connect", {}, device)).status, 403);
  await env.DB.prepare("INSERT INTO mm_enrollment VALUES (?,?)").bind(hash(device), Date.now() + 60_000).run();
  assert.equal((await request("/device/connect", {}, device)).status, 200);
  assert.equal((await request("/device/connect", {}, key())).status, 403);
  assert.equal((await rpc("mymoney_overview", {}, device)).status, 401);
  const pair = (await (await request("/device/pair", {}, device)).json()).code;
  const verifier = key();
  const authorization = "/authorize?" + new URLSearchParams({
    client_id: client, redirect_uri: callback, response_type: "code", resource: origin + "/mcp",
    code_challenge: hash(verifier), code_challenge_method: "S256", scope: "mymoney:connect", state: "test",
  });
  assert.equal((await request(authorization)).headers.get("referrer-policy"), "same-origin");
  assert.equal((await request(authorization, { pair })).status, 403);
  assert.equal((await request(authorization, { pair }, undefined, { Origin: "https://another.test" })).status, 403);
  const allowed = await request(authorization, { pair }, undefined, { Origin: origin });
  assert.equal(allowed.status, 303);
  assert.equal(allowed.headers.get("referrer-policy"), "no-referrer");
  assert.equal((await request(authorization, { pair }, undefined, { Origin: origin })).status, 403);
  const code = new URL(allowed.headers.get("location")).searchParams.get("code");
  const exchange = {
    grant_type: "authorization_code", client_id: client, redirect_uri: callback,
    code, code_verifier: verifier, resource: origin + "/mcp",
  };
  assert.equal((await request("/token", { ...exchange, code_verifier: key() })).status, 400);
  const issued = await (await request("/token", exchange)).json();
  const access = issued.access_token;
  assert.ok(access);
  assert.equal((await request("/token", exchange)).status, 400);

  const payment = { method: "other", id: "", label: "現金" };
  const snapshot = {
    from: "2026-11-01", through: "2026-11-27", complete: true, monthIncome: 1000, monthExpense: 100,
    categories: ["食費"], payments: [payment],
    expenses: [{ id: "demo", revision: key(), merchant: "Sample merchant", date: "2026-11-26", amount: 100 }],
  };
  assert.equal((await request("/device/sync", { snapshot }, device)).status, 200);
  const stored = await env.DB.prepare("SELECT snapshot FROM mm_device WHERE id=1").first();
  assert.ok(!stored.snapshot.includes("Sample merchant"));
  const read = await (await rpc("mymoney_list_expenses", { from: "2026-11-26", through: "2026-11-27" }, access)).json();
  assert.equal(read.result.structuredContent.covered, true);
  assert.equal(read.result.structuredContent.items[0].id, "demo");
  const outside = await (await rpc("mymoney_list_expenses", { from: "2026-10-26", through: "2026-11-27" }, access)).json();
  assert.equal(outside.result.structuredContent.covered, false);

  const proposal = { requestId: randomUUID(), action: "edit", id: "demo", revision: snapshot.expenses[0].revision,
    date: "2026-11-26", amount: 200, category: "食費", merchant: "書き込みテスト", paymentMethod: "other", paymentId: "", previewOnly: true };
  const propose = args => rpc("mymoney_propose_expense", args, access).then(r => r.json()).then(r => r.result.structuredContent);
  assert.equal((await propose({ ...proposal, revision: key() })).error, "expense_changed_or_missing");
  assert.equal((await propose(proposal)).status, "pending");
  assert.equal((await propose(proposal)).status, "pending");
  assert.equal((await propose({ ...proposal, amount: 300 })).error, "request_id_conflict");
  const pending = await (await request("/device/sync", { snapshot }, device)).json();
  assert.equal(pending.pending.length, 1);
  assert.equal(pending.pending[0].change.amount, 200);
  assert.equal((await request("/device/result", { id: proposal.requestId, status: "verified" }, key())).status, 403);
  for (let repeat = 0; repeat < 2; repeat++) {
    assert.equal((await request("/device/result", { id: proposal.requestId, status: "verified" }, device)).status, 200);
  }
  assert.equal((await propose(proposal)).status, "verified");
  const refresh = { grant_type: "refresh_token", client_id: client, refresh_token: issued.refresh_token };
  assert.equal((await request("/token", refresh)).status, 200);
  assert.equal((await request("/token", refresh)).status, 400);
  assert.equal((await request("/device/disconnect", {}, device)).status, 200);
  assert.equal((await rpc("mymoney_overview", {}, access)).status, 401);
  assert.equal(await env.DB.prepare("SELECT snapshot FROM mm_device WHERE id=1").first(), undefined);
});
