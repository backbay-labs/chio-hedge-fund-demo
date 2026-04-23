#!/usr/bin/env node
// Cost oracle for the tiny-hedge-fund demo. The chio-claude-code-plugin
// PreToolUse hook loads this module when CHIO_COST_ORACLE_PATH points at
// it, and calls `estimate(toolName, params)` to convert a tool call into
// a per-invocation USD cost. The bridge then threads that cost through
// the trust-plane mediation endpoint (POST /v1/budgets/authorize-exposure)
// so a bonded session enforces a cumulative budget cap across tool calls.
//
// The demo's quotes fixture is the ground truth for prices under
// --mode=mock. For live/paper mode, a real quote lookup would plug in
// here; for the mock demo we only need deterministic cents.

import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = dirname(fileURLToPath(import.meta.url));

let quotesCache;
function loadQuotes() {
  if (quotesCache) return quotesCache;
  const path = join(__dirname, "..", "mcp", "fixtures", "quotes.json");
  try {
    quotesCache = JSON.parse(readFileSync(path, "utf8"));
  } catch {
    quotesCache = {};
  }
  return quotesCache;
}

export async function estimate(toolName, params) {
  if (toolName !== "place_order") return 0;
  const p = params ?? {};
  const symbol = typeof p.symbol === "string" ? p.symbol.toUpperCase() : undefined;
  const qty = Number(p.qty ?? p.quantity ?? 0);
  if (!symbol || !Number.isFinite(qty) || qty <= 0) return 0;
  const quotes = loadQuotes();
  const quote = quotes[symbol];
  if (!quote) return 0;
  const price = Number(quote.ask_price ?? quote.last_price ?? 0);
  if (!Number.isFinite(price) || price <= 0) return 0;
  return qty * price;
}
