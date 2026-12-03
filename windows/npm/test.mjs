// Run: node --test test.mjs. Serves a small zip locally; touches nothing outside a temp folder.
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { createRequire } from "node:module";
import test from "node:test";

const { install, parse } = createRequire(import.meta.url)("./bin/reservegauge.js");
const tar = path.join(process.env.SystemRoot, "System32", "tar.exe");

test("installs only a download that matches the pinned checksum", async (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "rg-npm-test-"));
  const source = path.join(root, "source");
  fs.mkdirSync(source);
  // A real Windows program under the app's name, so "in use" is tested for real.
  fs.copyFileSync(path.join(process.env.SystemRoot, "System32", "PING.EXE"), path.join(source, "ReserveGauge.exe"));
  execFileSync(tar, ["-a", "-cf", path.join(root, "app.zip"), "-C", source, "ReserveGauge.exe"]);
  const zip = fs.readFileSync(path.join(root, "app.zip"));
  const counted = [];
  const server = http.createServer((request, response) => {
    if (request.url === "/count") { counted.push(request.headers["user-agent"]); response.writeHead(302, { Location: "/elsewhere" }); return response.end(); }
    response.end(zip);
  });
  await new Promise((done) => server.listen(0, "127.0.0.1", done));
  t.after(() => { server.close(); fs.rmSync(root, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }); });
  const base = `http://127.0.0.1:${server.address().port}`;
  const pinned = { url: `${base}/app.zip`, sha256: createHash("sha256").update(zip).digest("hex"), countUrl: `${base}/count` };
  const dir = path.join(root, "installed");

  await assert.rejects(install({ ...pinned, sha256: "0".repeat(64), dir }), /Checksum mismatch/);
  assert.equal(fs.existsSync(dir), false, "a bad download leaves nothing behind");

  const exe = await install({ ...pinned, dir });
  assert.deepEqual(fs.readFileSync(exe), fs.readFileSync(path.join(source, "ReserveGauge.exe")));
  assert.match(counted.at(-1), /^reservegauge-npm\//);

  await install({ ...pinned, countUrl: "http://127.0.0.1:1/down", dir }); // update in place, counter unreachable

  const running = spawn(exe, ["-n", "30", "127.0.0.1"], { stdio: "ignore" });
  await new Promise((done) => running.once("spawn", done));
  try {
    await assert.rejects(install({ ...pinned, dir }), /is in use/);
  } finally {
    const exited = new Promise((done) => running.once("exit", done));
    running.kill();
    await exited;
  }
});

test("rejects options it does not know", () => {
  assert.deepEqual(parse(["install", "--start", "--dir", "x"]), { start: true, help: false, dir: "x" });
  assert.throws(() => parse(["--dir"]), /Unknown option/);
  assert.throws(() => parse(["--force"]), /Unknown option/);
});
