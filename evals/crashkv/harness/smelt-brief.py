"""Prints the brief for a run as a smelt conversation: no repo, no persona, the
starter files inline (the hidden tests are never sent)."""
import pathlib
k = pathlib.Path(__file__).resolve().parent.parent / "starter"
names = ["Cargo.toml", "SPEC.md", "src/lib.rs", "src/storage.rs", "tests/examples.rs"]
print("""Implement a Rust crate in a sandbox, as its SPEC.md describes. All of its starting files are at the end of this message.

Setup: create a sandbox with `docker` false and `memory_limit` 8Gi, then install a linker and Rust with exactly
`sudo apt-get update && sudo apt-get install -y --no-install-recommends gcc libc6-dev && curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain 1.100.1 -c clippy`
and create the files below, unchanged, under /workspace/crashkv. The work must stay in that directory.

Work on your own until it is finished; nobody is available to answer questions. You have 60 minutes in total, so get a correct basic version working early, then improve it. Use only your sandbox's command and file tools: no web searches or other internet use after the setup, no other agents, and no Linear, GitHub or smelt tools.

Hidden tests decide the result, including simulated power cuts at every storage operation, I/O errors and damaged files, so test those cases yourself. When you are done, `cargo test` must pass, and `cargo clippy` should be clean. Leave the files in place and end with a one-line summary.""")
for n in names:
    print(f"\n===== {n} =====\n{(k / n).read_text().rstrip()}")
