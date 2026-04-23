#!/usr/bin/env bash
# verify-evidence.sh — offline ed25519 verification of every receipt in a
# chio evidence bundle. Uses @chio/bridge's verifyReceiptValue (which calls
# @chio-protocol/sdk/invariants.verifyReceipt under the hood).

set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "usage: verify-evidence.sh <bundle.json>"
  exit 2
fi
BUNDLE="$1"
[[ -f "${BUNDLE}" ]] || { echo "verify: bundle not found: ${BUNDLE}"; exit 2; }

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STANDALONE_DIR="$(cd "${DEMO_DIR}/.." && pwd)"
BRIDGE_DIST="${STANDALONE_DIR}/chio-bridge/dist/index.js"
[[ -f "${BRIDGE_DIST}" ]] || { echo "verify: chio-bridge not built at ${BRIDGE_DIST}"; exit 2; }

node --input-type=module -e "
import fs from 'node:fs';
import { verifyReceiptValue } from '${BRIDGE_DIST}';
const bundle = JSON.parse(fs.readFileSync('${BUNDLE}', 'utf8'));
const receipts = (bundle.bundle && bundle.bundle.toolReceipts) || bundle.toolReceipts || [];
if (receipts.length === 0) {
  console.log(JSON.stringify({ok:0, bad:0, total:0, empty:true}));
  process.exit(2);
}
let ok = 0, bad = 0;
const failures = [];
for (const entry of receipts) {
  const r = entry.receipt || entry;
  try {
    if (await verifyReceiptValue(r)) ok++;
    else { bad++; failures.push({id: r.id, reason: 'signature_invalid'}); }
  } catch (e) {
    bad++;
    failures.push({id: r.id ?? '<unknown>', reason: e.message});
  }
}
const out = { ok, bad, total: receipts.length, failures };
console.log(JSON.stringify(out, null, 2));
if (bad !== 0) process.exit(1);
"
