#!/usr/bin/env bash
#
# smoldot/mayhem/test.sh — RUN two independent oracles and emit a CTRF summary; exit non-zero iff
# either failed. This script only RUNS things (mayhem/build.sh does the building).
#
# Oracle 1 (mandatory, KAT probe): /mayhem/kat decodes a FIXED, real Kusama block header
# (Kusama #7472481) via smoldot::header::decode, asserts the decode-then-reencode round-trips
# byte-for-byte to the original, then prints a line whose fields are all COMPUTED from the parse
# (block number, digest log count, a hash prefix, reencoded length) — grepped for an EXACT match.
# /mayhem/kat is a normal dynamically linked binary (build.sh asserts this), so under
# verify-repo.sh's sabotage shim (LD_PRELOAD-neuters every non-system executable to _exit(0)) it
# prints NOTHING and the grep below fails — a behavioral oracle, not exit-code-only or
# marker-only (netnew-worker-prompt.md §4).
#
# Oracle 2 (defense in depth): smoldot's own header-decoding unit tests (lib/src/header/tests.rs
# — decode_rococo, decode_polkadot, decode_reencode_kusama_7472481, regression_2336), already
# precompiled by build.sh with the SAME +toolchain/flags, so this invocation only RUNS (no
# recompile).
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${SRC:=/mayhem}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${RUST_STABLE_TOOLCHAIN:=1.92.0}"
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

OVERALL_FAIL=0

echo "=== Oracle 1: KAT probe (/mayhem/kat) ==="
KAT_BIN="/mayhem/kat"
if [ ! -x "$KAT_BIN" ]; then
  echo "ERROR: $KAT_BIN missing or not executable" >&2
  KAT_OUT=""
  KAT_RC=127
else
  KAT_OUT="$("$KAT_BIN" 2>&1)"
  KAT_RC=$?
fi
echo "$KAT_OUT"
echo "kat exit code: $KAT_RC"

# Unconditional, exact-string assertion — no [ -f ... ] guard (netnew-worker-prompt.md §4: a
# missing binary/fixture must be a FAILURE, never a silently-skipped probe).
EXPECTED='KAT_RESULT number=7472481 digest_logs=27 hash_prefix=fb5aaba0 reencode_len=72562'
if [ "$KAT_RC" -eq 0 ] && printf '%s\n' "$KAT_OUT" | grep -qF "$EXPECTED"; then
  echo "KAT probe: PASS (found exact line: $EXPECTED)"
  KAT_PASS=1; KAT_FAIL=0
else
  echo "KAT probe: FAIL (expected exact line not found, or nonzero exit): $EXPECTED" >&2
  KAT_PASS=0; KAT_FAIL=1
  OVERALL_FAIL=1
fi

echo
echo "=== Oracle 2: cargo +$RUST_STABLE_TOOLCHAIN test -p smoldot --no-default-features --features std --lib header:: (smoldot's own header unit tests) ==="
if ! command -v cargo >/dev/null 2>&1; then
  echo "cargo not available — cannot run the test suite" >&2
  CARGO_PASSED=0; CARGO_FAILED=1
  OVERALL_FAIL=1
else
  # MUST match build.sh's precompile invocation exactly (--no-default-features --features std
  # --lib header:: --no-run) so cargo sees the build as current and only RUNS — no recompile.
  out="$(RUSTFLAGS="" cargo "+$RUST_STABLE_TOOLCHAIN" test -p smoldot --no-default-features --features std --lib 'header::' --jobs "$MAYHEM_JOBS" 2>&1)"; rc=$?
  echo "$out"

  # libtest prints one line per test binary:
  #   test result: ok. 12 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; ...
  CARGO_PASSED=0; CARGO_FAILED=0; CARGO_IGNORED=0
  while read -r p f i; do
    CARGO_PASSED=$(( CARGO_PASSED + p )); CARGO_FAILED=$(( CARGO_FAILED + f )); CARGO_IGNORED=$(( CARGO_IGNORED + i ))
  done < <(printf '%s\n' "$out" \
    | sed -n 's/^test result:.* \([0-9][0-9]*\) passed; \([0-9][0-9]*\) failed; \([0-9][0-9]*\) ignored.*/\1 \2 \3/p')

  if [ "$(( CARGO_PASSED + CARGO_FAILED + CARGO_IGNORED ))" -eq 0 ]; then
    echo "could not parse any 'test result:' lines; using cargo exit code $rc" >&2
    if [ "$rc" -eq 0 ]; then CARGO_PASSED=1; CARGO_FAILED=0; else CARGO_PASSED=0; CARGO_FAILED=1; fi
  fi
  [ "$CARGO_FAILED" -eq 0 ] || OVERALL_FAIL=1
fi

TOTAL_PASSED=$(( KAT_PASS + CARGO_PASSED ))
TOTAL_FAILED=$(( KAT_FAIL + CARGO_FAILED ))

emit_ctrf "smoldot-oracle" "$TOTAL_PASSED" "$TOTAL_FAILED"

exit "$OVERALL_FAIL"
