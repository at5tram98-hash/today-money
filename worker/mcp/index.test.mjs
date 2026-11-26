import assert from "node:assert/strict";
import test from "node:test";
import { createHash, timingSafeEqual } from "node:crypto";
import { MoneyRelay, tools } from "./index.mjs";

const origin = "https://example.test";
const resource = origin + "/mcp";
const client = "https://chatgpt.com/oauth/client.json";
const callback = "https://chatgpt.com/connector_platform_oauth_redirect";
const device = Buffer.alloc(32, 1).toString("base64url");
const hash = input => createHash("sha256").update(input).digest("base64url");
const verifier = "A".repeat(43);
Object.defineProperty(crypto.subtle, "timingSafeEqual", { value: (a, b) => timingSafeEqual(a, b), configurable: true });

function relay(sockets = []) {
  const rows = new Map();
  const storage = {
    get: key => rows.get(key),
    put: (key, value) => rows.set(key, value),
    delete: key => Array.isArray(key) ? key.forEach(k => rows.delete(k)) : rows.delete(key),
    transaction: apply => apply(storage),
  };
  return new MoneyRelay({ storage, getWebSockets: () => sockets }, { DEVICE_TOKEN: device });
}

async function connect(service) {
  const pairResponse = await service.fetch(new Request(origin + "/device/pair", { method: "POST", headers: { Authorization: "Bearer " + device } }));
  assert.equal(pairResponse.status, 200);
  const pair = await pairResponse.json();
  const query = new URLSearchParams({ client_id: client, redirect_uri: callback, resource,
    response_type: "code", code_challenge_method: "S256", code_challenge: hash(verifier), state: "test" });
  const authorize = new Request(origin + "/oauth/authorize?" + query, {
    method: "POST", headers: { Origin: origin }, body: new URLSearchParams({ code: pair.code }),
  });
  const replay = authorize.clone();
  const granted = await service.fetch(authorize);
  assert.equal(granted.status, 303);
  assert.equal((await service.fetch(replay)).status, 403);
  const redirect = new URL(granted.headers.get("Location"));
  assert.equal(redirect.searchParams.get("iss"), origin);
  const code = redirect.searchParams.get("code");
  const exchange = code_verifier => new Request(origin + "/oauth/token", {
    method: "POST", body: new URLSearchParams({ grant_type: "authorization_code", client_id: client,
      resource, redirect_uri: callback, code, code_verifier }),
  });
  assert.equal((await service.fetch(exchange("B".repeat(43)))).status, 400);
  const good = await service.fetch(exchange(verifier));
  assert.equal(good.status, 200);
  assert.equal((await service.fetch(exchange(verifier))).status, 400);
  return good.json();
}

function rpc(token, method, params = {}) {
  return new Request(resource, { method: "POST", headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }) });
}

test("OAuth protects the tool listing and supports revocation", async () => {
  const service = relay();
  const unauthenticated = await service.fetch(rpc(device, "tools/list"));
  assert.equal(unauthenticated.status, 401);
  assert.match(unauthenticated.headers.get("WWW-Authenticate"), /resource_metadata/);
  const auth = await connect(service);
  const listing = await service.fetch(rpc(auth.access_token, "tools/list"));
  assert.equal(listing.status, 200);
  assert.deepEqual((await listing.json()).result.tools.map(x => x.name), tools.map(x => x.name));
  const offline = await service.fetch(rpc(auth.access_token, "tools/call", { name: "mymoney_acf" }));
  assert.equal((await offline.json()).result.isError, true);
  const revoked = await service.fetch(new Request(origin + "/device/revoke", { method: "POST", headers: { Authorization: "Bearer " + device } }));
  assert.equal(revoked.status, 200);
  assert.equal((await service.fetch(rpc(auth.access_token, "tools/list"))).status, 401);
});

test("MCP returns structured data supplied by the connected phone", async () => {
  const socket = { readyState: 1, send(text) {
    const frame = JSON.parse(text);
    assert.equal(frame.tool, "mymoney_acf");
    assert.equal(frame.args.limit, 7);
    queueMicrotask(() => service.webSocketMessage(socket, JSON.stringify({ id: frame.id, data: { remainingToday: 510 } })));
  } };
  const service = relay([socket]);
  const auth = await connect(service);
  const result = await service.fetch(rpc(auth.access_token, "tools/call", { name: "mymoney_acf", arguments: { limit: 7 } }));
  assert.deepEqual((await result.json()).result.structuredContent, { remainingToday: 510 });
});
