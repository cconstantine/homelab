# Amazon Ergo as a replacement for Qwen3.8-Flash-Next (as of 2026-12-02)

Box: 1x R9700 32GB (ROCm, gfx1201) + ~85 GiB usable DDR5. That is about 110 GB total for weights and KV cache, so roughly 95–100 GB of weights at 128K+ context. Baseline: Qwen3.8-Flash-Next 125B/A6B at UD-IQ4_XS, 80–95 tok/s decode measured on the box.

**Verdict: Ergo cannot run on this box.** It is 1.1T total / 55B active. The smallest official build is 626 GB. Even a hypothetical 1-bit GGUF would be about twice the box's memory, and decode would be roughly 10x slower than Flash-Next if it did fit. Ergo is only usable here through the hosted Bedrock API. There is no smaller or distilled Ergo variant, released or announced.

## Specs

- 1.1T total, 55B active per token, MoE: 256 routed experts (8 active) + 1 shared per layer. — [HF card](https://huggingface.co/Amazon-FMR/Ergo); [AWS](https://aws.amazon.com/products/ergo/)
- Context 1,048,576 tokens, max output 128K. Text only (cannot read images or screenshots). Reasoning is always on. Knowledge cutoff June 2026. Released 2026-12-01. — [HF card](https://huggingface.co/Amazon-FMR/Ergo)
- Weights: MXFP4 626 GB (default repo), MXFP8 1.17 TB, BF16 2.22 TB. — [HF card](https://huggingface.co/Amazon-FMR/Ergo)
- Engines: vLLM, SGLang (day one), Transformers (BF16), Docker Model Runner. GGUF and llama.cpp are not mentioned. The HF model tree lists 7 community quantizations by count only; none were checked. — [HF card](https://huggingface.co/Amazon-FMR/Ergo)
- License: "Amazon Ergo Open-Weights License". Free, allows commercial use and redistribution under an acceptable use policy. Coverage says hosted providers with more than $20M revenue need a separate deal with Amazon. — [HF card](https://huggingface.co/Amazon-FMR/Ergo); [DEV (secondary)](https://dev.to/furqank729/amazon-ergo-is-open-weights-not-open-source-heres-what-that-lets-you-do-and-a-626-gb-reality-3ihg)
- Bedrock pricing: $1 per million input tokens, $3 per million output, $0.03 per million cached input. Speed 400+ tok/s; a "Turbo" tier at 2,200 tok/s is in limited preview with pricing to be announced. — [AWS](https://aws.amazon.com/products/ergo/); [HF card](https://huggingface.co/Amazon-FMR/Ergo)
- Not stated anywhere I read: layer count, attention type, MTP, tool-call parser or format, hardware recommendation.

## Benchmarks vs. Flash-Next

| Benchmark | Ergo | Flash-Next | Notes |
|---|---|---|---|
| DeepSWE | 74.2 | 58.7 (v1.1) | Both are vendor numbers; harness parity unknown |
| Terminal-Bench 4.0 | 46.2 | 25.3 | Ergo's is Amazon's number; Flash-Next's is from AA |
| AutomationBench-AA | 70.0 | 55.9 | Amazon calls Ergo's an independently run leaderboard |
| FrontierSWE v2 | 31.5 | n/a | |
| AA Intelligence Index v5 | not listed yet | 29 | |

Ergo sources: [Amazon press release](https://www.aboutamazon.com/amazon-ergo), [HF card](https://huggingface.co/Amazon-FMR/Ergo). Flash-Next sources: see `small_vram_models.md` and `chinese_flash_moes.md`.

Taken at face value, Ergo is a much stronger coding agent: it is in the frontier class, with the press release putting it near Opus 5.5 on DeepSWE (74.2 vs 71.3) and Kimi K3.1 Pro ahead at 77.9. But Ergo is in a different weight class from Flash-Next (55B active vs 6B), so this is not a like-for-like local replacement. The benchmarks have not been independently verified. The model was released a day ago and Artificial Analysis does not list it yet.

## Why it can't run locally (arithmetic)

- Size: 1.1T params at about 1.6 bpw (IQ1_S-class) ≈ 220 GB. Even a flat 1.0 bpw is about 137 GB. Either is above the ~110 GB ceiling before any KV cache. MXFP4 at 626 GB is about 6x the ceiling.
- Speed, even if it fit: decode on this offload box is bounded by the active-expert bytes read from DDR5 per token. 55B active is about 9x Flash-Next's 6B. Scaling linearly from Flash-Next's 80–95 tok/s gives about 9–10 tok/s as a rough upper bound, before long-context slowdown and before counting reasoning tokens (Ergo always reasons).

## Options

1. **Keep Flash-Next locally.** Nothing in the Ergo release changes the local picture.
2. **Use Ergo through Bedrock for hard tasks.** At $1/$3 per million tokens it is cheap for a frontier-class model. Amazon gives about $1.41 per task on its AI SWE benchmark. It works with Claude Code, OpenCode, Codex, and Kiro via Bedrock. The trade-off is that it is no longer local: data leaves the box, though Bedrock advertises zero data retention.
3. **Watch for a distilled or smaller Ergo.** Nothing has been announced.
