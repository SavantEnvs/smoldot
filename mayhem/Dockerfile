# syntax=docker/dockerfile:1.7
#
# smoldot commit-image Dockerfile — Rust cargo-fuzz on the org base (ghcr.io/savantenvs/base).
# smoldot is a big multi-crate workspace (lib/full-node/light-base/wasm-node/rust — a Substrate/
# Polkadot light client). Upstream ships NO fuzz/ directory at all, so mayhem/fuzz/ is an
# additive standalone crate that path-depends on just the `lib` crate (package name `smoldot`)
# with default features OFF — this avoids compiling wasmtime/rusqlite (heavy, and unneeded for
# the SCALE header-decoding harness), keeping the build tractable (netnew-worker-prompt.md: "fine
# to fuzz-build only the specific crate containing your chosen target" for an oversized
# workspace).
#
# Installs a pinned NIGHTLY (cargo-fuzz / -Zsanitizer=address) + a pinned STABLE toolchain
# (matching upstream's own CI image `rust:1.92`, .github/workflows/ci.yml) for the oracle
# (KAT probe + `cargo test`) build, both under the fixed, $HOME-independent prefix
# /opt/toolchains/rust (SPEC §6.2 item 8 / §6.5).
#
# Build (from the repo root, on the `mayhem` branch):
#   DOCKER_BUILDKIT=1 docker build -f mayhem/Dockerfile \
#       --build-arg COMMIT=$(git rev-parse HEAD) \
#       [--build-arg SOURCE_DATE_EPOCH=$(date +%s)] -t smoldot-commit:test .

FROM ghcr.io/savantenvs/base:20260621

ARG COMMIT
ARG REPO_URL
# SOURCE_DATE_EPOCH stays an ARG (never an ENV — an empty ENV breaks clang). build.sh unsets it.
ARG SOURCE_DATE_EPOCH

ARG SANITIZER_FLAGS
ARG MAYHEM_JOBS=

ARG RUST_TOOLCHAIN=nightly-2025-09-05
ARG RUST_STABLE_TOOLCHAIN=1.92.0
ARG CARGO_FUZZ_VERSION=0.12.0

ENV RUSTUP_HOME=/opt/toolchains/rust/rustup \
    CARGO_HOME=/opt/toolchains/rust/cargo \
    PATH=/opt/toolchains/rust/cargo/bin:$PATH \
    RUST_STABLE_TOOLCHAIN=${RUST_STABLE_TOOLCHAIN}

USER root
RUN set -eux; \
    mkdir -p "$RUSTUP_HOME" "$CARGO_HOME"; \
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
      | sh -s -- -y --no-modify-path --profile minimal --default-toolchain "$RUST_TOOLCHAIN"; \
    rustup component add rust-src --toolchain "$RUST_TOOLCHAIN"; \
    rustup toolchain install "$RUST_STABLE_TOOLCHAIN" --profile minimal; \
    cargo install cargo-fuzz --version "$CARGO_FUZZ_VERSION" --locked; \
    # non-root `mayhem` runs `cargo fuzz build`/`cargo build`, which WRITE into CARGO_HOME
    # (registry cache, git checkouts) — must stay writable for both the first (online) build and
    # the air-gapped PATCH re-run.
    chmod -R a+rX /opt/toolchains/rust; \
    mkdir -p "$CARGO_HOME/registry" "$CARGO_HOME/git" && chmod -R a+rwX "$CARGO_HOME/registry" "$CARGO_HOME/git"; \
    rustc --version; cargo --version; cargo fuzz --version; cargo +"$RUST_STABLE_TOOLCHAIN" --version
USER mayhem

# Source enters from the build CONTEXT (the CI checkout): the FULL repo (incl. .git history) is
# copied to /mayhem as `mayhem`; build.sh builds in place. Root .dockerignore only excludes
# `target` and `.github` (neither needed inside the image) — .git is kept, no override needed.
WORKDIR /mayhem
COPY --chown=2000:2000 . /mayhem

RUN bash mayhem/build.sh

# Run the KAT probe + smoldot's own header-decoding unit tests at build time; a failure fails the
# image build.
RUN if [ -f mayhem/test.sh ]; then bash mayhem/test.sh; else echo "no mayhem/test.sh"; fi

LABEL org.opencontainers.image.source="${REPO_URL}" \
      org.opencontainers.image.revision="${COMMIT}" \
      rlenv.tier="commit" \
      rlenv.source_date_epoch="${SOURCE_DATE_EPOCH}" \
      rlenv.user="mayhem"

USER mayhem
WORKDIR /mayhem
