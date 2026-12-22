// Startet server.mjs in einer Kopie mit den Standardpfaden (Datenbank und TLS
// im Programmordner) und prüft, dass nur die Oberfläche ausgeliefert wird.
//   node --test
import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { cpSync, mkdtempSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { request } from "node:http";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const REPO = join(dirname(fileURLToPath(import.meta.url)), "..");
const PORT = 18787;
let ordner, server;

// node:http statt fetch: fetch würde Pfade wie "//" oder "%2e%2e" vorab glätten.
function hole(path) {
  return new Promise((resolve, reject) => {
    request({ host: "127.0.0.1", port: PORT, path }, res => {
      const teile = [];
      res.on("data", t => teile.push(t));
      res.on("end", () => resolve({ status: res.statusCode, headers: res.headers, body: Buffer.concat(teile) }));
    }).on("error", reject).end();
  });
}

before(async () => {
  ordner = mkdtempSync(join(tmpdir(), "besucherlogin-"));
  for (const f of ["server.mjs", "package.json", "functions", "assets", "branding.js", "qrcode.js",
                   "index.html", "login.html", "admin.html", "stats.html", "404.html"]) {
    cpSync(join(REPO, f), join(ordner, f), { recursive: true });
  }
  mkdirSync(join(ordner, "tls"));
  writeFileSync(join(ordner, "tls", "key.pem"), "GEHEIM");
  const { DB_PATH, TLS_DIR, ...umgebung } = process.env;
  server = spawn(process.execPath, ["--experimental-sqlite", "server.mjs"], {
    cwd: ordner, stdio: "ignore",
    env: { ...umgebung, PORT: String(PORT), ADMIN_PASSWORD: "Test-12345" }
  });
  for (let i = 0; i < 50; i++) {
    try { await hole("/branding"); return; } catch { await new Promise(r => setTimeout(r, 100)); }
  }
  throw new Error("Server startet nicht");
});

after(async () => {
  const ende = new Promise(r => server.once("exit", r));
  server.kill();
  await ende;
  rmSync(ordner, { recursive: true, force: true });
});

test("Datenbank, TLS-Schlüssel und Quelltext sind nicht abrufbar", async () => {
  for (const p of ["/besucher.db", "/besucher.db-wal", "/besucher.db-shm", "//besucher.db",
                   "/%62esucher.db", "/assets/..%2fbesucher.db", "/assets/%2e%2e%2fbesucher.db",
                   "/%2ftls/key.pem", "//tls/key.pem", "/assets/..%2ftls%2fkey.pem",
                   "/server.mjs", "/package.json", "//functions/%5b%5bpath%5d%5d.js",
                   "/..%2f..%2fetc%2fpasswd"]) {
    const r = await hole(p);
    assert.notEqual(r.status, 200, p);
    assert.ok(!r.body.includes("GEHEIM") && !r.body.includes("SQLite format"), p);
  }
});

test("Die Oberfläche wird weiter ausgeliefert", async () => {
  for (const p of ["/", "/login", "/login.html", "/admin.html", "/stats.html", "/branding.js", "/qrcode.js",
                   "/assets/app.css", "/assets/logo.svg", "/assets/favicon.ico",
                   "/assets/fonts/outfit-400.woff2"]) {
    assert.equal((await hole(p)).status, 200, p);
  }
});

test("Sicherheits-Header stehen auf Seiten und API", async () => {
  for (const p of ["/", "/branding", "/gibt-es-nicht"]) {
    const { headers } = await hole(p);
    assert.match(headers["content-security-policy"], /frame-ancestors 'none'/, p);
    assert.equal(headers["x-content-type-options"], "nosniff", p);
    assert.equal(headers["x-frame-options"], "DENY", p);
  }
});
