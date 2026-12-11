import fs from "node:fs";
import path from "node:path";
import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, "..");

const autotrade = fs.readFileSync(path.join(root, "apl_autotrade.lua"), "utf8");
const probe = fs.readFileSync(path.join(root, "apl_trade_probe.lua"), "utf8");

const checks = [
  [autotrade, "_winteraddons.json", "WinterHub filename"],
  [autotrade, 'InvokeServer("yes"', "accept remote command"],
  [autotrade, 'InvokeServer("ready"', "ready remote command"],
  [autotrade, "firesignal", "primary click method"],
  [autotrade, "TradeDone", "result panel"],
  [autotrade, "NOT READY", "ready state guard"],
  [autotrade, "BOTH READY", "countdown guard"],
  [autotrade, "APL_WINTERHUB_DISABLED", "safe test override"],
  [autotrade, "APL_MAX_TRADES", "single-trade override"],
  [probe, "TradeRequest", "request root"],
  [probe, "TradeDone", "result root"],
  [probe, "ROOT_NAMES", "trade roots"],
  [probe, "signals", "signal counters"],
  [probe, "__namecall", "remote capture hook"],
];

for (const [source, needle, label] of checks) {
  assert.ok(source.includes(needle), `missing ${label}: ${needle}`);
}

console.log(`apl source checks: ${checks.length} passed`);
