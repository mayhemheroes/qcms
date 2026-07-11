#!/usr/bin/env bash
#
# qcms/mayhem/test.sh — RUN qcms's own test suite (`cargo test --features c_bindings`) PLUS a
# standalone behavioral Known-Answer-Test (KAT, built by build.sh at mayhem/kat/) and emit a CTRF
# summary. Exit 0 iff no test/check failed. Never compiles the project itself — build.sh already
# built the cargo-test binaries (this script only runs `cargo test`, which is how the Rust
# ecosystem idiomatically "runs" a test suite) and the qcms_kat helper.
#
# PATCH-grade oracle, two layers:
#   1. qcms's own suite: src/iccread.rs + src/gtest.rs (behind the `c_bindings` feature) assert
#      CONCRETE parsed/derived values — e.g. `colour_primaries` round-trips every CICP enum value,
#      `*_transfer_characteristics` parses a real bundled ICC file (sRGB_lcms.icc / ITU-709.icc /
#      ITU-2020.icc) and diffs its curve against the CICP-derived one byte-for-byte (off-by-one
#      tolerant). A no-op/stubbed parser cannot fake these.
#   2. qcms_kat (mayhem/kat/kat.rs): drives the SAME public c_bindings entry points the fuzz
#      harness uses (qcms_profile_from_path, qcms_profile_get_color_space/get_rendering_intent,
#      qcms_transform_create/qcms_transform_data) against a FIXED, valid ICC profile
#      (sRGB_lcms.icc) and prints one grep-able line. We assert it against a known-good constant
#      computed once, by hand, ahead of time — a parsing/transform regression (or a
#      no-op/exit(0) neuter) changes or blanks that line, which the grep below catches.
#
# We run cargo test with the crate's NORMAL flags (no sanitizer RUSTFLAGS) to keep the oracle
# honest and fast.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${SRC:=/mayhem}"
: "${MAYHEM_JOBS:=$(nproc)}"
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

if ! command -v cargo >/dev/null 2>&1; then
  echo "cargo not available — cannot run the test suite" >&2
  emit_ctrf "cargo-test+qcms-kat" 0 1 0; exit 2
fi

# ---- layer 1: qcms's own cargo test suite (c_bindings gates src/gtest.rs) ---------------------
echo "=== running cargo test --features c_bindings (qcms crate, default flags) ==="
out="$(RUSTFLAGS="" cargo test --features c_bindings --no-fail-fast --jobs "$MAYHEM_JOBS" 2>&1)"; rc=$?
echo "$out"

# libtest prints one line per test binary:
#   test result: ok. 12 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; ...
# Sum across all binaries (lib + integration-style #[test] modules).
CARGO_PASSED=0; CARGO_FAILED=0; CARGO_IGNORED=0
while read -r p f i; do
  CARGO_PASSED=$(( CARGO_PASSED + p )); CARGO_FAILED=$(( CARGO_FAILED + f )); CARGO_IGNORED=$(( CARGO_IGNORED + i ))
done < <(printf '%s\n' "$out" \
  | sed -n 's/^test result:.* \([0-9][0-9]*\) passed; \([0-9][0-9]*\) failed; \([0-9][0-9]*\) ignored.*/\1 \2 \3/p')

# If we parsed no result lines at all, the run itself failed before/instead of testing (e.g. a
# compile error) — fall back to cargo's exit code so that failure is still counted honestly.
if [ "$(( CARGO_PASSED + CARGO_FAILED + CARGO_IGNORED ))" -eq 0 ]; then
  echo "could not parse any 'test result:' lines; using cargo exit code $rc" >&2
  if [ "$rc" -eq 0 ]; then CARGO_PASSED=1; else CARGO_FAILED=1; fi
fi

# ---- layer 2: the standalone qcms_kat behavioral KAT ------------------------------------------
KAT_BIN="/mayhem/qcms_kat"
KAT_INPUT="$SRC/sRGB_lcms.icc"
# Computed once, by hand, from a known-good build (see mayhem/kat/kat.rs header comment): a fixed
# ICC profile's colour-space signature + rendering intent read straight off its header (no
# float/SIMD variance), plus the result of transforming 4 fixed RGB8 pixels through the real
# src-profile -> sRGB transform pipeline (this sRGB profile transforms to itself as the identity,
# i.e. transform_out == the input bytes — which is itself a meaningful correctness check: it only
# holds if parsing + curve/matrix composition are actually correct).
KAT_EXPECTED='QCMS_KAT color_space=0x52474220 intent=0 transform_out=7f40200080ff102030c0b090'

echo "=== running qcms_kat (behavioral KAT) against $KAT_INPUT ==="
kat_rc=0
if [ -x "$KAT_BIN" ]; then
  kat_out="$("$KAT_BIN" "$KAT_INPUT" 2>&1)" || kat_rc=$?
else
  kat_out="qcms_kat binary missing at $KAT_BIN (build.sh should have built it)"
  kat_rc=127
fi
echo "$kat_out"

KAT_PASSED=0; KAT_FAILED=0
if [ "$kat_rc" -eq 0 ] && printf '%s\n' "$kat_out" | grep -qF "$KAT_EXPECTED"; then
  KAT_PASSED=1
  echo "KAT: qcms_kat produced the expected known-answer line"
else
  KAT_FAILED=1
  echo "KAT FAILED (rc=$kat_rc): expected to find line:" >&2
  echo "  $KAT_EXPECTED" >&2
  echo "KAT FAILED: actual output was:" >&2
  echo "  $kat_out" >&2
fi

PASSED=$(( CARGO_PASSED + KAT_PASSED ))
FAILED=$(( CARGO_FAILED + KAT_FAILED ))

emit_ctrf "cargo-test+qcms-kat" "$PASSED" "$FAILED" "$CARGO_IGNORED"
