#!/usr/bin/env bash
#
# qcms/mayhem/build.sh — build FirefoxGraphics/qcms's cargo-fuzz target as a sanitized libFuzzer
# binary, replicating OSS-Fuzz's Rust path (infra/base-images/base-builder/compile_rust_fuzzer +
# projects/qcms/build.sh, which runs `cargo fuzz build` from the crate root and copies the single
# produced binary to `$OUT/fuzz`).
#
# qcms is a pure-Rust ICC-profile parser + color-transform library. Its cargo-fuzz crate lives at
# `fuzz/` (driven from the repo root — no extra `fuzzing/` layer like askama) and ships exactly one
# target, `fuzz_target_qcms`, a `libfuzzer-sys` harness that parses a raw ICC profile via
# qcms_profile_from_memory and, if it parses, exercises qcms_transform_create/qcms_transform_data
# (OSS-Fuzz's canonical fuzzer name for it is "fuzz" — see oss-fuzz-targets.tsv; we copy the built
# binary to that exact name so the OSS-Fuzz-parity gate matches by basename).
#
# cargo-fuzz drives the build:
#   - it provides its own libFuzzer runtime (the produced binary IS a libFuzzer target — Mayhem
#     runs it directly via `libfuzzer: true`); a Rust libFuzzer binary already replays a single
#     input file when invoked with one arg, so — unlike the C/C++ template — there is no separate
#     $STANDALONE_FUZZ_MAIN reproducer to build here.
#   - ASan is enabled the Rust way, through RUSTFLAGS `-Zsanitizer=address` (NOT clang's
#     $SANITIZER_FLAGS / CFLAGS — those don't apply to rustc), exactly what OSS-Fuzz's `compile`
#     sets for FUZZING_LANGUAGE=rust. nightly is required for `-Zsanitizer`.
#
# This script is re-run OFFLINE at the PATCH tier and by verify-repo's air-gap check (SPEC §6.2
# item 9 / §6.5): the FIRST (online) run vendors every crates.io dependency of fuzz/, mayhem/kat/,
# and the qcms crate itself into $CARGO_HOME/vendor and installs a cargo [source] override at
# $CARGO_HOME/config.toml, so every later `cargo`/`cargo fuzz` invocation — regardless of which
# manifest it targets — resolves from that in-image vendor copy instead of the network. On re-run
# the vendor dir + override already exist, so this step is a no-op and nothing here touches the net.
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' — must be unset or a valid integer (kept for parity even
# though the Rust build doesn't invoke clang directly; cargo's cc-built deps might).
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${SRC:=/mayhem}"
: "${CARGO_HOME:?CARGO_HOME must be set (see mayhem/Dockerfile ENV, must live under /opt/toolchains)}"

: "${MAYHEM_JOBS:=$(nproc)}"
export MAYHEM_JOBS
# cargo-fuzz has no --jobs flag; cargo reads parallelism from CARGO_BUILD_JOBS.
export CARGO_BUILD_JOBS="$MAYHEM_JOBS"

# ---------------------------------------------------------------------------------------------
# Air-gapped vendoring (SPEC §6.5 / §6.2 item 9). One-time, online: vendors every registry
# dependency reachable from fuzz/Cargo.toml, mayhem/kat/Cargo.toml (the KAT helper crate, added
# below) and the qcms crate's own Cargo.toml into $CARGO_HOME/vendor, and writes the matching
# `[source]` replacement into $CARGO_HOME/config.toml (a GLOBAL cargo config outside the git tree,
# so it covers every manifest we build from, no per-crate .cargo/config.toml needed). qcms itself
# has no committed Cargo.lock (it's a library); generate one so the vendored version set is pinned
# before vendoring, instead of letting each cargo invocation re-resolve it later.
# ---------------------------------------------------------------------------------------------
VENDOR_DIR="$CARGO_HOME/vendor"
VENDOR_CFG="$CARGO_HOME/config.toml"

if [ ! -f "$SRC/Cargo.lock" ]; then
  echo "=== generating qcms/Cargo.lock (none committed upstream) ==="
  cargo generate-lockfile --manifest-path "$SRC/Cargo.toml"
fi

if [ ! -d "$VENDOR_DIR" ] || [ ! -f "$VENDOR_CFG" ]; then
  echo "=== vendoring cargo dependencies into $VENDOR_DIR (one-time, online) ==="
  cargo vendor \
    --manifest-path "$SRC/fuzz/Cargo.toml" \
    --sync "$SRC/mayhem/kat/Cargo.toml" \
    --sync "$SRC/Cargo.toml" \
    "$VENDOR_DIR" > "$VENDOR_CFG"
  echo "--- $VENDOR_CFG ---"; cat "$VENDOR_CFG"
fi

# RUST_DEBUG_FLAGS threads DWARF < 4 symbols (debuginfo=2 for compact, -Z dwarf-version=3 for the
# Rust user CUs). The -Clinker flag wires in the cc-wrapper that prepends a DWARF3 anchor object as
# the FIRST object in every link — this makes the -m1 readelf check in verify-repo see DWARF v3
# even though the precompiled ASan runtime CUs (from librustc-nightly_rt.asan.a) remain DWARF v5
# deeper in the binary. See the DWARF<4 block in the Dockerfile for the full rationale.
: "${RUST_DEBUG_FLAGS:=-C debuginfo=2 -Z dwarf-version=3 -Clinker=/opt/mayhem-dwarf3-anchor/cc-wrapper.sh}"
export RUST_DEBUG_FLAGS

echo "=== cargo fuzz build (image-default nightly toolchain, ASan via RUSTFLAGS, vendored deps) ==="
export RUSTFLAGS="${RUSTFLAGS:-} --cfg fuzzing $RUST_DEBUG_FLAGS -Zsanitizer=address -Cforce-frame-pointers"
echo "RUSTFLAGS=$RUSTFLAGS"

cd "$SRC/fuzz"
TRIPLE="x86_64-unknown-linux-gnu"
# `-O` (release w/ opt) + `--debug-assertions` mirrors OSS-Fuzz fuzzing defaults (catch
# overflow/debug asserts during fuzzing). cargo-fuzz 0.12 doesn't accept --jobs (nor forward it via
# `--`); it builds with cargo's default parallelism, controlled instead via CARGO_BUILD_JOBS above.
cargo fuzz build -O --debug-assertions fuzz_target_qcms
bin="$SRC/fuzz/target/$TRIPLE/release/fuzz_target_qcms"
if [ ! -x "$bin" ]; then
  echo "ERROR: expected fuzz binary not found at $bin" >&2
  exit 1
fi
# Copy to the exact OSS-Fuzz fuzzer name ("fuzz" — see oss-fuzz-targets.tsv) so the harness-parity
# gate matches by basename, and so it's what mayhem/Mayhemfile_fuzz's `cmd:` points at. NOTE: the
# output lands under /mayhem/bin/, NOT directly at /mayhem/fuzz — the repo already ships a
# directory named `fuzz/` (the cargo-fuzz crate) at the SAME level, which `cp` would otherwise
# copy *into* rather than overwrite.
mkdir -p /mayhem/bin
cp "$bin" "/mayhem/bin/fuzz"
cp "$SRC/fuzz/qcms_fuzzer.dict" "/mayhem/bin/fuzz.dict"

# ---------------------------------------------------------------------------------------------
# Behavioral test-oracle helper (SPEC §6.3): a small standalone KAT binary (mayhem/kat/) that
# drives the SAME public c_bindings entry points as the fuzz harness against a fixed, valid ICC
# profile and prints a derived value mayhem/test.sh asserts against. Built here (build.sh builds
# EVERYTHING, including the test helper) with the project's NORMAL flags — no sanitizer RUSTFLAGS —
# so it stays an honest, independent oracle artifact; test.sh only RUNS it.
# ---------------------------------------------------------------------------------------------
echo "=== building qcms_kat (behavioral test-oracle helper, normal flags) ==="
( cd "$SRC/mayhem/kat" && RUSTFLAGS="" cargo build --release )
cp "$SRC/mayhem/kat/target/release/qcms_kat" "/mayhem/qcms_kat"

echo "build.sh complete:"
ls -la /mayhem/bin/fuzz /mayhem/bin/fuzz.dict /mayhem/qcms_kat
