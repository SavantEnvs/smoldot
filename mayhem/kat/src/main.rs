//! KAT (known-answer test) probe for smoldot/mayhem/test.sh.
//!
//! Decodes a FIXED, real SCALE-encoded Substrate block header (Kusama block #7472481, copied
//! from smoldot's own `lib/src/header/tests/header-kusama-7472481` regression fixture) via
//! `smoldot::header::decode`, then:
//!   1. asserts the decode succeeds and its digest carries at least one log item (a mis-parse
//!      that silently produces an empty/wrong digest would still "succeed" as an Ok(..), so this
//!      catches that class of bug too);
//!   2. re-encodes the decoded header (`HeaderRef::scale_encoding`) and asserts it reproduces the
//!      ORIGINAL bytes exactly — this is the same round-trip property smoldot's own
//!      `decode_reencode_kusama_7472481` unit test asserts, so a decode OR an encode regression
//!      both fail this;
//!   3. prints one deterministic line whose fields are all COMPUTED from the parse (block number,
//!      digest log count, a hash prefix, the reencoded length) for test.sh to grep an exact match
//!      against.
//!
//! A neutered smoldot (built under the sabotage shim's LD_PRELOAD, which `_exit(0)`s every
//! non-system executable before this ever prints) makes test.sh's exact-string grep fail; a
//! *behaviorally wrong* decoder fails one of the `assert_eq!`/`expect` calls below before
//! printing anything at all — either way this is a behavioral oracle, not a liveness/marker
//! check (netnew-worker-prompt.md §4).
//!
//! Dynamically linked by default (Rust, unlike Go, needs no cgo trick for this — see port-rust
//! skill); build.sh asserts `file <bin> | grep 'dynamically linked'` as a regression guard.

const KUSAMA_HEADER: &[u8] = include_bytes!("../fixtures/header-kusama-7472481");

fn main() {
    let header =
        smoldot::header::decode(KUSAMA_HEADER, 4).expect("KAT: decode of fixed header failed");

    let digest_logs = header.digest.logs().count();
    assert!(digest_logs > 0, "KAT: expected at least one digest log");

    let reencoded: Vec<u8> = header
        .scale_encoding(4)
        .fold(Vec::new(), |mut acc, chunk| {
            acc.extend_from_slice(chunk.as_ref());
            acc
        });
    assert_eq!(
        reencoded, KUSAMA_HEADER,
        "KAT: decode-then-reencode did not round-trip to the original bytes"
    );

    let number = header.number;
    let hash = header.hash(4);

    println!(
        "KAT_RESULT number={} digest_logs={} hash_prefix={:02x}{:02x}{:02x}{:02x} reencode_len={}",
        number, digest_logs, hash[0], hash[1], hash[2], hash[3], reencoded.len()
    );
}
