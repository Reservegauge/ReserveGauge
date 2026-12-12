#!/usr/bin/env node
"use strict";
// Installs the ReserveGauge Windows preview: downloads the release this package
// version pins, checks its SHA-256 and unzips it. No install scripts, no dependencies.
const { execFileSync, spawn } = require("node:child_process");
const { createHash } = require("node:crypto");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const pkg = require("../package.json");
const USAGE = `ReserveGauge ${pkg.version} for Windows (preview)

  npx -y reservegauge             install or update
  npx -y reservegauge --start     install, then start it
  npx -y reservegauge --dir PATH  install somewhere else

Mac: brew install --cask reservegauge/tap/reservegauge`;

function parse(args) {
  const options = { start: false, help: false, dir: null };
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--start") options.start = true;
    else if (args[i] === "--help" || args[i] === "-h") options.help = true;
    else if (args[i] === "--dir" && args[i + 1] && !args[i + 1].startsWith("--")) options.dir = args[++i];
    else if (args[i] !== "install") throw new Error(`Unknown option: ${args[i]}\n\n${USAGE}`);
  }
  return options;
}

/** A running exe cannot be opened for writing, so this finds it without listing processes. */
function assertNotRunning(exe) {
  try {
    fs.closeSync(fs.openSync(exe, "r+"));
  } catch (error) {
    if (error.code === "ENOENT") return;
    throw new Error(`${exe} is in use. Exit ReserveGauge (right-click the taskbar readings, then Exit) and run this again.`);
  }
}

async function install({ url, sha256, countUrl, dir }) {
  const exe = path.join(dir, "ReserveGauge.exe");
  assertNotRunning(exe);

  // Counted on reservegauge.com like a press of the website's download button.
  // The file always comes from the pinned address, and a failed count changes nothing.
  if (countUrl) {
    await fetch(countUrl, { redirect: "manual", headers: { "User-Agent": `reservegauge-npm/${pkg.version}` }, signal: AbortSignal.timeout(5000) })
      .catch(() => {});
  }

  const response = await fetch(url, { signal: AbortSignal.timeout(10 * 60_000) });
  if (!response.ok) throw new Error(`Download failed: HTTP ${response.status} from ${url}`);
  const bytes = Buffer.from(await response.arrayBuffer());
  const actual = createHash("sha256").update(bytes).digest("hex");
  if (actual !== sha256) throw new Error(`Checksum mismatch, nothing installed.\nExpected ${sha256}\nReceived ${actual}`);

  const work = fs.mkdtempSync(path.join(os.tmpdir(), "reservegauge-"));
  try {
    const zip = path.join(work, "app.zip");
    const unpacked = path.join(work, "app");
    fs.writeFileSync(zip, bytes);
    fs.mkdirSync(unpacked);
    // Windows' own tar reads zip files. The full path avoids a different tar on PATH.
    execFileSync(path.join(process.env.SystemRoot || "C:\\Windows", "System32", "tar.exe"), ["-xf", zip, "-C", unpacked]);
    assertNotRunning(exe);
    fs.mkdirSync(dir, { recursive: true });
    fs.cpSync(unpacked, dir, { recursive: true, force: true });
  } finally {
    fs.rmSync(work, { recursive: true, force: true });
  }
  return exe;
}

async function main(args) {
  const options = parse(args);
  if (options.help) return console.log(USAGE);
  if (process.platform !== "win32" || process.arch !== "x64") {
    throw new Error("This installs the Windows preview (64-bit Windows 11).\nMac: brew install --cask reservegauge/tap/reservegauge");
  }
  const dir = path.resolve(options.dir || path.join(process.env.LOCALAPPDATA || path.join(os.homedir(), "AppData", "Local"), "Programs", "ReserveGauge"));
  console.log(`Downloading ReserveGauge ${pkg.version} (about 70 MB)...`);
  const exe = await install({ ...pkg.reservegauge, dir });
  console.log(`Installed and checksum verified: ${exe}`);
  console.log("This preview is not code-signed. Later versions install from Check for updates in the dashboard.");
  if (options.start) {
    spawn(exe, [], { detached: true, stdio: "ignore" }).unref();
    console.log("Started. The readings appear on the taskbar.");
  } else {
    console.log(`Start it with: Start-Process "${exe}"`);
  }
}

module.exports = { install, parse };

if (require.main === module) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(error.message);
    process.exitCode = 1;
  });
}
