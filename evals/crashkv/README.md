# crashkv: a coding eval for local models

One Rust project, built from an empty crate by an agent on its own: a
transactional key-value store that survives power cuts (`starter/SPEC.md`).
Hidden tests (`hidden/`) score it out of 100 on a simulated disk that cuts the
power at every storage operation, fails writes and syncs, and flips bits.

    docker build -t crashkv-harness:1 harness   # Rust, OpenCode, nginx
    harness/check-tests.sh                      # tests the tests (below)
    harness/run.sh qwen 1                       # one run, then its score

- `harness/targets.json`: the model servers, with each model's own recommended
  sampling. Reasoning effort is each model's default.
- `harness/run.sh`: OpenCode with one fixed prompt, 4 CPUs, 3GB and 60 minutes
  (`LIMIT` seconds). Its container reaches only the model server, through a
  proxy that adds the API key, and never sees the hidden tests.
- `harness/bench.py`: speed at 4K, 34K and 231K tokens, with a fact to find.
- `results/<target>/<n>/` (not in git): the code in `work/`, the transcript in
  `log/events.jsonl`, `score.json` and `summary.json`.
- `harness/check-tests.sh`: the reference solution must score 100, and each of
  13 deliberate bugs in it must lose points.

A run on ryzen shares the CPU with the model server. That costs Strata, which
computes experts on the CPU, more than a model that is all in VRAM.

## In smelt, and tuning

- The 2026-12-19 comparison ran in smelt instead: `harness/smelt-brief.py`
  writes the brief, and `harness/smelt-score.sh <conversation> <results dir>`
  collects and scores a finished run.
- `harness/sweep.py` compares llama.cpp settings in a throwaway container.
  Scale llama-cpp-ryzen to 0 first. Its results are in the comments on
  muse-glimmer-1.5 in `ai/llama_cpp.tf`.
