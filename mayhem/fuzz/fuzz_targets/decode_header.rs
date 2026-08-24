//! Fuzz `smoldot::header::decode` — the SCALE decoder for a Substrate/Polkadot-style block
//! header (lib/src/header.rs). This is a pure, self-contained parsing entry point: bytes in,
//! `Result<HeaderRef, Error>` out, no file I/O, no network, no async. It also exercises the
//! per-consensus-engine digest-log decoders it delegates to (aura/babe/grandpa sub-modules),
//! which is where most of the real parsing complexity (and historical bugs, e.g. upstream issue
//! #2336 regression-tested in lib/src/header/tests.rs) lives.
//!
//! block_number_bytes is fixed at 4 (the value every real chain in the test-suite/seeds above
//! uses, and the value smoldot's own unit tests use) so the fuzzer spends its whole budget on the
//! header encoding itself rather than exploring a parameter that upstream chains don't vary.
//!
//! Takes bytes ONLY from the fuzzer — no file I/O, per netnew-worker-prompt.md §3.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    if let Ok(header) = smoldot::header::decode(data, 4) {
        // Also exercise the re-encoding path (HeaderRef::scale_encoding): smoldot's own test
        // suite asserts decode-then-reencode round-trips byte-for-byte
        // (decode_reencode_kusama_7472481), so this is genuine additional surface, not just
        // decode. Discard the result — we only care that it doesn't panic/OOM/hang.
        let reencoded: Vec<u8> = header
            .scale_encoding(4)
            .fold(Vec::new(), |mut acc, chunk| {
                acc.extend_from_slice(chunk.as_ref());
                acc
            });
        std::hint::black_box(reencoded);

        // hash() is cheap (a single blake2b over the re-derived encoding) and is on the hot path
        // for every header a real node processes (block import, sync).
        std::hint::black_box(header.hash(4));
    }
});
