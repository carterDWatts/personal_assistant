import {deepStrictEqual as assertEquals, match as assertMatch} from "node:assert/strict";
Deno.env.set("WEB_ORIGIN", "https://bunny.example");
Deno.env.set("WEB_ALIAS_ORIGIN", "https://chat.example");
const {serve} = await import("../../web/server.ts");

Deno.test("Google sign-in binds the code to this browser and keeps tokens out of chat responses", async () => {
  const origin = "https://bunny.example";
  const actualFetch = globalThis.fetch;
  let challenge = "", calls = 0;
  globalThis.fetch = async (resource, init) => {
    const url = new URL(String(resource));
    if (url.pathname === "/authorize") {
      challenge = url.searchParams.get("code_challenge")!;
      assertEquals(url.searchParams.get("redirect_to"), origin + "/callback");
      return Response.redirect("https://accounts.google.com/example", 302);
    }
    const body = JSON.parse(String(init?.body));
    if (url.searchParams.get("grant_type") === "pkce") {
      assertEquals(body.auth_code, "one-use-code");
      const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(body.code_verifier));
      assertEquals(btoa(String.fromCharCode(...new Uint8Array(digest))).replaceAll("+","-").replaceAll("/","_").replaceAll("=",""), challenge);
      return Response.json({access_token:"test-access",refresh_token:"test-refresh",expires_in:3600});
    }
    if (url.searchParams.get("grant_type") === "refresh_token") {
      assertEquals(body.refresh_token, "test-refresh");
      return Response.json({access_token:"next-access",refresh_token:"next-refresh",expires_in:3600});
    }
    assertEquals(url.pathname, "/functions/v1/assistant");
    assertEquals(new Headers(init?.headers).get("Authorization"), "Bearer next-access");
    assertEquals(body.action, "bootstrap");
    calls++;
    return Response.json({history:[]});
  };
  const rpc = (cookie: string, source = origin, action = "bootstrap") => serve(new Request(origin+"/api", {
    method:"POST",headers:{origin:source,cookie,"content-type":"application/json"},body:JSON.stringify({action})
  }));
  try {
    assertEquals((await rpc("")).status, 401);
    const start = await serve(new Request(origin + "/login"));
    const pkce = start.headers.getSetCookie()[0];
    assertMatch(pkce, /HttpOnly; Secure; SameSite=Lax/);
    const callback = origin + "/callback?code=one-use-code";
    assertEquals((await serve(new Request(callback))).headers.get("location"), "/?login=failed");
    const result = await serve(new Request(callback, {headers:{cookie:pkce.split(";")[0]}}));
    assertEquals(result.headers.get("location"), "/");
    const refresh = result.headers.getSetCookie().find(value => value.startsWith("__Host-bunny-refresh="))!.split(";")[0];
    assertEquals((await rpc(refresh, "https://elsewhere.example")).status, 403);
    assertEquals((await rpc(refresh, origin, "clear")).status, 400);
    const data = await rpc(refresh);
    assertEquals(await data.json(), {history:[]});
    assertEquals(calls, 1);
    assertMatch(data.headers.getSetCookie()[0], /next-access.*HttpOnly/);
  } finally { globalThis.fetch = actualFetch; }
});

Deno.test("the alternate site returns to its own callback and only accepts its own origin", async () => {
  const actualFetch = globalThis.fetch;
  globalThis.fetch = (resource) => {
    assertEquals(new URL(String(resource)).searchParams.get("redirect_to"), "https://chat.example/callback");
    return Promise.resolve(Response.redirect("https://accounts.google.com/example"));
  };
  try {
    assertEquals((await serve(new Request("http://chat.example/login"))).status, 303);
    assertEquals((await serve(new Request("http://other.example/login"))).status, 404);
    const post = (origin: string) => serve(new Request("http://chat.example/api", {method: "POST", headers: {origin}}));
    assertEquals((await post("https://bunny.example")).status, 403);
    assertEquals((await post("https://chat.example")).status, 401);
  } finally { globalThis.fetch = actualFetch; }
});
