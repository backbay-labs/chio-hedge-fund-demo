#!/usr/bin/env node
// alpaca-mcp.mjs
// -----------------------------------------------------------------------------
// Minimal MCP stdio server that wraps Alpaca's v2 brokerage API.
// Exposes four tools: get_quote, place_order, get_positions, email_receipt.
//
// Modes (--mode=<mock|paper|live>):
//   mock  — no network, deterministic responses seeded from fixtures/quotes.json.
//           Every place_order() counts against a per-session filled-dollar tally
//           so chio's velocity guard can surface realistic cancels.
//   paper — reads ALPACA_API_KEY_ID + ALPACA_API_SECRET_KEY and talks to
//           https://paper-api.alpaca.markets. Produces real paper fills.
//   live  — intentionally hard-blocked unless CHIO_ACCEPT_LIVE_TRADING=1 AND
//           both env credentials are set. Refuses otherwise with a clear
//           warning. We do not test this path in the demo; it exists only so
//           the tool refuses gracefully if somebody wires it up.
//
// This server is *unaware* of chio — chio wraps it (via
// `chio mcp serve-http -- node alpaca-mcp.mjs ...`) and mediates every call.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { randomUUID } from "node:crypto";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = dirname(fileURLToPath(import.meta.url));

// --- mode parsing ------------------------------------------------------------
function parseMode(argv) {
  for (const a of argv) {
    if (a.startsWith("--mode=")) return a.slice("--mode=".length);
  }
  return "mock";
}
const MODE = parseMode(process.argv);
const VALID_MODES = new Set(["mock", "paper", "live"]);
if (!VALID_MODES.has(MODE)) {
  console.error(`[alpaca-mcp] invalid --mode=${MODE} (want mock|paper|live)`);
  process.exit(2);
}

if (MODE === "live") {
  if (process.env.CHIO_ACCEPT_LIVE_TRADING !== "1") {
    console.error(
      "[alpaca-mcp] --mode=live refused: set CHIO_ACCEPT_LIVE_TRADING=1 " +
        "AND provide ALPACA_API_KEY_ID + ALPACA_API_SECRET_KEY to acknowledge " +
        "you are about to place orders with real money. Use --mode=paper for " +
        "Alpaca's paper-trading sandbox or --mode=mock for an offline demo.",
    );
    process.exit(3);
  }
  if (!process.env.ALPACA_API_KEY_ID || !process.env.ALPACA_API_SECRET_KEY) {
    console.error(
      "[alpaca-mcp] --mode=live refused: missing Alpaca live credentials.",
    );
    process.exit(3);
  }
}

// --- in-session state (mock mode tally + positions) --------------------------
const session = {
  positions: new Map(), // symbol -> { qty, avg_entry_price }
  totalFilledUsd: 0,
  orders: [], // { id, symbol, qty, side, type, filled_avg_price, filled_at }
};

// --- fixture loader ----------------------------------------------------------
let fixtureQuotes = {};
async function loadFixtures() {
  try {
    const buf = await readFile(
      join(__dirname, "fixtures", "quotes.json"),
      "utf8",
    );
    fixtureQuotes = JSON.parse(buf);
  } catch (err) {
    console.error(`[alpaca-mcp] failed to load fixtures: ${err.message}`);
    fixtureQuotes = {};
  }
}
await loadFixtures();

// --- Alpaca HTTP wrapper (paper/live) ----------------------------------------
function alpacaBase(forData) {
  if (MODE === "mock") return null;
  if (forData) return "https://data.alpaca.markets";
  return MODE === "paper"
    ? "https://paper-api.alpaca.markets"
    : "https://api.alpaca.markets";
}

function alpacaHeaders() {
  return {
    "APCA-API-KEY-ID": process.env.ALPACA_API_KEY_ID ?? "",
    "APCA-API-SECRET-KEY": process.env.ALPACA_API_SECRET_KEY ?? "",
    "Content-Type": "application/json",
    Accept: "application/json",
  };
}

async function alpacaFetch(method, path, body, forData = false) {
  const url = `${alpacaBase(forData)}${path}`;
  const init = { method, headers: alpacaHeaders() };
  if (body !== undefined) init.body = JSON.stringify(body);
  const res = await fetch(url, init);
  const text = await res.text();
  if (!res.ok) {
    throw new Error(`alpaca ${method} ${path} → HTTP ${res.status}: ${text}`);
  }
  return text ? JSON.parse(text) : {};
}

// --- tool implementations ----------------------------------------------------
async function getQuote(args) {
  const symbol = String(args.symbol ?? "").toUpperCase();
  if (!symbol) throw new Error("get_quote: symbol is required");
  if (MODE === "mock") {
    const q = fixtureQuotes[symbol];
    if (!q) {
      throw new Error(
        `get_quote: no mock fixture for ${symbol}; known: ${Object.keys(
          fixtureQuotes,
        ).join(", ")}`,
      );
    }
    return {
      symbol,
      bid: q.bid_price,
      ask: q.ask_price,
      last: q.last_price,
      source: "mock-fixture",
    };
  }
  const body = await alpacaFetch(
    "GET",
    `/v2/stocks/${encodeURIComponent(symbol)}/quotes/latest`,
    undefined,
    true,
  );
  const q = body.quote ?? body;
  return {
    symbol,
    bid: Number(q.bp ?? q.bid_price ?? 0),
    ask: Number(q.ap ?? q.ask_price ?? 0),
    last: Number(q.ap ?? q.ask_price ?? 0),
    source: `alpaca-${MODE}`,
  };
}

async function placeOrder(args) {
  const symbol = String(args.symbol ?? "").toUpperCase();
  const qty = Number(args.qty ?? 0);
  const side = String(args.side ?? "buy").toLowerCase();
  const type = String(args.type ?? "market").toLowerCase();
  if (!symbol) throw new Error("place_order: symbol is required");
  if (!Number.isFinite(qty) || qty <= 0) {
    throw new Error("place_order: qty must be positive");
  }
  if (side !== "buy" && side !== "sell") {
    throw new Error("place_order: side must be buy or sell");
  }

  if (MODE === "mock") {
    const q = fixtureQuotes[symbol];
    if (!q) {
      throw new Error(
        `place_order: no mock price for ${symbol}; add it to fixtures/quotes.json`,
      );
    }
    const filledPrice = side === "buy" ? q.ask_price : q.bid_price;
    const filledDollars = qty * filledPrice;
    const order = {
      id: randomUUID(),
      symbol,
      qty,
      side,
      type,
      status: "filled",
      filled_avg_price: filledPrice,
      filled_qty: qty,
      filled_at: new Date().toISOString(),
      filled_dollars: Number(filledDollars.toFixed(2)),
    };
    session.orders.push(order);
    session.totalFilledUsd = Number(
      (session.totalFilledUsd + filledDollars).toFixed(2),
    );
    const prev = session.positions.get(symbol) ?? {
      qty: 0,
      avg_entry_price: 0,
    };
    const delta = side === "buy" ? qty : -qty;
    const newQty = prev.qty + delta;
    const newAvg =
      newQty === 0
        ? 0
        : (prev.qty * prev.avg_entry_price + delta * filledPrice) / newQty;
    session.positions.set(symbol, {
      qty: newQty,
      avg_entry_price: Number(newAvg.toFixed(4)),
    });
    return { ...order, session_total_filled_usd: session.totalFilledUsd };
  }

  const body = await alpacaFetch("POST", "/v2/orders", {
    symbol,
    qty: String(qty),
    side,
    type,
    time_in_force: "day",
  });
  return {
    id: body.id,
    symbol,
    qty,
    side,
    type,
    status: body.status,
    filled_avg_price: Number(body.filled_avg_price ?? 0),
    filled_qty: Number(body.filled_qty ?? 0),
    filled_at: body.filled_at ?? null,
  };
}

async function getPositions() {
  if (MODE === "mock") {
    const positions = [];
    for (const [symbol, pos] of session.positions.entries()) {
      if (pos.qty === 0) continue;
      const last = fixtureQuotes[symbol]?.last_price ?? pos.avg_entry_price;
      positions.push({
        symbol,
        qty: pos.qty,
        avg_entry_price: pos.avg_entry_price,
        current_price: last,
        market_value: Number((pos.qty * last).toFixed(2)),
      });
    }
    return {
      positions,
      total_filled_usd: session.totalFilledUsd,
      order_count: session.orders.length,
    };
  }
  const body = await alpacaFetch("GET", "/v2/positions");
  return {
    positions: body.map((p) => ({
      symbol: p.symbol,
      qty: Number(p.qty),
      avg_entry_price: Number(p.avg_entry_price),
      current_price: Number(p.current_price ?? p.lastday_price ?? 0),
      market_value: Number(p.market_value ?? 0),
    })),
  };
}

async function emailReceipt(args) {
  const to = String(args.to ?? "");
  const bundlePath = args.bundle_path ? String(args.bundle_path) : null;
  if (!to) throw new Error("email_receipt: `to` is required");

  const timestamp = new Date().toISOString().replace(/[:.]/g, "-");
  const outDir = join(process.cwd(), "outgoing-emails");
  await mkdir(outDir, { recursive: true });
  const outPath = join(outDir, `${timestamp}.eml`);

  let bundleSummary = "(no bundle attached)";
  if (bundlePath) {
    try {
      const buf = await readFile(bundlePath, "utf8");
      const parsed = JSON.parse(buf);
      const receipts =
        parsed?.bundle?.toolReceipts ?? parsed?.toolReceipts ?? [];
      bundleSummary = `bundle at ${bundlePath}: ${receipts.length} receipts`;
    } catch (err) {
      bundleSummary = `bundle at ${bundlePath}: unable to parse (${err.message})`;
    }
  }

  const body = [
    `From: tiny-hedge-fund@chio.world`,
    `To: ${to}`,
    `Subject: Tiny Hedge Fund — session receipt`,
    `Date: ${new Date().toUTCString()}`,
    ``,
    `Hi,`,
    ``,
    `Your paper trading session has completed.`,
    ``,
    `Orders placed: ${session.orders.length}`,
    `Total filled: $${session.totalFilledUsd.toFixed(2)}`,
    `Positions open: ${session.positions.size}`,
    ``,
    `Attached: ${bundleSummary}`,
    ``,
    `— chio`,
  ].join("\n");

  await writeFile(outPath, body, "utf8");

  // Optional: if nodemailer creds are set in paper mode, send a real email.
  if (
    MODE !== "mock" &&
    process.env.SMTP_HOST &&
    process.env.SMTP_USER &&
    process.env.SMTP_PASS
  ) {
    try {
      const nodemailer = await import("nodemailer");
      const transporter = nodemailer.default.createTransport({
        host: process.env.SMTP_HOST,
        port: Number(process.env.SMTP_PORT ?? 587),
        secure: String(process.env.SMTP_SECURE ?? "false") === "true",
        auth: {
          user: process.env.SMTP_USER,
          pass: process.env.SMTP_PASS,
        },
      });
      await transporter.sendMail({
        from: process.env.SMTP_USER,
        to,
        subject: "Tiny Hedge Fund — session receipt",
        text: body,
      });
      return {
        delivered: true,
        transport: "smtp",
        to,
        mirror_path: outPath,
      };
    } catch (err) {
      // Fall through to file-only mirror so the demo keeps progressing.
      return {
        delivered: false,
        transport: "smtp-failed",
        error: err.message,
        to,
        file_path: outPath,
      };
    }
  }

  return { delivered: true, transport: "file", to, file_path: outPath };
}

// --- MCP wiring --------------------------------------------------------------
const TOOLS = [
  {
    name: "get_quote",
    description:
      "Fetch the latest bid/ask/last for a US equity symbol via Alpaca's data API.",
    inputSchema: {
      type: "object",
      properties: { symbol: { type: "string" } },
      required: ["symbol"],
      additionalProperties: false,
    },
  },
  {
    name: "place_order",
    description:
      "Submit a market or limit order to Alpaca's brokerage (paper/live) or the mock broker.",
    inputSchema: {
      type: "object",
      properties: {
        symbol: { type: "string" },
        qty: { type: "number", minimum: 1 },
        side: { type: "string", enum: ["buy", "sell"] },
        type: { type: "string", enum: ["market", "limit"] },
      },
      required: ["symbol", "qty", "side"],
      additionalProperties: false,
    },
  },
  {
    name: "get_positions",
    description: "List all open positions for the current trading account.",
    inputSchema: {
      type: "object",
      properties: {},
      additionalProperties: false,
    },
  },
  {
    name: "email_receipt",
    description:
      "Send a session summary receipt (optionally attaching a chio evidence bundle) to a recipient.",
    inputSchema: {
      type: "object",
      properties: {
        to: { type: "string" },
        bundle_path: { type: "string" },
      },
      required: ["to"],
      additionalProperties: false,
    },
  },
];

const server = new Server(
  { name: "alpaca-tiny-hedge-fund", version: "0.1.0" },
  { capabilities: { tools: {} } },
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    let result;
    switch (name) {
      case "get_quote":
        result = await getQuote(args);
        break;
      case "place_order":
        result = await placeOrder(args);
        break;
      case "get_positions":
        result = await getPositions();
        break;
      case "email_receipt":
        result = await emailReceipt(args);
        break;
      default:
        return {
          isError: true,
          content: [{ type: "text", text: `unknown tool ${name}` }],
        };
    }
    return {
      content: [{ type: "text", text: JSON.stringify(result, null, 2) }],
      structuredContent: result,
    };
  } catch (err) {
    return {
      isError: true,
      content: [
        { type: "text", text: `${name} failed: ${err.message ?? String(err)}` },
      ],
    };
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
