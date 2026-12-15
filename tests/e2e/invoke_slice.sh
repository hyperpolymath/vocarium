#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# The M1 honest gate (ADR-0002): prove the invoke slice end-to-end.
#
# What this proves, in order:
#   0. The toolchain is exactly what we pinned (hard-fail if absent/wrong —
#      proof-gates-cannot-fail doctrine: a gate that silently skips is worse
#      than no gate).
#   1. Unit tests pass (zig build test).
#   2. The canonical store ingests cleanly.
#   3. USE-RELATIVITY: the same stored trope yields OPPOSITE tropecheck
#      verdicts under two use-models (casual-note -> exit 0 AND
#      critical-paraphrase -> exit 1, witness edge named). Neither an empty
#      store, a stubbed method, nor a broken emitter can pass both.
#   4. An unwarranted edge is refused at the store door (exit 2).
#   5. Malformed graphs (self-loop, wrong arity, duplicate edge id, cycle, two
#      producers of one trope, over-deep grade, a fuse whose merge is not
#      Fused, a non-fuse whose merge is Fused, a fuse naming one input twice)
#      are refused at the store door
#      (exit 2, fault and edge named) by both verbs, with nothing on stdout.
set -euo pipefail
cd "$(dirname "$0")/../.."

ZIG_EXPECTED="$(awk '$1=="zig"{print $2}' .tool-versions)"
TROPECHECK_PIN="a964ea7bda051e6657016bb6a8ee83d8f7dfa5f5"

fail() { echo "GATE FAIL: $*" >&2; exit 1; }

# --- 0. tool-pin hard asserts (BEFORE any test) -----------------------------
command -v zig >/dev/null || fail "zig not installed (need exactly ${ZIG_EXPECTED})"
ZIG_ACTUAL="$(zig version)"
[ "$ZIG_ACTUAL" = "$ZIG_EXPECTED" ] || fail "zig version skew: have ${ZIG_ACTUAL}, .tool-versions pins ${ZIG_EXPECTED}"

# Coherence: mise.toml must not resolve zig to a different version than the
# .tool-versions pin above. `zig = "latest"` let a developer's mise install a
# compiler this gate refuses (issue #46). A missing zig line is accepted — then
# .tool-versions is the single source, the issue's other permitted fix.
MISE_ZIG="$(awk -F'"' '/^[[:space:]]*zig[[:space:]]*=/{print $2; exit}' mise.toml)"
if [ -n "$MISE_ZIG" ] && [ "$MISE_ZIG" != "$ZIG_EXPECTED" ]; then
  fail "toolchain skew: mise.toml pins zig ${MISE_ZIG}, .tool-versions pins ${ZIG_EXPECTED} (issue #46)"
fi

if [ -z "${TROPECHECK_BIN:-}" ]; then
  command -v cargo >/dev/null || fail "cargo not installed (needed to build tropecheck-rs at pin ${TROPECHECK_PIN})"
  command -v git >/dev/null || fail "git not installed"
  TC_DIR=".gate-tools/trope-checker"
  if [ ! -x "${TC_DIR}/src/rust/target/release/tropecheck-rs" ] || \
    [ "$(git -C "${TC_DIR}" rev-parse HEAD 2>/dev/null)" != "${TROPECHECK_PIN}" ]; then
    rm -rf "${TC_DIR}"
    git clone -q https://github.com/hyperpolymath/trope-checker "${TC_DIR}" || fail "cannot clone trope-checker"
    git -C "${TC_DIR}" checkout -q "${TROPECHECK_PIN}" || fail "cannot checkout tropecheck pin ${TROPECHECK_PIN}"
    cargo build --quiet --release --manifest-path "${TC_DIR}/src/rust/Cargo.toml" || fail "tropecheck-rs build failed"
  fi
  TROPECHECK_BIN="${TC_DIR}/src/rust/target/release/tropecheck-rs"
fi
[ -x "$TROPECHECK_BIN" ] || fail "tropecheck binary not executable: ${TROPECHECK_BIN}"

# --- 1. unit tests ----------------------------------------------------------
zig build test || fail "zig build test failed"
zig build || fail "zig build failed"
VOC=zig-out/bin/voc
[ -x "$VOC" ] || fail "voc binary missing after build"

# --- 2. canonical ingest ----------------------------------------------------
"$VOC" ingest examples/vocarium-ingest.jsonl || fail "canonical fixture failed ingest (exit $?)"

# --- 3. use-relativity ------------------------------------------------------
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

"$VOC" invoke --store examples/vocarium-ingest.jsonl --use-model casual-note t_real > "$TMP/casual.json" \
  || fail "voc invoke (casual-note) failed"
if "$TROPECHECK_BIN" "$TMP/casual.json" > "$TMP/casual.out"; then
  grep -q '^p-sufficient' "$TMP/casual.out" || fail "casual-note: exit 0 but verdict line missing"
else
  fail "casual-note must be p-sufficient (exit 0), got exit $?"
fi

"$VOC" invoke --store examples/vocarium-ingest.jsonl --use-model critical-paraphrase t_real > "$TMP/critical.json" \
  || fail "voc invoke (critical-paraphrase) failed"
if "$TROPECHECK_BIN" "$TMP/critical.json" > "$TMP/critical.out"; then
  fail "critical-paraphrase must be p-insufficient (exit 1), got exit 0 — use-relativity is broken"
else
  rc=$?
  [ "$rc" -eq 1 ] || fail "critical-paraphrase: expected exit 1, got ${rc}"
  grep -q 'witness=e_paraphrase' "$TMP/critical.out" || fail "insufficient verdict lacks the witness edge"
fi

# --- 4. unwarranted edge refused -------------------------------------------
if "$VOC" invoke --store tests/e2e/fixtures/unwarranted.jsonl --use-model casual-note t_b > /dev/null 2> "$TMP/neg.err"; then
  fail "unwarranted edge was ACCEPTED — the store door is open"
else
  rc=$?
  [ "$rc" -eq 2 ] || fail "unwarranted edge: expected validation exit 2, got ${rc}"
  grep -q 'unknown warrant' "$TMP/neg.err" || fail "refusal did not name the warrant fault"
fi

# --- 5. malformed graphs refused at the store door --------------------------
# Each store here was once ACCEPTED, and voc emitted IR for it that tropecheck
# faults on, wrongly accepts, or (deep nesting) crashed voc itself. Both verbs
# must refuse with exit 2 and name the fault and the edge; nothing may reach
# stdout. A crash (exit 134) or an emitted document fails the gate.
refused() { # <fixture> <fault substring> <edge id>
  local name="$1" fault="$2" edge="$3" rc verb
  local f="tests/e2e/fixtures/refused/${name}.jsonl"
  [[ -f "$f" ]] || fail "missing fixture: $f"
  for verb in ingest invoke; do
    rc=0
    if [[ "$verb" = ingest ]]; then
      "$VOC" ingest "$f" > "$TMP/ref.out" 2> "$TMP/ref.err" || rc=$?
    else
      "$VOC" invoke --store "$f" --use-model casual-note t_c > "$TMP/ref.out" 2> "$TMP/ref.err" || rc=$?
    fi
    [[ "$rc" -eq 2 ]] || fail "${name} (${verb}): expected validation exit 2, got ${rc}"
    [[ ! -s "$TMP/ref.out" ]] || fail "${name} (${verb}): wrote to stdout despite refusing"
    grep -qF -- "$fault" "$TMP/ref.err" || fail "${name} (${verb}): refusal did not name the fault (${fault})"
    grep -qF -- "[${edge}]" "$TMP/ref.err" || fail "${name} (${verb}): refusal did not name the edge (${edge})"
  done
  return 0
}
refused self-loop "self-loop" e_loop
refused fuse-arity "fuse takes exactly 2 inputs" e_fuse1
refused non-fuse-arity "takes exactly 1 input" e_two
refused duplicate-edge-id "duplicate edge id" e_dup
refused cycle "on a cycle" e_ab
refused two-producers "already produced by an earlier edge" e_second
refused deep-nesting "nested too deeply" e_deep
refused fuse-single-merge "fuse must carry a Fused merge" e_fuse_single
refused non-fuse-fused-merge "only fuse may carry a Fused merge" e_att_fused
refused fuse-same-input "fuse takes two distinct inputs" e_fuse_twice
REFUSED_N="$(find tests/e2e/fixtures/refused -name '*.jsonl' | wc -l)"
[[ "$REFUSED_N" -eq 10 ]] || fail "tests/e2e/fixtures/refused has ${REFUSED_N} fixtures but 10 are asserted (unwired fixture)"

echo "GATE PASS: invoke slice proven (use-relativity + warrant door + graph door + unit tests)"
