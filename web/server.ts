// Browser sessions use the same owner and device checks as the native clients.
const sites = new Map<string, string>();
for (const entry of [Deno.env.get("WEB_ORIGIN"), Deno.env.get("WEB_ALIAS_ORIGIN")]) {
  if (!entry) continue;
  const site = new URL(entry);
  if (site.protocol !== "https:") throw new Error("Web sign-in requires HTTPS.");
  sites.set(site.host, site.origin);
}
const auth = "http://auth:9999";
const relay = "http://functions:8000/functions/v1/assistant";
const assets: Record<string, [string, string]> = {
  "/": ["index.html", "text/html; charset=utf-8"],
  "/app.js": ["app.js", "text/javascript; charset=utf-8"],
  "/markdown.js": ["markdown.js", "text/javascript; charset=utf-8"],
  "/vendor/markdown-it/markdown-it.esm.min.mjs": ["vendor/markdown-it/markdown-it.esm.min.mjs", "text/javascript; charset=utf-8"],
  "/app.css": ["app.css", "text/css"],
  "/bunny.png": ["../assets/bunny.png", "image/png"],
  "/flowers.png": ["../assets/flowers.png", "image/png"],
};
const security = {
  "Cache-Control": "no-store",
  "Referrer-Policy": "no-referrer",
  "X-Content-Type-Options": "nosniff",
  "Content-Security-Policy": "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; object-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'",
};
const problem = (error: string, status: number) => Response.json({ error }, { status, headers: security });
const redirect = (where: string) => new Response(null, {status: 303, headers: {...security, Location: where}});
const b64 = (bytes: Uint8Array) => btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
function cookie(response: Response, name: string, value: string, age: number) {
  response.headers.append("Set-Cookie", `__Host-bunny-${name}=${encodeURIComponent(value)}; Max-Age=${age}; Path=/; HttpOnly; Secure; SameSite=Lax`);
}
function session(response: Response, tokens?: {access_token: string; refresh_token: string; expires_in: number}) {
  cookie(response, "access", tokens?.access_token ?? "", tokens?.expires_in ?? 0);
  cookie(response, "refresh", tokens?.refresh_token ?? "", tokens ? 30 * 86400 : 0);
}
function post(url: string, body: unknown, token?: string) {
  const headers: Record<string,string> = {"Content-Type": "application/json"};
  if (token) headers.Authorization = "Bearer " + token;
  return fetch(url, {method: "POST", headers, body: JSON.stringify(body), signal: AbortSignal.timeout(15000)});
}

export async function serve(req: Request): Promise<Response> {
  const {host, pathname, searchParams} = new URL(req.url);
  const origin = sites.get(host);
  if (!origin) return problem("unknown_host", 404);
  const cookies = new Map((req.headers.get("cookie") ?? "").split(/;\s*/).map(pair => {
    const i = pair.indexOf("=");
    return [pair.slice(0, i), pair.slice(i + 1)];
  }));
  const access = cookies.get("__Host-bunny-access"), refresh = cookies.get("__Host-bunny-refresh");
  if (req.method === "GET" || req.method === "HEAD") {
    if (Object.hasOwn(assets, pathname)) {
      const [file, type] = assets[pathname];
      return new Response(req.method === "HEAD" ? null : await Deno.readFile(new URL(file, import.meta.url)), {
        headers: {...security, "Content-Type": type},
      });
    }
    if (req.method === "GET" && pathname === "/login") {
      const verifier = b64(crypto.getRandomValues(new Uint8Array(48)));
      const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(verifier));
      const params = new URLSearchParams({provider: "google", redirect_to: origin + "/callback",
        code_challenge: b64(new Uint8Array(digest)), code_challenge_method: "s256"});
      const start = await fetch(auth + "/authorize?" + params, {redirect: "manual", signal: AbortSignal.timeout(8000)});
      const location = start.headers.get("location");
      const next = location && new URL(location, auth);
      if (!next || next.origin !== "https://accounts.google.com") return redirect("/?login=failed");
      const response = redirect(next.href);
      cookie(response, "pkce", verifier, 600);
      return response;
    }
    if (req.method === "GET" && pathname === "/callback") {
      const code = searchParams.get("code"), verifier = cookies.get("__Host-bunny-pkce");
      let response = redirect("/?login=failed");
      if (code && verifier) {
        const exchange = await post(auth + "/token?grant_type=pkce", {auth_code: code, code_verifier: verifier});
        if (exchange.ok) {
          response = redirect("/");
          session(response, await exchange.json());
        }
      }
      cookie(response, "pkce", "", 0);
      return response;
    }
  }
  if (req.method !== "POST" || !["/api", "/logout"].includes(pathname)) return problem("not_found", 404);
  if (req.headers.get("origin") !== origin) return problem("origin_denied", 403);
  if (pathname === "/logout") {
    if (access) await post(auth + "/logout?scope=local", {}, access).catch(() => {});
    const response = new Response(null, {status: 204, headers: security});
    session(response);
    return response;
  }
  if (!access && !refresh) return problem("sign_in_required", 401);
  if (req.headers.get("content-type")?.split(";")[0] !== "application/json") return problem("invalid_request", 415);
  const reader = req.body?.getReader();
  if (!reader) return problem("invalid_request", 400);
  const decoder = new TextDecoder();
  let raw = "", size = 0;
  for (;;) {
    const {done, value} = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > 192000) { await reader.cancel(); return problem("request_too_large", 413); }
    raw += decoder.decode(value, {stream: true});
  }
  let input;
  try { input = JSON.parse(raw + decoder.decode()); } catch { return problem("invalid_request", 400); }
  if (!["register", "bootstrap", "events", "submit", "cancel"].includes(input?.action)) return problem("invalid_request", 400);
  let upstream = access ? await post(relay, input, access) : null;
  let tokens;
  if (!upstream || upstream.status === 401) {
    await upstream?.body?.cancel();
    if (!refresh) return problem("sign_in_required", 401);
    const exchange = await post(auth + "/token?grant_type=refresh_token", {refresh_token: refresh});
    if (!exchange.ok) {
      if (![400,401,403].includes(exchange.status)) return problem("unavailable", 503);
      return problem("sign_in_required", 401);
    }
    tokens = await exchange.json();
    upstream = await post(relay, input, tokens.access_token);
  }
  const response = new Response(upstream.body, {status: upstream.status, headers: {...security, "Content-Type":"application/json"}});
  if (tokens) session(response, tokens);
  return response;
}
if (import.meta.main) Deno.serve({port: 8080, onError: () => problem("unavailable", 503)}, serve);
