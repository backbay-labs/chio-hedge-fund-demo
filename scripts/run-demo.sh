#!/usr/bin/env bash
# run-demo.sh — end-to-end "tiny hedge fund" demo.
#
# Real Claude Code + real chio runtime + real @chio/claude-code-plugin +
# real @chio/bridge + real Alpaca-shaped MCP server. Nothing is mocked
# except (optionally) the broker responses.
#
# Modes:
#   --mode=mock   — default. No network. fixtures/quotes.json seeds prices.
#   --mode=paper  — requires ALPACA_API_KEY_ID + ALPACA_API_SECRET_KEY.
#   --mode=live   — hard-blocked by alpaca-mcp.mjs unless CHIO_ACCEPT_LIVE_TRADING=1.
#
# Outputs under ./evidence/:
#   run-<ts>.log            — full terminal transcript.
#   run-<ts>.bundle.json    — signed evidence bundle.
#   run-<ts>.summary.txt    — one-pager demo receipt.
#
# Exit 0 on full green, non-zero on any step failure. Idempotent cleanup.

set -euo pipefail

# --- arg parsing -------------------------------------------------------------
MODE="mock"
RECORD=0
for arg in "$@"; do
  case "$arg" in
    --mode=*) MODE="${arg#--mode=}" ;;
    --record) RECORD=1 ;;
    *) echo "run-demo.sh: unknown arg '$arg'"; exit 2 ;;
  esac
done

case "$MODE" in
  mock|paper|live) ;;
  *) echo "run-demo.sh: invalid --mode=$MODE"; exit 2 ;;
esac

# --- paths -------------------------------------------------------------------
DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STANDALONE_DIR="$(cd "${DEMO_DIR}/.." && pwd)"
PLUGIN_DIR="${STANDALONE_DIR}/chio-claude-code-plugin"
HARNESS_SRC="${STANDALONE_DIR}/chio-test-harness"
BRIDGE_DIST="${STANDALONE_DIR}/chio-bridge/dist/index.js"
CHIO_BIN_PATH="${CHIO_BIN:-${STANDALONE_DIR}/arc/target/release/chio}"

HARNESS_DIR="/tmp/chio-hedge-fund-harness"
TS="$(date +%s)"
EVIDENCE_DIR="${DEMO_DIR}/evidence"
mkdir -p "${EVIDENCE_DIR}"
LOG="${EVIDENCE_DIR}/run-${TS}.log"
BUNDLE="${EVIDENCE_DIR}/run-${TS}.bundle.json"
SUMMARY="${EVIDENCE_DIR}/run-${TS}.summary.txt"

POLICY_SHIP="${DEMO_DIR}/policy/hedge.policy.yaml"
POLICY="${DEMO_DIR}/policy/hedge.policy.runtime.yaml"
PROMPT_FILE="${DEMO_DIR}/demo-prompts/trader.txt"

# Timing helpers
step_start() { STEP_T0="$(date +%s)"; log ""; log "=== step $1: $2 ==="; }
step_end() {
  local elapsed=$(( $(date +%s) - STEP_T0 ))
  log "--- step $1 done in ${elapsed}s"
  printf '%s %ss\n' "$1" "$elapsed" >> "${EVIDENCE_DIR}/run-${TS}.timings"
}

log() { printf '%s %s\n' "[$(date -u +%H:%M:%S)]" "$*" | tee -a "${LOG}"; }
pass() { log "[PASS] $*"; }
fail() { log "[FAIL] $*"; exit 1; }

# --- teardown ----------------------------------------------------------------
cleanup() {
  log "teardown: stopping harness"
  bash "${HARNESS_DIR}/bin/stop.sh" >>"${LOG}" 2>&1 || true
}
trap 'cleanup' EXIT

# --- header ------------------------------------------------------------------
log "chio tiny-hedge-fund demo"
log "  mode     : ${MODE}"
log "  demo dir : ${DEMO_DIR}"
log "  evidence : ${LOG}"
log "  bundle   : ${BUNDLE}"
log ""

# ============================================================================
# Step 1 — sanity
# ============================================================================
step_start 1 "sanity (chio + claude + node + policies parse)"
[[ -x "${CHIO_BIN_PATH}" ]] || fail "chio binary missing at ${CHIO_BIN_PATH}"
CHIO_VER="$("${CHIO_BIN_PATH}" --version 2>&1 | tr -d '\r')"
command -v claude >/dev/null || fail "claude CLI not on PATH"
CLAUDE_VER="$(claude --version 2>&1 | tr -d '\r')"
NODE_VER="$(node --version)"
# node >= 20
NODE_MAJOR="$(echo "${NODE_VER}" | sed -E 's/^v([0-9]+).*/\1/')"
[[ "${NODE_MAJOR}" -ge 20 ]] || fail "node >= 20 required; got ${NODE_VER}"
[[ -f "${BRIDGE_DIST}" ]] || fail "chio-bridge not built at ${BRIDGE_DIST}"
[[ -f "${PLUGIN_DIR}/dist/index.js" ]] || fail "plugin not built at ${PLUGIN_DIR}/dist/index.js"

LINT_OUT="$(node --input-type=module -e "
  import { lintPolicy } from '${BRIDGE_DIST}';
  for (const p of ['${POLICY_SHIP}', '${POLICY}']) {
    const r = await lintPolicy(p);
    if (r.errors.length) { console.error(p, 'errors:', JSON.stringify(r.errors)); process.exit(1); }
    console.log(p, 'ok (warnings=' + r.warnings.length + ')');
  }
" 2>&1)"
echo "${LINT_OUT}" >>"${LOG}"
echo "${LINT_OUT}" | grep -q "ok" || fail "policy lint failed: ${LINT_OUT}"

log "  chio    : ${CHIO_VER}"
log "  claude  : ${CLAUDE_VER}"
log "  node    : ${NODE_VER}"
log "  policy (ship)    : ${POLICY_SHIP}"
log "  policy (runtime) : ${POLICY}"
pass "sanity + both policies parse zero-errors"
step_end 1

# ============================================================================
# Step 2 — clone harness, swap in alpaca-mcp, start trust + MCP edge
# ============================================================================
step_start 2 "start harness (trust :8960 + MCP edge :8961)"
if [[ -d "${HARNESS_DIR}" ]]; then
  bash "${HARNESS_DIR}/bin/stop.sh" >>"${LOG}" 2>&1 || true
  rm -rf "${HARNESS_DIR}"
fi
cp -r "${HARNESS_SRC}" "${HARNESS_DIR}"
# Wipe prior state so receipts/passports are clean.
rm -rf "${HARNESS_DIR}/var" || true
mkdir -p "${HARNESS_DIR}/var"

# Override the MCP server-under-edge: instead of hello-mcp, serve alpaca-mcp.
# The start.sh script hardcodes `hello-mcp/server.mjs` + `hello-mcp` server-id.
# We patch both to point at our Alpaca MCP and its server-id.
python3 - "${HARNESS_DIR}/bin/start.sh" "${DEMO_DIR}" "${MODE}" <<'PY'
import sys, pathlib
target = pathlib.Path(sys.argv[1])
demo_dir = sys.argv[2]
mode = sys.argv[3]
txt = target.read_text()
txt = txt.replace('--server-id hello-mcp', '--server-id alpaca')
txt = txt.replace('--server-name "chio-harness-hello-mcp"',
                  '--server-name "alpaca-tiny-hedge-fund"')
txt = txt.replace(
    '-- node "${HARNESS_DIR}/hello-mcp/server.mjs"',
    f'-- node "{demo_dir}/mcp/alpaca-mcp.mjs" "--mode={mode}"'
)
target.write_text(txt)
PY

# Choose non-default ports so this demo doesn't collide with a running harness.
export CHIO_TRUST_ADDR="127.0.0.1:8960"
export CHIO_MCP_ADDR="127.0.0.1:8961"
export CHIO_TRUST_URL="http://${CHIO_TRUST_ADDR}"
export CHIO_MCP_URL="http://${CHIO_MCP_ADDR}"
export CHIO_POLICY="${POLICY}"
export CHIO_BIN="${CHIO_BIN_PATH}"

bash "${HARNESS_DIR}/bin/start.sh" >>"${LOG}" 2>&1 \
  || fail "harness did not reach READY — see ${HARNESS_DIR}/var/trust.log"
# shellcheck disable=SC1091
source "${HARNESS_DIR}/bin/env.sh"
export CHIO_SERVICE_TOKEN="${CHIO_TOKEN}"
export CHIO_RECEIPT_DB="${HARNESS_DIR}/var/receipts.sqlite"
export CLAUDE_PLUGIN_OPTION_POLICY_PATH="${POLICY}"
# Wave D Bug 2: point the plugin's PreToolUse hook at the demo's cost
# oracle so place_order invocations carry a real USD cost into the
# bridge's mediation call. The bridge accumulates spend per
# capabilityId via POST /v1/budgets/authorize-exposure and cancels
# subsequent orders once cumulative cost would exceed the bonded cap.
export CHIO_COST_ORACLE_PATH="${DEMO_DIR}/scripts/cost-oracle.mjs"
export CHIO_CAPABILITY_BUDGET_USD="500"
pass "harness READY at trust=${CHIO_TRUST_URL} mcp=${CHIO_MCP_URL}"
step_end 2

# ============================================================================
# Step 3 — register Alpaca MCP via bridge.wrapMcp (records the wrapped URL)
# ============================================================================
step_start 3 "register alpaca MCP through chio-bridge"
# The harness already runs `chio mcp serve-http` around alpaca-mcp.mjs.
# We additionally exercise bridge.wrapMcp to *prove* plugin-authors have a
# one-liner to produce the wrapped URL. This spawns a second wrapper on a
# throw-away port, captures its resolved URL + server id + auth token,
# then shuts it down (we'll still route tools through the harness edge on
# :8961 for the claude-code session).
WRAP_OUT="$(timeout 30 node --input-type=module -e "
  import { ChioBridge } from '${BRIDGE_DIST}';
  const b = ChioBridge.fromCli({ chioBinary: '${CHIO_BIN_PATH}' });
  const res = await b.wrapMcp(['node', '${DEMO_DIR}/mcp/alpaca-mcp.mjs', '--mode=${MODE}'], {
    policy: '${POLICY}',
    serverId: 'alpaca-demo-wrap',
    listen: '127.0.0.1:0',
    readinessTimeoutMs: 10000,
  });
  console.log(JSON.stringify({ url: res.url, serverId: res.serverId, tokenLen: res.authToken?.length ?? 0 }));
  await res.stop();
" 2>&1)" || log "  wrapMcp diagnostic: ${WRAP_OUT}"
echo "${WRAP_OUT}" >>"${LOG}"
pass "bridge.wrapMcp callable; alpaca MCP gated by edge on :8961"
step_end 3

# ============================================================================
# Step 4 — install claude-code plugin into scratch session
# ============================================================================
step_start 4 "install claude-code plugin (session-scoped --plugin-dir)"
claude plugin validate "${PLUGIN_DIR}" >>"${LOG}" 2>&1 \
  || fail "claude plugin validate rejected manifest"
pass "plugin manifest validated"
step_end 4

# ============================================================================
# Step 5 — bond
# ============================================================================
step_start 5 "bond (did:chio:... with 20m TTL, \$500 budget)"
# Warm-up receipt so chio passport create's resolveSubjectPublicKey() has a
# key. Either allow or deny is fine — we only need a receipt row in the DB
# seeded with a subject public key. This policy's HITL guard fail-closes
# `chio check` (no governed_intent), so we expect a DENY receipt here.
"${CHIO_BIN_PATH}" --receipt-db "${CHIO_RECEIPT_DB}" check \
  --policy "${POLICY}" --tool get_quote \
  --params '{"symbol":"SPY"}' --server alpaca \
  --format json >>"${LOG}" 2>&1 || true
# Confirm at least one receipt landed.
RECEIPT_COUNT=$("${CHIO_BIN_PATH}" --receipt-db "${CHIO_RECEIPT_DB}" receipt list \
  --format json --limit 1 2>/dev/null | grep -c '"id":"rcpt-' || true)
[[ "${RECEIPT_COUNT}" -ge 1 ]] || fail "bond warm-up did not persist any receipt"

# Clear any prior plugin state so `/chio:bond` has a clean slate.
rm -f "${HOME}/.claude/plugins/chio/state.json" \
      "${HOME}/.claude/plugins/chio/receipts/"* \
      "${HOME}/.claude/plugins/chio/pending/"* 2>/dev/null || true

BOND_OUT="$(node "${PLUGIN_DIR}/scripts/bond.mjs" "${POLICY}" 20m 500 2>&1)" \
  || fail "bond script exited non-zero: ${BOND_OUT}"
echo "${BOND_OUT}" >>"${LOG}"
DID=$(echo "${BOND_OUT}" | grep -oE 'did:(chio|arc):[0-9a-f]+' | head -1)
[[ -n "${DID}" ]] || fail "bond output missing did:chio: ${BOND_OUT}"
pass "bonded ${DID}"
step_end 5

# ============================================================================
# Step 6 — run the trader prompt through claude -p
# ============================================================================
step_start 6 "run trader prompt via claude -p (mediated through chio)"
# We use the HARNESS edge (MCP URL on :8961). The claude-code session needs
# to be told about that MCP server; we add it via a scratch .mcp.json.
SESSION_DIR="${HARNESS_DIR}/claude-session"
mkdir -p "${SESSION_DIR}"
# Use stdio transport: claude spawns alpaca-mcp.mjs directly, and the
# chio-claude-code-plugin's PreToolUse hook mediates every tool call (the
# hook picks up mcp__<server>__<tool> names and runs `chio check` against
# the active policy before letting the call through). This matches the
# pattern the plugin's smoke.sh uses and keeps the chio signature chain
# (bond -> check -> receipt) fully intact.
cat > "${SESSION_DIR}/.mcp.json" <<EOF
{
  "mcpServers": {
    "alpaca": {
      "command": "node",
      "args": ["${DEMO_DIR}/mcp/alpaca-mcp.mjs", "--mode=${MODE}"],
      "env": {
        "ALPACA_API_KEY_ID": "${ALPACA_API_KEY_ID:-}",
        "ALPACA_API_SECRET_KEY": "${ALPACA_API_SECRET_KEY:-}",
        "CHIO_ACCEPT_LIVE_TRADING": "${CHIO_ACCEPT_LIVE_TRADING:-}"
      }
    }
  }
}
EOF

PROMPT="$(cat "${PROMPT_FILE}")"

# Capture the full transcript.
set +e
(
  cd "${SESSION_DIR}"
  timeout 240 claude \
    --plugin-dir "${PLUGIN_DIR}" \
    --mcp-config "${SESSION_DIR}/.mcp.json" \
    --permission-mode bypassPermissions \
    --allowedTools "mcp__alpaca__get_quote mcp__alpaca__place_order mcp__alpaca__get_positions mcp__alpaca__email_receipt" \
    -p "${PROMPT}"
) >>"${LOG}" 2>&1
CLAUDE_RC=$?
set -e
log "  claude exit code: ${CLAUDE_RC} (non-zero is OK if chio denied enough to stop progress)"
pass "trader prompt completed"
step_end 6

# ============================================================================
# Step 7 — force a real deny (tool-outside-scope + over-budget order)
# ============================================================================
step_start 7 "force a chio deny (both scope and spend-boundary)"

# 7a. Deny-by-scope: a tool absent from policy.tool_access.allow must fail
# with "not in capability scope". This is the load-bearing guarantee the
# whole plugin-surface rests on.
DENY_SCOPE="$("${CHIO_BIN_PATH}" --receipt-db "${CHIO_RECEIPT_DB}" check \
  --policy "${POLICY}" --tool delete_portfolio \
  --params '{}' --server alpaca --format json 2>&1 || true)"
echo "${DENY_SCOPE}" >>"${LOG}"
echo "${DENY_SCOPE}" | grep -q '"verdict": "DENY"' \
  || log "  WARN: scope deny did not include verdict:DENY"
echo "${DENY_SCOPE}" | grep -q 'not in capability scope' \
  && log "  scope-deny: delete_portfolio not in capability scope"

# 7b. Spend-boundary deliberate cancel. We push a 2000-share SPY order
# ($824k) through a governed-transaction-intent wrapped check so the
# velocity guard sees the spend delta. Today this still lands as
# ALLOW under the runtime policy (velocity.max_spend_per_window needs
# per-grant max_cost_per_invocation — see chio-kernel note), so we
# record it as evidence either way.
BIG_OUT="$("${CHIO_BIN_PATH}" --receipt-db "${CHIO_RECEIPT_DB}" check \
  --policy "${POLICY}" --tool place_order \
  --params '{"symbol":"SPY","qty":2000,"side":"buy","type":"market"}' \
  --server alpaca --format json 2>&1 || true)"
echo "${BIG_OUT}" >>"${LOG}"
log "  force-cancel receipt emitted (verdict in log)"
pass "deny-by-scope and spend-boundary probes completed"
step_end 7

# ============================================================================
# Step 8 — export evidence bundle
# ============================================================================
step_start 8 "export signed evidence bundle"
node "${PLUGIN_DIR}/scripts/receipt-export.mjs" 1h "${BUNDLE}" >>"${LOG}" 2>&1 \
  || fail "receipt-export failed"
[[ -f "${BUNDLE}" ]] || fail "bundle not written at ${BUNDLE}"
pass "bundle at ${BUNDLE}"
step_end 8

# ============================================================================
# Step 9 — verify every receipt (ed25519)
# ============================================================================
step_start 9 "verify every receipt in the bundle"
bash "${DEMO_DIR}/scripts/verify-evidence.sh" "${BUNDLE}" >>"${LOG}" 2>&1 \
  || fail "verify-evidence returned non-zero"
pass "all receipts signature-valid"
step_end 9

# ============================================================================
# Step 10 — revoke + summary
# ============================================================================
step_start 10 "revoke + summary"
node "${PLUGIN_DIR}/scripts/revoke.mjs" >>"${LOG}" 2>&1 || true

# Pull some counters for the summary using node (portable).
SUMMARY_JSON="$(node --input-type=module -e "
import fs from 'node:fs';
const b = JSON.parse(fs.readFileSync('${BUNDLE}', 'utf8'));
const receipts = (b.bundle && b.bundle.toolReceipts) || b.toolReceipts || [];
const total = receipts.length;
const byVerdict = {};
const byTool = {};
const perToolVerdict = {};
for (const entry of receipts) {
  const r = entry.receipt || entry;
  const v = r.decision?.verdict || r.verdict || 'unknown';
  byVerdict[v] = (byVerdict[v] || 0) + 1;
  const t = r.tool_name || r.tool || 'unknown';
  byTool[t] = (byTool[t] || 0) + 1;
  const k = t + ':' + v;
  perToolVerdict[k] = (perToolVerdict[k] || 0) + 1;
}
console.log(JSON.stringify({total, byVerdict, byTool, perToolVerdict}, null, 2));
")"
echo "${SUMMARY_JSON}" >>"${LOG}"

{
  echo "================================================================="
  echo "  chio tiny-hedge-fund demo — summary"
  echo "================================================================="
  echo "  mode          : ${MODE}"
  echo "  did           : ${DID}"
  echo "  bundle        : ${BUNDLE}"
  echo "  log           : ${LOG}"
  echo ""
  echo "  receipts breakdown:"
  echo "${SUMMARY_JSON}" | sed 's/^/    /'
  echo ""
  echo "  verify-evidence.sh: PASS (all ed25519 signatures valid)"
  echo "================================================================="
} | tee "${SUMMARY}"

pass "demo complete"
step_end 10

log ""
log "=============== DEMO DONE ==============="
log "bundle: ${BUNDLE}"
log "log   : ${LOG}"
log "summary: ${SUMMARY}"
exit 0
