// LINE 官方帳號：接收 Webhook（綁定）、發送通知、檢查連線狀態。
// 需要的 Edge Function Secrets：LINE_CHANNEL_SECRET，以及 LINE_CHANNEL_ID（用 ID＋secret 自動換 15 分鐘的無狀態 token）
// 或 LINE_CHANNEL_ACCESS_TOKEN（長期 token，有設就優先用）。部署時 verify_jwt = false，本函式自行驗證。
// LINE 登入綁定（選用）：LINE_LOGIN_CHANNEL_ID、LINE_LOGIN_CHANNEL_SECRET（LINE Login channel，須與官方帳號同一個 Provider，
// 拿到的 LINE userId 才會和官方帳號一致）。回呼網址：<SUPABASE_URL>/functions/v1/line/login-callback
import { createClient } from "npm:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "content-type, apikey, authorization, x-cron-token",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });
const SECRET = Deno.env.get("LINE_CHANNEL_SECRET") ?? "";
const LONG_TOKEN = Deno.env.get("LINE_CHANNEL_ACCESS_TOKEN") ?? "";
const CHANNEL_ID = Deno.env.get("LINE_CHANNEL_ID") ?? "";
const CONFIGURED = !!SECRET && (!!LONG_TOKEN || !!CHANNEL_ID);
const LOGIN_ID = Deno.env.get("LINE_LOGIN_CHANNEL_ID") ?? "";
const LOGIN_SECRET = Deno.env.get("LINE_LOGIN_CHANNEL_SECRET") ?? "";
const LOGIN_READY = !!LOGIN_ID && !!LOGIN_SECRET;
const CALLBACK = (Deno.env.get("SUPABASE_URL") ?? "") + "/functions/v1/line/login-callback";
const b64url = (u: Uint8Array) => btoa(String.fromCharCode(...u)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const randomB64 = (n: number) => b64url(crypto.getRandomValues(new Uint8Array(n)));
const sha256 = async (t: string) => new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(t)));
const hex = (u: Uint8Array) => [...u].map((x) => x.toString(16).padStart(2, "0")).join("");
const RETURN_TO = ["home", "docs", "profile", "recruit"];
// 沒有長期 token 時，用頻道 ID＋secret 換無狀態 token（15 分鐘有效，快到期前重換）
let cached = { token: "", exp: 0 };
let refreshing: Promise<string> | null = null;   // 同時有多個請求時只換一次
async function accessToken(): Promise<string> {
  if (LONG_TOKEN) return LONG_TOKEN;
  if (!CHANNEL_ID || !SECRET) return "";
  if (cached.token && Date.now() < cached.exp - 60_000) return cached.token;
  if (!refreshing) refreshing = (async () => {
    try {
      const res = await fetch("https://api.line.me/oauth2/v3/token", {
        method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" },
        body: new URLSearchParams({ grant_type: "client_credentials", client_id: CHANNEL_ID, client_secret: SECRET }),
      });
      if (!res.ok) return "";
      const j = await res.json();
      cached = { token: j.access_token ?? "", exp: Date.now() + Number(j.expires_in ?? 900) * 1000 };
      return cached.token;
    } catch { return ""; } finally { refreshing = null; }
  })();
  return refreshing;
}
const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });

async function validSignature(raw: string, sig: string): Promise<boolean> {
  if (!SECRET || !sig) return false;
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(SECRET), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const mac = new Uint8Array(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(raw)));
  const expected = btoa(String.fromCharCode(...mac));
  if (expected.length !== sig.length) return false;
  let diff = 0;
  for (let i = 0; i < expected.length; i++) diff |= expected.charCodeAt(i) ^ sig.charCodeAt(i);
  return diff === 0;
}
async function line(path: string, init: RequestInit = {}) {
  const token = await accessToken();
  // 換不到 token：不打 LINE，回 503 讓通知走「稍後重試」而不是被標成永久失敗
  if (!token) return new Response(null, { status: 503 });
  return fetch("https://api.line.me" + path, { ...init, headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json", ...(init.headers ?? {}) } });
}
async function reply(token: string, text: string) {
  await line("/v2/bot/message/reply", { method: "POST", body: JSON.stringify({ replyToken: token, messages: [{ type: "text", text }] }) });
}
async function siteUrl() {
  const { data } = await sb.from("app_settings").select("value").eq("key", "site_url").maybeSingle();
  return data?.value ?? "";
}

async function flush() {
  if (!CONFIGURED || !(await accessToken())) return { ok: false, error: "not_configured" };
  let sent = 0, failed = 0;
  for (let round = 0; round < 10; round++) {
    const { data: batch, error } = await sb.rpc("notify_batch", { p_limit: 25 });
    if (error) return { ok: false, error: "db" };
    if (!batch || batch.length === 0) break;
    const results: { id: string; claim: string; status: string; error: string | null }[] = [];
    let stop = false;
    for (const m of batch as { id: string; claim: string; to: string; text: string }[]) {
      // 遇到限流後，這批剩下的還沒送出：釋放回佇列，不算發送次數
      if (stop) { results.push({ id: m.id, claim: m.claim, status: "release", error: "deferred" }); continue; }
      const res = await line("/v2/bot/message/push", { method: "POST", headers: { "X-Line-Retry-Key": m.id }, body: JSON.stringify({ to: m.to, messages: [{ type: "text", text: m.text }] }) });
      if (res.ok || res.status === 409) { results.push({ id: m.id, claim: m.claim, status: "sent", error: null }); sent++; }
      else if (res.status === 429) { stop = true; results.push({ id: m.id, claim: m.claim, status: "retry", error: "http_429" }); failed++; }
      else if (res.status >= 500) { results.push({ id: m.id, claim: m.claim, status: "retry", error: `http_${res.status}` }); failed++; }
      else { results.push({ id: m.id, claim: m.claim, status: "failed", error: `http_${res.status}` }); failed++; }
    }
    const { error: markErr } = await sb.rpc("notify_mark", { p_results: results });
    if (markErr) return { ok: false, error: "mark_failed", sent, failed };
    if (stop) break;
  }
  return { ok: true, sent, failed };
}

// LINE 登入回呼：取出一次性 state → 用授權碼＋PKCE 換 id_token → 交給 LINE 驗證（含 nonce）→ 記下 LINE 身分 → 導回網站由本人完成綁定
async function loginCallback(url: URL): Promise<Response> {
  const site = await siteUrl();
  const back = (ok: boolean, why: string, ret: Record<string, unknown> = {}) => {
    const q = new URLSearchParams({ line: ok ? "confirm" : why });
    if (ok && typeof ret.finish === "string") q.set("f", ret.finish);
    if (typeof ret.to === "string" && RETURN_TO.includes(ret.to)) q.set("to", ret.to);
    if (typeof ret.join === "string" && /^[A-Za-z0-9_-]{1,64}$/.test(ret.join)) q.set("join", ret.join);
    return new Response(null, { status: 302, headers: { Location: (site || "/") + (site.includes("?") ? "&" : "?") + q.toString(), "Cache-Control": "no-store" } });
  };
  const state = url.searchParams.get("state") ?? "", code = url.searchParams.get("code") ?? "";
  if (!LOGIN_READY || !state) return back(false, "fail");
  const { data: st, error } = await sb.rpc("line_login_take", { p_state_hash: hex(await sha256(state)) });
  if (error || !st?.ok) return back(false, "expired");
  const ret = (st.return_to ?? {}) as Record<string, unknown>;
  if (!code) return back(false, url.searchParams.get("error") === "access_denied" ? "cancel" : "fail", ret);
  try {
    const tok = await fetch("https://api.line.me/oauth2/v2.1/token", { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ grant_type: "authorization_code", code, redirect_uri: CALLBACK, client_id: LOGIN_ID, client_secret: LOGIN_SECRET, code_verifier: st.verifier }) });
    if (!tok.ok) return back(false, "fail", ret);
    const t = await tok.json();
    const ver = await fetch("https://api.line.me/oauth2/v2.1/verify", { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ id_token: String(t.id_token ?? ""), client_id: LOGIN_ID, nonce: st.nonce }) });
    if (!ver.ok) return back(false, "fail", ret);
    const v = await ver.json();
    if (v.aud !== LOGIN_ID || typeof v.sub !== "string") return back(false, "fail", ret);
    // 不在這裡直接綁定：記下 LINE 身分與一次性完成碼，由網站上「發起綁定的同一個工讀生登入」完成（防止把別人的 LINE 綁到自己帳號）
    const finish = randomB64(32);
    const { data: vr, error: vErr } = await sb.rpc("line_login_verified", { p_state_hash: hex(await sha256(state)), p_user: v.sub, p_finish_hash: hex(await sha256(finish)) });
    if (vErr || !vr?.ok) return back(false, "fail", ret);
    return back(true, "ok", { ...ret, finish });
  } catch { return back(false, "fail", ret); }
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method === "GET") {
    const url = new URL(req.url);
    if (url.pathname.endsWith("/login-callback")) return loginCallback(url);
    return json({ ok: false }, 404);
  }
  if (req.method !== "POST") return json({ ok: false }, 405);
  const raw = await req.text();

  // 1. LINE Webhook
  const sig = req.headers.get("x-line-signature");
  if (sig !== null) {
    if (!(await validSignature(raw, sig))) return json({ ok: false, error: "signature" }, 401);
    let body: { events?: Record<string, any>[] } = {};
    try { body = JSON.parse(raw); } catch { return json({ ok: true }); }
    const site = await siteUrl();
    for (const ev of body.events ?? []) {
      const uid = ev.source?.type === "user" ? ev.source.userId : null;
      if (!uid) continue;
      if (ev.type === "unfollow") { const { error } = await sb.rpc("line_unfollow", { p_user: uid }); if (error) return json({ ok: false }, 500); continue; }
      // 共用「沃克思活動團隊」主帳號：加好友的歡迎訊息、一般聊天與自動回應都交給官方帳號原本的設定，這裡不回覆
      if (ev.type === "follow") continue;
      if (ev.type === "message" && ev.message?.type === "text") {
        // 整則訊息就是綁定碼（或「綁定 123456」）才處理，避免把一般聊天裡的數字當成綁定碼
        const m = String(ev.message.text).match(/^\s*(?:綁定\s*)?(\d{6})\s*$/);
        if (m) {
          const { data, error } = await sb.rpc("line_bind", { p_code: m[1], p_user: uid });
          if (error) return json({ ok: false }, 500);
          await reply(ev.replyToken, data?.ok
            ? `綁定完成！${data.name}，之後錄取通知、上班前一天提醒和薪資單發布都會在這裡通知你。`
            : data?.error === "too_many"
            ? `嘗試次數太多，請一小時後再試。`
            : `綁定碼不正確或已過期（15 分鐘內有效），請到網站重新產生。\n${site}`);
        }
      }
    }
    return json({ ok: true });
  }

  // 2. 系統呼叫
  let b: Record<string, unknown> = {};
  try { b = JSON.parse(raw); } catch { return json({ ok: false, error: "bad_request" }, 400); }
  // 工讀生開始 LINE 登入綁定（用工讀生登入憑證，在資料庫確認）
  if (b.action === "login_start") {
    if (!LOGIN_READY) return json({ ok: false, error: "not_configured" });
    const ret: Record<string, string> = {};
    if (typeof b.to === "string" && RETURN_TO.includes(b.to)) ret.to = b.to;
    if (typeof b.join === "string" && /^[A-Za-z0-9_-]{1,64}$/.test(b.join)) ret.join = b.join;
    const state = randomB64(32), verifier = randomB64(48), nonce = randomB64(24);
    const { data, error } = await sb.rpc("line_login_start", { p_token: String(b.token ?? ""), p_state_hash: hex(await sha256(state)), p_verifier: verifier, p_nonce: nonce, p_return: ret });
    if (error) return json({ ok: false, error: "db" });
    if (!data?.ok) return json(data ?? { ok: false });
    const q = new URLSearchParams({ response_type: "code", client_id: LOGIN_ID, redirect_uri: CALLBACK, state, scope: "openid profile", nonce,
      bot_prompt: "aggressive", code_challenge: b64url(await sha256(verifier)), code_challenge_method: "S256" });
    return json({ ok: true, url: "https://access.line.me/oauth2/v2.1/authorize?" + q.toString() });
  }
  const cronOk = (await sb.rpc("line_cron_ok", { p_token: req.headers.get("x-cron-token") ?? "" })).data === true;
  const { data: admin } = b.admin_token ? await sb.rpc("admin_actor", { p_token: String(b.admin_token), p_perm: "settings" }) : { data: null };
  if (!cronOk && !admin) return json({ ok: false, error: "session" });

  if (b.action === "flush") return json(await flush());
  if (b.action === "status" && admin) {
    const login = { login_configured: LOGIN_READY, login_callback: CALLBACK };
    if (!CONFIGURED) return json({ ok: true, configured: false, has_secret: !!SECRET, has_channel_id: !!CHANNEL_ID, has_access_token: !!LONG_TOKEN, ...login });
    if (!(await accessToken())) return json({ ok: true, configured: true, valid: false, error: "token_exchange", ...login });
    const info = await line("/v2/bot/info");
    if (!info.ok) return json({ ok: true, configured: true, valid: false, error: `http_${info.status}`, ...login });
    const i = await info.json();
    const quota = await (await line("/v2/bot/message/quota")).json().catch(() => ({}));
    const used = await (await line("/v2/bot/message/quota/consumption")).json().catch(() => ({}));
    return json({ ok: true, configured: true, valid: true, basic_id: i.basicId, name: i.displayName, quota: quota.value ?? null, quota_type: quota.type, used: used.totalUsage ?? null, ...login });
  }
  return json({ ok: false, error: "bad_action" }, 400);
});
