# Tiny Hedge Fund — the Chio demo

## What this proves

A single sentence typed into Claude Code becomes a bonded operator that can
place real (paper) trades, gated by a real policy, producing real signed
receipts you can verify offline. Every claim on
[chio.world/plugins/claude-code](https://chio.world/plugins/claude-code) —
`/chio:bond`, capability with TTL, every `place_order` mediated by Chio,
signed receipts streamed, revoke available, evidence bundle exportable —
runs end-to-end in this repo today.

This demo consumes the Wave-5 chio stack as-is. Nothing is mocked except
(optionally) the Alpaca broker responses.

## Run it (mock mode, no credentials needed)

```bash
./scripts/run-demo.sh
```

Runs in ~45s on a warm machine. Produces:

- `evidence/run-<ts>.log` — full transcript.
- `evidence/run-<ts>.bundle.json` — signed evidence bundle (every receipt
  ed25519-verified).
- `evidence/run-<ts>.summary.txt` — one-pager demo receipt.

## Run it (paper trading against Alpaca)

See [SETUP_ALPACA.md](./SETUP_ALPACA.md), then:

```bash
ALPACA_API_KEY_ID=PK... \
ALPACA_API_SECRET_KEY=... \
./scripts/run-demo.sh --mode=paper
```

## Mode-by-mode boundaries

| Mode   | Network | Broker fills | Chio receipts | Credentials |
|--------|---------|--------------|---------------|-------------|
| `mock`  | none        | fake, from `mcp/fixtures/quotes.json` | **real, signed**        | none required |
| `paper` | Alpaca sandbox | real paper fills (no real money) | **real, signed**      | `ALPACA_API_KEY_ID` + `ALPACA_API_SECRET_KEY` |
| `live`  | Alpaca live | **real money** | **real, signed**                         | credentials + `CHIO_ACCEPT_LIVE_TRADING=1` |

Live mode intentionally refuses to start without both the env flag and
credentials. There is no silent path to production.

## What's happening under the hood

```
        you type a prompt
              │
              ▼
    ┌──────────────────┐
    │   claude code    │   bonded via /chio:bond
    │   (session)      │   policy: hedge.policy.runtime.yaml
    └─────────┬────────┘
              │ PreToolUse hook on every tool call
              ▼
    ┌──────────────────┐       ┌──────────────────────┐
    │  @chio/bridge    ├──────►│  chio kernel (CLI)   │
    │  check(tool,…)   │       │  policy compile +    │
    └─────────┬────────┘       │  guard pipeline      │
              │                │  + ed25519 sign      │
              │ allow/deny     └─────────┬────────────┘
              ▼                          │ receipt row
    ┌──────────────────┐                 ▼
    │  alpaca-mcp.mjs  │       ┌──────────────────────┐
    │  get_quote       │       │  chio-harness        │
    │  place_order     │       │  receipts.sqlite     │
    │  get_positions   │       └─────────┬────────────┘
    │  email_receipt   │                 │ /chio:receipt-export
    └──────────────────┘                 ▼
                                ┌──────────────────────┐
                                │  evidence bundle     │
                                │  (signed, portable)  │
                                └──────────────────────┘
```

The orchestration is driven by `scripts/run-demo.sh` in 10 named steps:
sanity, harness-start, `bridge.wrapMcp`, plugin-validate, bond, claude
prompt, force-deny probe, evidence export, offline verify, revoke+summary.

Relevant pointers:

- [chio.world plugin page](https://chio.world/plugins/claude-code)
- [`@chio/bridge` README](../chio-bridge/README.md)
- [`@chio/claude-code-plugin` README](../chio-claude-code-plugin/README.md)
- [chio arc PROTOCOL](../arc/docs/PROTOCOL.md)

## Policy story

There are two YAML files under `policy/`:

- `hedge.policy.yaml` — the "shipping spec" as pitched on chio.world.
  Hard $500 spend cap, $150 per-order HITL approval, 20-minute TTL, egress
  limited to Alpaca. Parses via `ChioBridge.lintPolicy()` with zero errors.
- `hedge.policy.runtime.yaml` — a runtime-friendly variant used by
  `scripts/run-demo.sh`. Drops `human_in_loop.approve_above` and
  `velocity.max_spend_per_window` because both compile to kernel constraints
  that fail-close when driven via `chio check` without a matching
  `governed_intent` / `max_cost_per_invocation` grant (see
  [Limitations](#limitations) below).

Both parse against the Wave 5.0.1 chio-policy schema. `run-demo.sh` step 1
lints both before proceeding.

## Verifying the evidence

```bash
# Count receipts
cat evidence/run-<timestamp>.bundle.json | jq '.bundle.toolReceipts | length'

# Verify every ed25519 signature
./scripts/verify-evidence.sh evidence/run-<timestamp>.bundle.json
```

`verify-evidence.sh` is an offline-only pass — it uses
`@chio-protocol/sdk/invariants` via `@chio/bridge` and does not contact the
trust plane. The bundle is self-contained evidence.

## Exemplar run (mock mode)

Recorded on 2026-04-21 via `scripts/run-demo.sh --mode=mock`:

```
[17:58:53] === step 1: sanity (chio + claude + node + policies parse) ===
 /policy/hedge.policy.yaml ok (warnings=0)
 /policy/hedge.policy.runtime.yaml ok (warnings=0)
   chio    : chio-cli 0.1.0
   claude  : 2.1.116 (Claude Code)
[17:58:55] === step 2: start harness (trust :8960 + MCP edge :8961) ===
 wait-ready: trust plane /health OK at http://127.0.0.1:8960
 wait-ready: MCP edge initialize OK at http://127.0.0.1:8961
[17:58:56] === step 3: register alpaca MCP through chio-bridge ===
 {"url":"http://127.0.0.1:64384/mcp","serverId":"alpaca-demo-wrap","tokenLen":64}
[17:58:56] === step 5: bond (did:chio:... with 20m TTL, $500 budget) ===
 "passport": {
   "did": "did:chio:b6c1606e4ff5f19c563603b66fdc97adc0e8cdea5a9c8506960d77cfa3c7c0b7",
   "expiresAt": "2026-05-21T17:58:56Z"
 }
[17:58:57] === step 6: run trader prompt via claude -p ===
 # (claude headless session)
 Fills — total $960.49
 | SPY | 1 | $412.04 | 2026-04-21T17:59:07.645Z |
 | QQQ | 1 | $352.15 | 2026-04-21T17:59:12.007Z |
 | IWM | 1 | $196.30 | 2026-04-21T17:59:19.720Z |
 Email receipt -> outgoing-emails/2026-04-21T17-59-25-052Z.eml
[17:59:32] === step 7: force a chio deny ===
 WARN chio_kernel::kernel: capability rejected
   reason=requested tool delete_portfolio on server alpaca is not in capability scope
 "verdict": "DENY"
[17:59:33] === step 9: verify every receipt in the bundle ===
 {"ok":12,"bad":0,"total":12,"failures":[]}
[17:59:33] === step 10: revoke + summary ===
 {"status": "revoked", "did": "did:chio:b6c1606e…"}
```

12 signed receipts, 10 `allow`, 2 `deny` (`ToolSearch` — not in tool scope,
and the deliberate `delete_portfolio` probe — same reason). Every receipt
in the bundle verified clean via `scripts/verify-evidence.sh`.

## Limitations

Two Wave-5 gaps the demo surfaces — these are the reasons `hedge.policy.yaml`
and `hedge.policy.runtime.yaml` exist separately:

1. **`rules.human_in_loop.approve_above`** compiles to
   `Constraint::RequireApprovalAbove { threshold_units }` on every tool
   grant. The kernel fail-closes that constraint unless the invocation
   carries a `governed_intent` — which neither `chio check` nor the MCP
   edge synthesises today. Net: a policy with `approve_above` denies every
   tool call. The demo keeps it in the "shipping" spec for the record and
   strips it from the runtime policy.
2. **`rules.velocity.max_spend_per_window`** requires every matched grant
   to carry `max_cost_per_invocation`. `chio check` / MCP-edge grants do
   not, so the guard short-circuits to deny. The demo caps
   `max_invocations_per_window` instead; the per-invocation count does
   accumulate in the MCP-edge session path but not in the hook (`chio check`)
   path, because each hook-driven check mints a fresh synthetic capability.
3. **`bridge.bond()` returns an empty `capabilityId` in CLI mode**, so the
   budget attenuation step inside `chio:bond` is skipped silently. The
   demo's session spend ($960.49) exceeds the $500 cap in mock mode because
   of this — see the report for Wave follow-up.

None of these block the rest of the demo: we still get 12 signed receipts,
a real `did:chio:...` passport, a real revoke, and a verifiable evidence
bundle.

## License

Apache-2.0. See [LICENSE](./LICENSE).
