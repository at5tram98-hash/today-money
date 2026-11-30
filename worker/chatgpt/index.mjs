const CLIENT = "https://chatgpt.com/oauth/client.json";
const CALLBACK = "https://chatgpt.com/connector_platform_oauth_redirect";
const SCOPE = "mymoney:connect";
const MINUTE = 60_000;
const DAY = 1_440 * MINUTE;
const TOKEN = /^[A-Za-z0-9_-]{43}$/;
const UUID = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/i;
const headers = { "Cache-Control": "no-store", "Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff" };
const json = (data, status = 200, extra = {}) => Response.json(data, { status, headers: { ...headers, ...extra } });
const fail = (error, status = 400, extra) => json({ error }, status, extra);
const object = value => value && typeof value === "object" && !Array.isArray(value) ? value : {};
const string = value => typeof value === "string" ? value : "";
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const encode = bytes => btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
const decode = text => Uint8Array.from(atob(text.replaceAll("-", "+").replaceAll("_", "/")), c => c.charCodeAt(0));
const token = () => encode(crypto.getRandomValues(new Uint8Array(32)));
const digest = async value => encode(new Uint8Array(await crypto.subtle.digest("SHA-256", encoder.encode(value))));
const bearer = request => request.headers.get("authorization")?.match(/^Bearer ([A-Za-z0-9_-]{43})$/i)?.[1];
const validDate = value => typeof value === "string" && /^\d{4}-\d{2}-\d{2}$/.test(value) &&
  !Number.isNaN(Date.parse(value + "T00:00:00Z")) && new Date(value + "T00:00:00Z").toISOString().slice(0, 10) === value;
const escape = value => value.replace(/[&<>"']/g, character => ({
  "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;",
})[character]);

async function body(request) {
  const reader = request.body?.getReader();
  if (!reader) return {};
  const parts = [];
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > 600_000) { await reader.cancel(); throw new RangeError(); }
    parts.push(value);
  }
  const input = await new Blob(parts).text();
  return request.headers.get("content-type")?.startsWith("application/x-www-form-urlencoded")
    ? Object.fromEntries(new URLSearchParams(input)) : object(JSON.parse(input));
}

async function encryptionKey(env) {
  if (!TOKEN.test(env.DATA_KEY ?? "")) throw new Error("missing_key");
  return crypto.subtle.importKey("raw", decode(env.DATA_KEY), "AES-GCM", false, ["encrypt", "decrypt"]);
}

async function seal(env, purpose, data) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ciphertext = await crypto.subtle.encrypt({ name: "AES-GCM", iv, additionalData: encoder.encode(purpose) },
    await encryptionKey(env), encoder.encode(JSON.stringify(data)));
  const bytes = new Uint8Array(ciphertext);
  const parts = [];
  for (let offset = 0; offset < bytes.length; offset += 16_384) {
    parts.push(String.fromCharCode(...bytes.subarray(offset, offset + 16_384)));
  }
  return encode(iv) + "." + btoa(parts.join(""));
}

async function unseal(env, purpose, data) {
  const [iv, ciphertext] = data.split(".");
  const plain = await crypto.subtle.decrypt({ name: "AES-GCM", iv: decode(iv), additionalData: encoder.encode(purpose) },
    await encryptionKey(env), decode(ciphertext));
  return JSON.parse(decoder.decode(plain));
}

async function authorize(request, env, url, now) {
  const q = Object.fromEntries(url.searchParams);
  if (q.client_id !== CLIENT || q.redirect_uri !== CALLBACK || q.response_type !== "code" ||
      q.resource !== env.ORIGIN + "/mcp" || q.code_challenge_method !== "S256" || !TOKEN.test(q.code_challenge ?? "") ||
      !q.state || q.state.length > 1024 || (q.scope && q.scope !== SCOPE)) return fail("invalid_request");
  if (request.method === "GET") {
    const page = '<!doctype html><html lang="ja"><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>MyMoney</title>' +
      '<main><h1>MyMoneyをChatGPTに接続</h1><p>共有した期間の家計データを読み取り、支出の追加・編集をiPhoneに依頼できます。依頼はiPhoneで承認すると反映されます。</p>' +
      '<form method="post" action="' + escape(url.pathname + url.search) + '"><label>MyMoneyの接続コード <input name="pair" required maxlength="43" autocomplete="off" autocapitalize="off" spellcheck="false"></label> <button>接続を許可</button></form></main></html>';
    // Preserve Origin on the same-origin form POST without sending the URL to ChatGPT.
    return new Response(page, { headers: { ...headers, "Content-Type": "text/html; charset=utf-8", "Referrer-Policy": "same-origin",
      "Content-Security-Policy": "default-src 'none'; form-action 'self' https://chatgpt.com; base-uri 'none'; frame-ancestors 'none'" } });
  }
  if (request.headers.get("origin") !== env.ORIGIN) return fail("invalid_origin", 403);
  const pair = string((await body(request)).pair).trim();
  if (!TOKEN.test(pair)) return fail("invalid_pair_code");
  const pairHash = await digest(pair), code = token();
  const result = await env.DB.batch([
    env.DB.prepare("INSERT INTO mm_oauth SELECT ?,'code',?,o.device_hash,? FROM mm_oauth o JOIN mm_device d ON d.hash=o.device_hash WHERE o.hash=? AND o.kind='pair' AND o.expires>?")
      .bind(await digest(code), now + 2 * MINUTE, q.code_challenge, pairHash, now),
    env.DB.prepare("DELETE FROM mm_oauth WHERE hash=? AND kind='pair'").bind(pairHash),
  ]);
  if (!result[0].meta.changes) return fail("expired_or_used_pair_code", 403);
  const redirect = new URL(CALLBACK);
  redirect.searchParams.set("code", code);
  redirect.searchParams.set("state", q.state);
  redirect.searchParams.set("iss", env.ORIGIN);
  return new Response(null, { status: 303, headers: { ...headers, Location: redirect.href } });
}

async function issueToken(request, env, now) {
  const q = await body(request);
  const refreshGrant = q.grant_type === "refresh_token";
  if (q.client_id !== CLIENT || (q.resource !== env.ORIGIN + "/mcp" && !(refreshGrant && q.resource === undefined))) return fail("invalid_client");
  const kind = refreshGrant ? "refresh" : "code";
  const old = refreshGrant ? q.refresh_token : q.code;
  if (!TOKEN.test(string(old))) return fail("invalid_grant");
  if (!refreshGrant && (q.grant_type !== "authorization_code" || q.redirect_uri !== CALLBACK ||
      !/^[A-Za-z0-9._~-]{43,128}$/.test(string(q.code_verifier)))) return fail("invalid_grant");
  const binding = refreshGrant ? CLIENT : await digest(q.code_verifier);
  const oldHash = await digest(old), access = token(), refresh = token();
  const insert = "INSERT INTO mm_oauth SELECT ?,?,?,o.device_hash,? FROM mm_oauth o JOIN mm_device d ON d.hash=o.device_hash WHERE o.hash=? AND o.kind=? AND o.expires>? AND o.binding=?";
  const result = await env.DB.batch([
    env.DB.prepare(insert).bind(await digest(access), "access", now + 60 * MINUTE, CLIENT, oldHash, kind, now, binding),
    env.DB.prepare(insert).bind(await digest(refresh), "refresh", now + 30 * DAY, CLIENT, oldHash, kind, now, binding),
    env.DB.prepare("DELETE FROM mm_oauth WHERE (hash=? AND kind=? AND binding=?) OR expires<=?").bind(oldHash, kind, binding, now),
  ]);
  if (!result[0].meta.changes) return fail("invalid_grant");
  return json({ access_token: access, refresh_token: refresh, expires_in: 3600, token_type: "Bearer", scope: SCOPE });
}

async function native(request, env, path, now) {
  if (request.method !== "POST") return fail("method_not_allowed", 405);
  const credential = bearer(request);
  if (!credential) return fail("device_required", 401);
  const db = env.DB, device = await digest(credential);
  if (path === "/device/connect") {
    await db.batch([
      db.prepare("INSERT OR IGNORE INTO mm_device(id,hash) SELECT 1,hash FROM mm_enrollment WHERE hash=? AND expires>?").bind(device, now),
      db.prepare("DELETE FROM mm_enrollment WHERE expires<=? OR (hash=? AND EXISTS (SELECT 1 FROM mm_device WHERE hash=?))").bind(now, device, device),
    ]);
  }
  if (!await db.prepare("SELECT id FROM mm_device WHERE hash=?").bind(device).first()) return fail("device_not_approved", 403);
  if (path === "/device/connect") return json({ ok: true });
  if (path === "/device/pair") {
    const code = token();
    await db.batch([
      db.prepare("DELETE FROM mm_oauth WHERE device_hash=? AND (kind='pair' OR expires<=?)").bind(device, now),
      db.prepare("INSERT INTO mm_oauth SELECT ?,'pair',?,hash,NULL FROM mm_device WHERE hash=?").bind(await digest(code), now + 10 * MINUTE, device),
    ]);
    return json({ code });
  }
  if (path === "/device/sync") {
    const b = await body(request), s = b.snapshot;
    if (!s || !validDate(s.from) || !validDate(s.through) || s.from > s.through ||
        !Array.isArray(s.expenses) || !Array.isArray(s.categories) || !Array.isArray(s.payments) ||
        s.expenses.length > 6_000 || s.categories.length > 200 || s.payments.length > 200 ||
        typeof s.complete !== "boolean" || !Number.isSafeInteger(s.monthIncome) || !Number.isSafeInteger(s.monthExpense)) return fail("invalid_snapshot");
    await db.prepare("UPDATE mm_device SET synced=?,snapshot=? WHERE hash=?")
      .bind(now, await seal(env, "snapshot:" + device, s), device).run();
    const pending = await db.prepare("SELECT id,payload FROM mm_proposals WHERE device_hash=? AND status='pending' AND created>? ORDER BY created LIMIT 30")
      .bind(device, now - DAY).all();
    return json({ syncedAt: now, pending: await Promise.all(pending.results.map(async row => ({
      id: row.id, change: await unseal(env, "proposal:" + device + ":" + row.id, row.payload),
    }))) });
  }
  if (path === "/device/result") {
    const { id, status } = await body(request);
    if (!UUID.test(string(id)) || !["applied", "rejected", "verified"].includes(status)) return fail("invalid_result");
    const result = await db.prepare("UPDATE mm_proposals SET status=?,payload='' WHERE id=? AND device_hash=? AND status='pending' AND created>?")
      .bind(status, id, device, now - DAY).run();
    const existing = result.meta.changes || await db.prepare("SELECT id FROM mm_proposals WHERE id=? AND device_hash=? AND status=?").bind(id, device, status).first();
    return existing ? json({ ok: true }) : fail("proposal_not_pending", 409);
  }
  if (path === "/device/disconnect") {
    await db.batch([
      db.prepare("DELETE FROM mm_oauth WHERE device_hash=?").bind(device),
      db.prepare("DELETE FROM mm_proposals WHERE device_hash=?").bind(device),
      db.prepare("DELETE FROM mm_device WHERE hash=?").bind(device),
    ]);
    return json({ ok: true });
  }
  return fail("not_found", 404);
}

const schema = (properties, required) => ({ type: "object", properties, required, additionalProperties: false });
const text = { type: "string" };
const security = [{ type: "oauth2", scopes: [SCOPE] }];
const tools = [
  { name: "mymoney_overview", description: "Read the latest synced MyMoney monthly income and expense totals, sharing period, categories and payment choices. Report freshness.", inputSchema: schema({}, []), annotations: { readOnlyHint: true, openWorldHint: false } },
  { name: "mymoney_list_expenses", description: "Read expenses in an inclusive YYYY-MM-DD range. Report stale or incomplete coverage and use nextOffset to read more. ID and revision are needed to edit.", inputSchema: schema({ from: text, through: text, offset: { type: "integer", minimum: 0 }, limit: { type: "integer", minimum: 1, maximum: 50 } }, ["from", "through"]), annotations: { readOnlyHint: true, openWorldHint: false } },
  { name: "mymoney_propose_expense", description: "Queue one expense addition or edit for explicit approval in the MyMoney iPhone app. This records ledger entries and cannot initiate a payment. Reuse requestId on retry. Use exact category and payment choices from overview, and ID/revision from list to edit. previewOnly validates through the same iPhone path without saving a ledger entry. Explain pending status and poll mymoney_change_status to verify.", inputSchema: schema({
    requestId: text, action: { type: "string", enum: ["add", "edit"] }, id: text, revision: text, date: text, amount: { type: "integer", minimum: 1, maximum: 100000000 },
    category: text, merchant: text, paymentMethod: text, paymentId: text, memo: text, previewOnly: { type: "boolean" },
  }, ["requestId", "action", "date", "amount", "category", "merchant", "paymentMethod", "paymentId"]), annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false } },
  { name: "mymoney_change_status", description: "Check a MyMoney expense request by UUID. Only applied confirms a real edit. Verified confirms a dry run. Pending awaits the iPhone.", inputSchema: schema({ requestId: text }, ["requestId"]), annotations: { readOnlyHint: true, openWorldHint: false } },
].map(tool => ({ ...tool, securitySchemes: security, _meta: { securitySchemes: security } }));

function expenseChange(args) {
  const { action, id, revision, date, amount, category, merchant, paymentMethod, paymentId, memo = "", previewOnly = false } = args;
  if (!["add", "edit"].includes(action) || !validDate(date) || !Number.isSafeInteger(amount) || amount < 1 ||
      amount > 100_000_000 || !string(category).trim() || category.length > 100 ||
      !string(merchant).trim() || merchant.length > 160 || !["cash", "bank", "debit", "card", "epay", "other"].includes(paymentMethod) ||
      typeof paymentId !== "string" || paymentId.length > 180 || typeof memo !== "string" || memo.length > 400 ||
      typeof previewOnly !== "boolean" || (action === "edit" && (!string(id).trim() || id.length > 180 || !TOKEN.test(string(revision))))) return null;
  return { action, id: action === "edit" ? id : null, revision: action === "edit" ? revision : null, date, amount,
    category, merchant: merchant.trim(), paymentMethod, paymentId, memo, previewOnly };
}

async function callTool(env, name, args, session, now) {
  const db = env.DB, device = session.device_hash;
  if (name === "mymoney_change_status") {
    if (!UUID.test(string(args.requestId))) return { error: "invalid_request_id" };
    const row = await db.prepare("SELECT status,created FROM mm_proposals WHERE id=? AND device_hash=? AND created>?")
      .bind(args.requestId, device, now - 30 * DAY).first();
    return { requestId: args.requestId, status: row ? (row.status === "pending" && row.created <= now - DAY ? "expired" : row.status) : "not_found" };
  }
  const row = await db.prepare("SELECT synced,snapshot FROM mm_device WHERE hash=?").bind(device).first();
  if (!row?.snapshot) return { status: "not_synced" };
  const snap = await unseal(env, "snapshot:" + device, row.snapshot);
  const status = { status: "synced", lastSyncedAt: new Date(row.synced).toISOString(), stale: now - row.synced > 5 * MINUTE,
    coverage: { from: snap.from, through: snap.through, complete: snap.complete }, currency: "JPY" };
  if (name === "mymoney_overview") return { ...status, month: snap.through.slice(0, 7), monthIncome: snap.monthIncome,
    monthExpense: snap.monthExpense, categories: snap.categories, payments: snap.payments };
  if (name === "mymoney_list_expenses") {
    if (!validDate(args.from) || !validDate(args.through) || args.from > args.through) return { error: "invalid_date_range" };
    const offset = Number.isSafeInteger(args.offset) ? Math.max(0, args.offset) : 0;
    const limit = Number.isSafeInteger(args.limit) ? Math.max(1, Math.min(50, args.limit)) : 25;
    const rows = snap.expenses.filter(row => row.date >= args.from && row.date <= args.through);
    return { ...status, covered: snap.complete && args.from >= snap.from && args.through <= snap.through,
      items: rows.slice(offset, offset + limit), nextOffset: offset + limit < rows.length ? offset + limit : null };
  }
  if (name !== "mymoney_propose_expense") return { error: "unknown_tool" };
  const id = string(args.requestId), change = expenseChange(args);
  if (!UUID.test(id) || !change) return { error: "invalid_expense_change" };
  const requestDigest = await digest(JSON.stringify(change));
  const existing = await db.prepare("SELECT status,digest,created FROM mm_proposals WHERE id=? AND device_hash=?").bind(id, device).first();
  if (existing) {
    return existing.digest === requestDigest ? { requestId: id, status: existing.status === "pending" && existing.created <= now - DAY ? "expired" : existing.status }
      : { error: "request_id_conflict" };
  }
  if (!snap.categories.includes(change.category) || !snap.payments.some(p => p.method === change.paymentMethod && p.id === change.paymentId)) return { error: "invalid_category_or_payment" };
  if (change.action === "edit" && !snap.expenses.some(row => row.id === change.id && row.revision === change.revision)) return { error: "expense_changed_or_missing" };
  const encrypted = await seal(env, "proposal:" + device + ":" + id, change);
  await db.batch([
    db.prepare("DELETE FROM mm_proposals WHERE created<=?").bind(now - 30 * DAY),
    db.prepare("INSERT OR IGNORE INTO mm_proposals SELECT ?,d.hash,?,'pending',?,? FROM mm_device d JOIN mm_oauth o ON o.device_hash=d.hash WHERE d.hash=? AND o.hash=? AND o.kind='access' AND o.expires>? AND (SELECT COUNT(*) FROM mm_proposals WHERE device_hash=d.hash AND status='pending' AND created>?)<30")
      .bind(id, now, requestDigest, encrypted, device, session.hash, now, now - DAY),
  ]);
  const stored = await db.prepare("SELECT status,digest FROM mm_proposals WHERE id=? AND device_hash=?").bind(id, device).first();
  if (!stored) return { error: "proposal_unavailable" };
  return stored.digest === requestDigest ? { requestId: id, status: stored.status } : { error: "request_id_conflict" };
}

async function mcp(request, env, now) {
  if (request.method !== "POST") {
    if (request.method === "GET") return fail("stream_unavailable", 405, { Allow: "POST" });
    return fail("method_not_allowed", 405);
  }
  const b = await body(request), reply = result => json({ jsonrpc: "2.0", id: b.id ?? null, result });
  if (b.method === "server/discover") return reply({ supportedVersions: ["2026-07-28"], capabilities: { tools: {} } });
  if (b.method === "initialize") return reply({ protocolVersion: "2025-03-26", capabilities: { tools: {} }, serverInfo: { name: "MyMoney", version: "1.0.0" } });
  if (b.method === "notifications/initialized") return new Response(null, { status: 202, headers });
  if (b.method === "tools/list") return reply({ tools });
  if (b.method !== "tools/call") return json({ jsonrpc: "2.0", id: b.id ?? null, error: { code: -32601, message: "Method not found" } });
  const key = bearer(request);
  const session = key && await env.DB.prepare("SELECT o.hash,o.device_hash FROM mm_oauth o JOIN mm_device d ON d.hash=o.device_hash WHERE o.hash=? AND o.kind='access' AND o.expires>?")
    .bind(await digest(key), now).first();
  if (!session) return fail("unauthorized", 401, { "WWW-Authenticate": 'Bearer resource_metadata="' + env.ORIGIN + '/.well-known/oauth-protected-resource/mcp", scope="' + SCOPE + '"' });
  const data = await callTool(env, b.params?.name, object(b.params?.arguments), session, now);
  return reply({ ...(data.error ? { isError: true } : {}), structuredContent: data, content: [{ type: "text", text: JSON.stringify(data) }] });
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url), path = url.pathname, now = Date.now();
    try {
      if (request.method === "GET") {
        if (path === "/health") {
          await encryptionKey(env);
          await env.DB.prepare("SELECT id FROM mm_device LIMIT 1").first();
          return json({ ok: true, service: "mymoney-chatgpt" });
        }
        if (path === "/.well-known/oauth-protected-resource/mcp" || path === "/.well-known/oauth-protected-resource") {
          return json({ resource: env.ORIGIN + "/mcp", authorization_servers: [env.ORIGIN], scopes_supported: [SCOPE], bearer_methods_supported: ["header"] });
        }
        if (path === "/.well-known/oauth-authorization-server") return json({
          issuer: env.ORIGIN, authorization_endpoint: env.ORIGIN + "/authorize", token_endpoint: env.ORIGIN + "/token",
          response_types_supported: ["code"], grant_types_supported: ["authorization_code", "refresh_token"],
          token_endpoint_auth_methods_supported: ["none"], code_challenge_methods_supported: ["S256"], scopes_supported: [SCOPE],
          client_id_metadata_document_supported: true, authorization_response_iss_parameter_supported: true,
        });
      }
      if (path === "/authorize" && ["GET", "POST"].includes(request.method)) return await authorize(request, env, url, now);
      if (path === "/token" && request.method === "POST") return await issueToken(request, env, now);
      if (path.startsWith("/device/")) return await native(request, env, path, now);
      if (path === "/mcp") return await mcp(request, env, now);
      return fail("not_found", 404);
    } catch (error) {
      if (error instanceof RangeError) return fail("payload_too_large", 413);
      if (error instanceof SyntaxError) return fail("invalid_request");
      return fail("server_error", 500);
    }
  },
};
