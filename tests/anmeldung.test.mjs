// Bremse bei der Anmeldung und sofortiges Ende von Sitzungen.
//   node --test
import { test, mock } from "node:test";
import assert from "node:assert/strict";
import { onRequest, hashPassword } from "../functions/[[path]].js";

const PASSWORT = "Richtiges-Passwort-1";
mock.timers.enable({ apis: ["Date"], now: Date.now() });
const warte = sekunden => mock.timers.tick(sekunden * 1000);

function kv() {
  const m = new Map();
  return {
    async get(k, o) { const v = m.get(k); return v == null ? null : o?.type === "json" ? JSON.parse(v) : v; },
    async put(k, v) { m.set(k, v); },
    async delete(k) { m.delete(k); },
    async list({ prefix = "" } = {}) { return { keys: [...m.keys()].filter(k => k.startsWith(prefix)).map(name => ({ name })) }; }
  };
}

let nr = 0;
async function umgebung() {
  const env = { AUTH_KV: kv(), SESSIONS_KV: kv(), VISITORS_KV: kv(), AUDIT_KV: kv() };
  const admin = "admin" + ++nr; // eigener Name je Test, der Zähler ist gemeinsam
  await env.AUTH_KV.put("user:" + admin, JSON.stringify({
    username: admin, passwordHash: await hashPassword(PASSWORT), role: "admin", createdAt: Date.now()
  }));
  const ruf = (method, path, { body, token, ip = "10.0.0.1" } = {}) => onRequest({
    env, clientIp: ip,
    request: new Request("https://x.example" + path, {
      method, headers: { ...(token && { "x-session-token": token }) }, body: body && JSON.stringify(body)
    })
  });
  const login = (username, password, rest = {}, ip) => ruf("POST", "/auth/login", { body: { username, password, ...rest }, ip });
  const token = async (u, p = PASSWORT, ip) => (await (await login(u, p, {}, ip)).json()).token;
  return { env, admin, ruf, login, token };
}

test("Nach 5 Fehlversuchen wächst die Wartezeit, danach geht es weiter", async () => {
  const { admin, login } = await umgebung();
  for (let i = 0; i < 5; i++) assert.equal((await login(admin, "falsch")).status, 401);
  const r = await login(admin, PASSWORT);
  assert.equal(r.status, 429);
  assert.equal(r.headers.get("retry-after"), "30");
  warte(31);
  assert.equal((await login(admin, "falsch")).status, 401);
  assert.equal((await login(admin, PASSWORT)).headers.get("retry-after"), "60");
  warte(61);
  assert.equal((await login(admin, PASSWORT)).status, 200);
  assert.equal((await login(admin, "falsch")).status, 401);
  assert.equal((await login(admin, PASSWORT)).status, 200, "Erfolg setzt den Zähler zurück");
});

test("Parallele Versuche umgehen die Bremse nicht, andere Adressen bleiben frei", async () => {
  const { admin, login } = await umgebung();
  const codes = (await Promise.all(Array.from({ length: 20 }, () => login(admin, "falsch")))).map(r => r.status);
  assert.equal(codes.filter(c => c === 401).length, 5);
  assert.equal(codes.filter(c => c === 429).length, 15);
  assert.equal((await login(admin, PASSWORT, {}, "10.0.0.2")).status, 200);
});

test("Unbekannte Benutzer werden genauso gebremst", async () => {
  const { login } = await umgebung();
  for (let i = 0; i < 5; i++) assert.equal((await login("gibtesnicht", "falsch")).status, 401);
  assert.equal((await login("gibtesnicht", "falsch")).status, 429);
});

test("2FA-Codes werden gebremst, die Nachfrage nach dem Code zählt nicht", async () => {
  const { env, admin, login } = await umgebung();
  const u = await env.AUTH_KV.get("user:" + admin, { type: "json" });
  await env.AUTH_KV.put("user:" + admin, JSON.stringify({ ...u, twoFactorEnabled: true, totpSecret: "JBSWY3DPEHPK3PXP" }));
  for (let i = 0; i < 8; i++) assert.equal((await (await login(admin, PASSWORT)).json()).error, "2fa_required");
  for (let i = 0; i < 5; i++) {
    assert.equal((await login(admin, PASSWORT, { code: "abcdef" })).status, 401);
    if (i < 4) assert.equal((await login(admin, PASSWORT)).status, 401);
  }
  assert.equal((await login(admin, PASSWORT, { code: "abcdef" })).status, 429);
});

test("Demo ohne Bremse", async () => {
  const { env, admin, login } = await umgebung();
  env.DEMO = "true";
  for (let i = 0; i < 7; i++) assert.equal((await login(admin, "falsch")).status, 401);
  assert.equal((await login(admin, PASSWORT)).status, 200);
});

test("Sperren, Löschen, Rolle und neues Passwort wirken sofort", async () => {
  const { admin, ruf, login, token } = await umgebung();
  const a = await token(admin);
  const status = async t => (await ruf("GET", "/visitors", { token: t })).status;
  const neu = name => ruf("POST", "/auth/users", { token: a, body: { username: name, password: PASSWORT, role: "admin" } });
  const aendern = (name, body) => ruf("PUT", "/auth/users/" + name, { token: a, body });
  for (const n of ["sperren", "loeschen", "rolle", "passwort"]) assert.equal((await neu(n)).status, 200);
  warte(1);
  const t = {};
  for (const n of ["sperren", "loeschen", "rolle", "passwort"]) { t[n] = await token(n); assert.equal(await status(t[n]), 200); }
  warte(1);
  await aendern("sperren", { disabled: true });
  assert.equal(await status(t.sperren), 401);
  assert.equal((await login("sperren", PASSWORT)).status, 403);
  await ruf("DELETE", "/auth/users/loeschen", { token: a });
  assert.equal(await status(t.loeschen), 401);
  await neu("loeschen");
  assert.equal(await status(t.loeschen), 401, "alte Sitzung gilt nicht für den neu angelegten Benutzer");
  await aendern("rolle", { role: "user" });
  assert.equal(await status(t.rolle), 200);
  assert.equal((await ruf("GET", "/auth/users", { token: t.rolle })).status, 403);
  await aendern("passwort", { password: "Neues-Passwort-22" });
  assert.equal(await status(t.passwort), 401);
  assert.equal(await status(a), 200);
});

test("Eigener Passwortwechsel beendet alle Sitzungen und verlangt 12 Zeichen", async () => {
  const { admin, ruf, login, token } = await umgebung();
  const t1 = await token(admin), t2 = await token(admin);
  warte(1);
  const wechsel = (oldPassword, newPassword) => ruf("POST", "/auth/change-password", { token: t1, body: { oldPassword, newPassword } });
  assert.equal((await wechsel(PASSWORT, "zu-kurz-11z")).status, 400);
  assert.equal((await ruf("POST", "/auth/users", { token: t1, body: { username: "x", password: "x" } })).status, 400);
  assert.equal((await wechsel(PASSWORT, "Neues-Passwort-22")).status, 200);
  assert.equal((await ruf("GET", "/visitors", { token: t2 })).status, 401);
  assert.equal((await login(admin, "Neues-Passwort-22")).status, 200);
});

test("Ältere Hashes werden beim Anmelden angehoben", async () => {
  const { env, admin, login } = await umgebung();
  const alt = "pbkdf2:100000:" + "ab".repeat(16) + ":";
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(PASSWORT), "PBKDF2", false, ["deriveBits"]);
  const bits = await crypto.subtle.deriveBits({ name: "PBKDF2", hash: "SHA-256", iterations: 100000, salt: Buffer.from("ab".repeat(16), "hex") }, key, 256);
  const u = await env.AUTH_KV.get("user:" + admin, { type: "json" });
  await env.AUTH_KV.put("user:" + admin, JSON.stringify({ ...u, passwordHash: alt + Buffer.from(bits).toString("hex") }));
  assert.equal((await login(admin, PASSWORT)).status, 200);
  assert.match((await env.AUTH_KV.get("user:" + admin, { type: "json" })).passwordHash, /^pbkdf2:600000:/);
  assert.equal((await login(admin, PASSWORT)).status, 200);
});

test("Nur Oberfläche und Webseite sind abrufbar, auch bei kodierten Pfaden", async () => {
  const { env } = await umgebung();
  const geliefert = [];
  env.ASSETS = { fetch: async r => { geliefert.push(new URL(r.url).pathname); return new Response("ok"); } };
  const durch = async p => {
    geliefert.length = 0;
    await onRequest({ env, request: new Request("https://x.example" + p) });
    return geliefert[0] === p;
  };
  for (const p of ["/login", "/admin.html", "/besucheranmeldung", "/favicon.ico", "/branding.js", "/llms.txt",
                   "/BingSiteAuth.xml", "/assets/app.css", "/assets/fonts/outfit-400.woff2", "/assets/screenshots/01-x.webp",
                   "/30678a9a68fcf0b5ec0fdff8df3f7254.txt"]) assert.ok(await durch(p), p);
  for (const p of ["/DOKUMENTATION.md", "/DOKUMENTATION%2Emd", "/%44OKUMENTATION%2Emd", "/server%2Emjs", "/README%2emd",
                   "/marketing%2Freddit-besucherlogin%2Emd", "/demo-reset%2Fworker.js", "/%2Eclaude/launch.json", "/package%2Ejson",
                   "/appliance/setup.sh", "/LICENSE", "/assets/fonts/FONTS.md", "/assets/%2e%2e%2fserver.mjs", "/server%252Emjs",
                   "/%zz", "/scripts/.indexnow-stand", "//server.mjs", "/functions/%5B%5Bpath%5D%5D.js"]) assert.ok(!(await durch(p)), p);
});
