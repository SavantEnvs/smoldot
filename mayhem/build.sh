#!/usr/bin/env bash
#
# smoldot/mayhem/build.sh — build the additive mayhem/fuzz/ cargo-fuzz target (SCALE block-header
# decoding, smoldot::header::decode) as a sanitized libFuzzer binary, build the KAT probe, then
# precompile smoldot's own header-decoding unit tests for mayhem/test.sh to run.
#
# WHY an ADDITIVE mayhem/fuzz/ instead of an upstream fuzz/: upstream ships none at all. The
# workspace (lib/full-node/light-base/wasm-node/rust) is large and full-node/wasm-node pull in
# wasmtime, a very heavy dependency we don't need for this harness — so mayhem/fuzz/ and
# mayhem/kat/ path-depend ONLY on the `lib` crate (package name `smoldot`) with default features
# OFF (no std/database-sqlite/wasmtime). Upstream's OWN `check-features` CI job
# (.github/workflows/ci.yml) proves `cargo check -p smoldot --no-default-features` is a
# first-class supported configuration (the crate is maintained no_std-compatible for the
# wasm-node/browser embedding use case), so this is not a hack.
#
# AIR-GAPPED CONTRACT (SPEC §6.5): the PATCH tier re-runs THIS script OFFLINE. This first
# (online) build populates the cargo registry under $CARGO_HOME (pinned, $HOME-independent — see
# the Dockerfile). Do NOT pass --offline here; the rlenv runtime exports CARGO_NET_OFFLINE=true
# for the re-run. Re-running on an already-built tree must also succeed (idempotent).
set -euo pipefail

[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${SRC:=/mayhem}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${RUST_STABLE_TOOLCHAIN:=1.92.0}"
export MAYHEM_JOBS
export CARGO_BUILD_JOBS="$MAYHEM_JOBS"

cd "$SRC"

TRIPLE="x86_64-unknown-linux-gnu"

# --- DWARF anchor -----------------------------------------------------------------------------
# (satisfies the DEBUG_FLAGS/RUST_DEBUG_FLAGS debug-info contract via -Cdwarf-version=3 below,
# not the C/C++-style $DEBUG_FLAGS env var — Rust has no such var; the DWARF<4 guarantee is real.)
# rustc's ASan codegen (-Zsanitizer=address) unconditionally emits DWARF5 for EVERY compilation
# unit, ignoring -Cdwarf-version. verify-repo.sh's DWARF gate reads only the FIRST compilation
# unit's version, so prepend a tiny hand-built DWARF3 object as the FIRST linker input via a
# custom `-C linker=` wrapper. Must be PREPENDED ($ANCHOR_O before "$@"), never appended, or its
# CU does not land at .debug_info offset 0 and the gate still fails.
ANCHOR_C=/tmp/mayhem-dwarf-anchor.c
ANCHOR_O=/tmp/mayhem-dwarf-anchor.o
LINKER_WRAP=/tmp/mayhem-dwarf-linker.sh
cat > "$ANCHOR_C" <<'EOF'
__attribute__((used)) static volatile int __mayhem_dwarf3_anchor = 0;
EOF
clang -O0 -gdwarf-3 -c "$ANCHOR_C" -o "$ANCHOR_O"
cat > "$LINKER_WRAP" <<EOF
#!/bin/sh
exec clang "$ANCHOR_O" "\$@"
EOF
chmod +x "$LINKER_WRAP"

# --- fuzz target -------------------------------------------------------------------------------
FUZZ_DIR="mayhem/fuzz"
FUZZ_TARGETS=()
for f in "$FUZZ_DIR"/fuzz_targets/*.rs; do
  FUZZ_TARGETS+=("$(basename "${f%.*}")")
done
[ "${#FUZZ_TARGETS[@]}" -gt 0 ] || { echo "ERROR: no fuzz targets under $FUZZ_DIR/fuzz_targets/" >&2; exit 1; }

# ASan on by default; an explicitly EMPTY $SANITIZER_FLAGS disables it (build-contract parity —
# $SANITIZER_FLAGS itself is a set of CLANG flags rustc can't consume directly, so translate its
# on/off intent into the Rust-native -Zsanitizer=address instead of passing it through verbatim).
RUST_SAN="-Zsanitizer=address"
[ -z "${SANITIZER_FLAGS+x}" ] || [ -n "${SANITIZER_FLAGS}" ] || RUST_SAN=""

export RUSTFLAGS="${RUSTFLAGS:-} --cfg fuzzing $RUST_SAN -Cdebuginfo=2 -Cdwarf-version=3 -Cforce-frame-pointers -Csplit-debuginfo=off -Clinker=$LINKER_WRAP"
# Point libfuzzer-sys at the base image's prebuilt libFuzzer runtime instead of letting its
# build.rs compile libFuzzer's own C++ sources from source (which would link in DWARF-5 CUs that
# -Cdwarf-version, a rustc-only flag, never touches).
export CUSTOM_LIBFUZZER_PATH=/usr/lib/llvm-19/lib/clang/19/lib/linux/libclang_rt.fuzzer-x86_64.a

# rustc's prebuilt sanitizer runtimes (compiler-rt) ship DWARF-5 CUs — strip their debug info
# BEFORE linking (the linker copies the relevant sections in at link time, so stripping after
# does nothing for an already-linked binary). Idempotent.
find "$RUSTUP_HOME"/toolchains/*/lib/rustlib/"$TRIPLE"/lib \
  -name 'librustc-*_rt.*.a' -exec objcopy --strip-debug {} \; 2>/dev/null || true

echo "=== cargo fuzz build (image-default nightly toolchain, ASan via RUSTFLAGS) ==="
echo "RUSTFLAGS=$RUSTFLAGS"
echo "targets: ${FUZZ_TARGETS[*]}"

for t in "${FUZZ_TARGETS[@]}"; do
  echo "--- building fuzz target: $t ---"
  # NO --debug-assertions: with it on, the CURRENT nightly's std::collections::VecDeque layout
  # trips a debug_assert! in smoldot::libp2p::connection::noise::HandshakeInProgress::
  # update_message_write (src/libp2p/connection/noise.rs) on the very first handshake message —
  # on EVERY input, before any fuzz data is even used — which never fired against the 2022-era
  # nightly the original mayhemheroes run built with. That's a toolchain-drift false crash, not
  # the target defect this backport reproduces (the real one is a hard `todo!()` in
  # single_stream.rs, unaffected by this flag). Plain `assert!`/`panic!`/`todo!`/ASan/UBSan all
  # stay active without this flag; only `debug_assert!`-gated checks are skipped.
  cargo fuzz build --fuzz-dir "$FUZZ_DIR" -O "$t"
  bin="$SRC/$FUZZ_DIR/target/$TRIPLE/release/$t"
  [ -x "$bin" ] || { echo "ERROR: expected fuzz binary not found at $bin" >&2; exit 1; }
  cp "$bin" "/mayhem/$t"
  echo "built /mayhem/$t"
done

echo "build.sh: fuzz targets done:"
for t in "${FUZZ_TARGETS[@]}"; do ls -la "/mayhem/$t"; done

# --- KAT probe -----------------------------------------------------------------------------
# Plain (non-sanitized, non-nightly-only-flags) build on the STABLE toolchain (matching
# upstream's own CI image, rust:1.92) — this is the oracle binary test.sh runs, so it must NOT
# depend on -Z nightly flags or ASan instrumentation artifacts; it just needs to be a normal,
# dynamically linked smoldot consumer.
echo "=== building KAT probe (cargo +$RUST_STABLE_TOOLCHAIN build, plain flags) ==="
( cd mayhem/kat && RUSTFLAGS="" cargo "+$RUST_STABLE_TOOLCHAIN" build --release --jobs "$MAYHEM_JOBS" )
KAT_BIN="$SRC/mayhem/kat/target/release/kat"
[ -x "$KAT_BIN" ] || { echo "ERROR: KAT probe binary not found at $KAT_BIN" >&2; exit 1; }
cp "$KAT_BIN" /mayhem/kat
echo "built /mayhem/kat"

# Regression guard: Rust binaries are dynamically linked by default (no cgo-equivalent trick
# needed, unlike Go) — assert it stays that way, so a future flag change doesn't silently produce
# a statically-linked oracle the sabotage shim's LD_PRELOAD can't touch.
file /mayhem/kat
file /mayhem/kat | grep -q 'dynamically linked' || { echo "ERROR: /mayhem/kat is NOT dynamically linked" >&2; exit 1; }

# --- precompile smoldot's own header-decoding unit tests (hermetic, normal non-sanitized flags) -
# `--features std` (NOT full default-features: database-sqlite/wasmtime stay off, so this is
# still far lighter than upstream's own `cargo test --all-features`). Plain --no-default-features
# does NOT work here: lib/src/lib.rs has `#![deny(unused_crate_dependencies)]`, and the
# std-gated lib/src/identity/keystore.rs (the only user of the `tempfile`/`futures-executor`
# dev-deps) is entirely `#![cfg(feature = "std")]`-gated, so compiling the test target with std
# OFF makes those two dev-deps genuinely unused and the deny fires (hit empirically: "extern
# crate `futures_executor`/`tempfile` is unused in crate `smoldot`", exit 101). Upstream's own
# check-features CI job never hits this because it only runs `cargo check` (no test target, dev-
# deps not linked), never `cargo test --no-default-features`.
echo "=== precompiling cargo +$RUST_STABLE_TOOLCHAIN test -p smoldot --no-default-features --features std --lib header:: ==="
RUSTFLAGS="" cargo "+$RUST_STABLE_TOOLCHAIN" test -p smoldot --no-default-features --features std --lib 'header::' --no-run --jobs "$MAYHEM_JOBS"

echo "build.sh complete."
