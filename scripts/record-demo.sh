#!/usr/bin/env bash
# record-demo.sh — wrap run-demo.sh with asciinema (if present) or script(1).
# Records the full terminal session alongside the structured evidence.

set -euo pipefail

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EVIDENCE_DIR="${DEMO_DIR}/evidence"
mkdir -p "${EVIDENCE_DIR}"
TS="$(date +%s)"
CAST="${EVIDENCE_DIR}/run-${TS}.cast"
TYPESCRIPT="${EVIDENCE_DIR}/run-${TS}.typescript"

if command -v asciinema >/dev/null 2>&1; then
  echo "record-demo.sh: asciinema found — recording to ${CAST}"
  asciinema rec -q -c "bash ${DEMO_DIR}/scripts/run-demo.sh $*" "${CAST}"
  echo "record-demo.sh: cast saved at ${CAST}"
elif command -v script >/dev/null 2>&1; then
  echo "record-demo.sh: asciinema missing — falling back to script(1) → ${TYPESCRIPT}"
  # BSD script (macOS) has a different arg order than GNU script.
  if script -V 2>&1 | grep -q util-linux; then
    script -q -c "bash ${DEMO_DIR}/scripts/run-demo.sh $*" "${TYPESCRIPT}"
  else
    script -q "${TYPESCRIPT}" bash "${DEMO_DIR}/scripts/run-demo.sh" "$@"
  fi
  echo "record-demo.sh: typescript saved at ${TYPESCRIPT}"
else
  echo "record-demo.sh: neither asciinema nor script(1) present; running without recording"
  bash "${DEMO_DIR}/scripts/run-demo.sh" "$@"
fi
