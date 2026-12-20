# Strata (https://github.com/Niko1221/Strata) on ryzen, for
# Qwen3.8-Flash-Next. Scaled to 0 while llama-cpp-ryzen has the GPU: see
# ryzen_server in llama_cpp.tf.
# Strata is an inference engine built for this one MoE: it keeps the hot
# experts in VRAM (pre-filled from a routing profile), computes the misses on
# the CPU, and drafts tokens with the model's MTP layer. Same R9700, same
# model, measured against llama.cpp's best split (--n-cpu-moe 40 plus its
# --moe-cache-mib expert cache; see llama_cpp.tf):
#
#                          llama.cpp+cache   strata IQ3_S
#   ~4k prompt   pp / tg    449 / 29 tok/s   2105 / 82 tok/s
#   34k prompt   pp / tg    398 / 26         1980 / 55
#   ~231k ctx    pp / tg    286 / 12.5       2089 / 75
#
# Both pass the near-full-context probe from llama_cpp.tf (a fact buried
# early in ~231k tokens, asked for at the end). A 231k-token prompt reads in
# ~2 minutes instead of ~14. Like llama-cpp-ryzen, it answers one request at
# a time.
#
# Strata runs ISTA-DASLab's GSQ-RCO quants and unsloth's UD-IQ4_XS and up,
# not the UD-Q3_K_XL llama.cpp used. Two of them fit ryzen's RAM alongside
# everything else there with every expert in RAM: ISTA's IQ3_S (Strata holds
# ~62GB) and unsloth's UD-IQ4_XS (~5GB more); see strata_models. UD-Q4_K_XL's
# 72GB of experts don't, so Strata would read part of them from the SSD.
#
# The served model name is Strata's own (GET /v1/models, e.g.
# qwen3.8-flash-next-iq3_s), and it changes with strata_model. Since 0.2.22 a
# request naming any other model gets 404 model_not_found, so switching sizes
# means repointing clients (smelt: its default model and each conversation's
# model, provider 2 in smelt-db). Clients need
# the API key:
#   kubectl -n ai get secret strata-ryzen -o jsonpath='{.data.API_KEY}' | base64 -d
# /metrics (vLLM-style names) needs the key too; Prometheus reads it from the
# strata_api_key output.

locals {
  # The served size: a key of strata_models. Each keeps its own folder, so
  # switching back is this line and a restart.
  strata_model = "UD-Q4_K_XL"

  strata_models = {
    IQ3_S = {
      family  = ""
      hf_path = "ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF/resolve/ed59f92082b1e93c0e96d60a8b11aab089b52f09/IQ3_S"
      # name -> sha256, as pinned in Strata's setup.py (ISTA_FILES)
      files = {
        "Qwen3.8-Flash-Next-GSQ-RCO-IQ3_S-00001-of-00002.gguf" = "4c1eb2ceb4915e1192f4f386021897bde56a97f40a0bb78bb86465e0f7d2aca3"
        "Qwen3.8-Flash-Next-GSQ-RCO-IQ3_S-00002-of-00002.gguf" = "316b46f3a2dbd68c900f43136ab9449f9dcc3725dfd8c794847c204bc161e113"
      }
      # Engine flags for this size, on top of strata_user_args (flag -> value).
      # A fixed expert-cache size, in slots: --expert-cache auto overshoots on
      # the R9700 at 256K context: it sizes for ~10k slots, then grows the
      # cache to ~13.3k (25GB) and leaves too little VRAM for the MTP draft
      # head and the verify buffers, so the engine exits while loading ("the
      # draft head does not fit" / "the device arena (75 MiB) does not fit").
      # 9500 starts reliably (it ends up holding ~12.4k slots, 23.5GB, as
      # smaller blobs pack in).
      args = { "--expert-cache" = "9500" }
    }
    # Unsloth's ~4-bit file: IQ3_S gate/up experts with IQ4_NL downs (Q8_0 in
    # five layers). Closer to the full model than ISTA's IQ3_S (mean KL vs
    # Q8_0 0.101 instead of 0.144, Strata's docs/QUANTS.md); ~5GB more RAM.
    "UD-IQ4_XS" = {
      family  = "unsloth"
      hf_path = "unsloth/Qwen3.8-Flash-Next-GGUF/resolve/38bb39ee97821de2c9009abb7e93950eec396e66/UD-IQ4_XS"
      # name -> sha256, as pinned in Strata's setup.py (UNSLOTH_IQ4_XS_SHARDS)
      files = {
        "Qwen3.8-Flash-Next-UD-IQ4_XS-00001-of-00003.gguf" = "5ce89370720f8bf90890f439361282104c1aa1482d4013bb9a50923e758e71a4"
        "Qwen3.8-Flash-Next-UD-IQ4_XS-00002-of-00003.gguf" = "577a38a2392b40ca2193cea502e1d92f60b8cd370675d308e0ec21885d9daaa7"
        "Qwen3.8-Flash-Next-UD-IQ4_XS-00003-of-00003.gguf" = "d4634e6d84f0ebb0940be15c90d3790bf6464e3dea3a1cddc567dc0e83ad8833"
      }
      # Setup picks --ple-io ram for this file: the 27GiB n-gram table copied
      # into RAM beside the 55GiB of experts, ~85GB at load, and the kernel
      # killed the engine. mmap reads it from the NVMe as IQ3_S's is. The
      # expert cache is left to the engine until a start shows it overshoots.
      args = { "--ple-io" = "mmap" }
    }
    # Unsloth's 11-04 "Dynamic v3.1" re-quant of UD-IQ4_XS: other tensor
    # types (Q5_0 experts in 33 layers) and four files instead of three, so
    # Strata (0.2.11+) gives it its own name; the key doubles as MODEL. Mean
    # KL vs Q8_0 0.084 per unsloth's table (not Strata's measurement, so not
    # directly comparable with the 0.101 above). Same ~87GiB as UD-IQ4_XS,
    # with the 26.8GiB n-gram table now its own last shard.
    "UD-IQ4_XS-v31" = {
      family  = "unsloth"
      hf_path = "unsloth/Qwen3.8-Flash-Next-GGUF/resolve/d96201194f103c906994f283f504209dc8d2a10c/UD-IQ4_XS"
      # name -> sha256 at the revision Strata's setup.py pins (d9620119)
      files = {
        "Qwen3.8-Flash-Next-UD-IQ4_XS-00001-of-00004.gguf" = "93ff23a08e5cd7501f24fa16f5b415d5807d0175e04edd3ed6a7a41b601a4eef"
        "Qwen3.8-Flash-Next-UD-IQ4_XS-00002-of-00004.gguf" = "13d5dc8b93d039e4cfade5a9af7037f10c97f7ec4e53f75bd2e9ae34aae54aeb"
        "Qwen3.8-Flash-Next-UD-IQ4_XS-00003-of-00004.gguf" = "f6b9b5934908a2043732269dd740155d0f921d0763a1dcdd3452246311651f87"
        "Qwen3.8-Flash-Next-UD-IQ4_XS-00004-of-00004.gguf" = "5de8b5dbf89409acc39468decafd4a4a95b13c29d88a14b0356107897829ec36"
      }
      # Same RAM budget as UD-IQ4_XS, so the same reason to mmap the table.
      args = { "--ple-io" = "mmap" }
    }
    # Unsloth's 4-bit K-quant experts: mean KL vs Q8_0 0.056 instead of
    # UD-IQ4_XS's 0.101, top token 93.1% instead of 88.9%, p99 KL 0.83
    # instead of 1.60 (Strata's docs/QUANTS.md). The v3.1 re-shard at
    # d9620119: the same tensors as the 38bb39ee files Strata downloads, with
    # the n-gram table in a shard of its own -- byte-identical to
    # UD-IQ4_XS-v31's last shard. Strata takes this layout from files already
    # in MODEL_PATH (setup.py's UNSLOTH_Q4_V31_SHARDS). 77GB of experts,
    # ~17.5GB more than UD-IQ4_XS, so part of them may be read from the SSD.
    "UD-Q4_K_XL" = {
      family  = "unsloth"
      hf_path = "unsloth/Qwen3.8-Flash-Next-GGUF/resolve/d96201194f103c906994f283f504209dc8d2a10c/UD-Q4_K_XL"
      # name -> sha256, as pinned in Strata's setup.py (UNSLOTH_Q4_V31_SHARDS)
      files = {
        "Qwen3.8-Flash-Next-UD-Q4_K_XL-00001-of-00004.gguf" = "acc44040f74d0e55fb89c3967056cce5dbda1bcc52e909c3ba6fc72b5e9c0858"
        "Qwen3.8-Flash-Next-UD-Q4_K_XL-00002-of-00004.gguf" = "45792ae869072d8229384c51c7c73dd959e191505252b41dd71852d9746f5ce4"
        "Qwen3.8-Flash-Next-UD-Q4_K_XL-00003-of-00004.gguf" = "8c76e79d444b16a663d9c8db54e585ed3b1da13eebd2619c37b0c355da803c82"
        "Qwen3.8-Flash-Next-UD-Q4_K_XL-00004-of-00004.gguf" = "5de8b5dbf89409acc39468decafd4a4a95b13c29d88a14b0356107897829ec36"
      }
      args = {
        # Setup would pick --ple-io ram here too (93 GiB clears its 48 +
        # 28.8 + 16 GB rule): the same out-of-RAM kill as UD-IQ4_XS.
        "--ple-io" = "mmap"
        # Setup would keep every expert in RAM (93 GiB clears 71.7 + 16),
        # a 71.7GiB pinned arena that leaves ~4GiB of MemAvailable beside the
        # conversation cache. 56 (the arena UD-IQ4_XS holds) kept the hottest
        # experts in RAM but only 2400 of the 3381 expert slots a 32K prompt
        # chunk borrows, so prompts of 50K+ tokens read the other 981 from the
        # SSD on every chunk (engine 0.1.69's startup warning). At 59
        # (2026-11-27) 3300 of 3383 stay in RAM (~3GiB per 1000 slots; the
        # last 83 would need ~60); MemAvailable 20.3GB at start, 17.5GB with
        # the 7GiB conversation cache in use.
        "--resident-budget-gib" = "59"
      }
    }
    # Qwen4-35B-A3B: another model, on another engine (strata-q4-lite,
    # Strata 0.2.26+). Ultra is the pack for 32GB cards: same top token as
    # the BF16 original 97.6% (Balanced 96.8%). Measured
    # 2026-12-04 on 0.2.27, one request each: 76 tok/s on a short prompt; a
    # 220K-token prompt read at 1380 tok/s (160s), then 64 tok/s, and the fact
    # buried early in it was found. All experts start in VRAM; the K/V takes
    # room from them as the context grows (32045 of 32624MiB used at 220K).
    # RAM only holds the Q8_0 n-gram table (20GiB), which setup picks
    # over Q4 on this much RAM. Served as qwen4-35b-a3b-ultra; thinks by
    # default (effort high). No pictures: the engine can't read them yet.
    "Qwen4-35B-A3B-Ultra" = {
      family  = "qwen4-35b-a3b"
      model   = "Ultra"
      hf_path = "strata-engine/Qwen4-35B-A3B-Strata/resolve/e41f3637798568c4e0f7844bf14c217bbbe0f69e"
      # The file the run settings' args name (the first by name is the MTP
      # sidecar, which they don't).
      main_file = "Qwen4-35B-A3B-Ultra.strata"
      # A preset keeps every --set it was ever started with, so on the default
      # one this would inherit UD-Q4_K_XL's --resident-budget-gib.
      preset = "qwen4"
      # name -> sha256, as pinned in Strata's qwen4_family.py (FILES and
      # TOKENIZER_FILES)
      files = {
        "Qwen4-35B-A3B-Ultra.strata"       = "63c6473c4e561457590e9b209ad6b0366011a60fdec12f6d74781e2bb2205438"
        "Qwen4-35B-A3B-PLE-Q8_0.gguf"      = "d40e5a44c5859d1a9c215c219feb1108d212898f8f3b74565703e3147d7bbf56"
        "Qwen4-35B-A3B-MTP.strata"         = "a88c15d27b271bb379ff03755c49bea761d5c17ec55ddb0b3ef36e1a3eebcbc2"
        "tokenizer/tokenizer.json"         = "acfb8b5f1aefe5b6705cb33f4bd82e0525efcd6c26658f26a15397696983262e"
        "tokenizer/tokenizer_config.json"  = "316eca8075beddb07a7b31357de252d0a208b9e550d44ec723459e46c8dafda9"
        "tokenizer/chat_template.jinja"    = "33d8fe1cbc49b3320af4afe54b00b9cb14dbf26745e2284fa601bbf46eb958e0"
        "tokenizer/generation_config.json" = "fd7aeda4b1c5c23c80381ab32a06bde66a1da9a0266a3ae75eff7395c83a09fc"
      }
      args = {}
    }
  }

  strata           = local.strata_models[local.strata_model]
  strata_model_dir = "/var/lib/rancher/strata/models/${local.strata_model}"
  strata_files     = local.strata.files
  strata_hf_path   = local.strata.hf_path
  strata_main_file = try(local.strata.main_file, sort(keys(local.strata_files))[0])

  # strata_user_args and the draft vocabulary are Flash-Next's: Qwen4's engine
  # has none of these flags.
  strata_flash_next = local.strata.family != "qwen4-35b-a3b"

  # Engine flags for every Flash-Next size, written to the run settings' "user_args",
  # which Strata applies over the args setup generates at every start (and
  # keeps when setup runs again). Per-size flags (strata_models' args) follow.
  strata_user_args = concat(local.strata_flash_next ? [
    # Park (keep resumable) only conversations of 8K tokens or more, so short
    # side requests don't push a long parent conversation out.
    "--conversation-cache-min-tokens", "8192",
    # Keep prompt checkpoints spread back from the conversation's end: an
    # agent that rewrites its history a few thousand tokens back resumes near
    # the edit. Same RAM.
    "--prompt-cache-spread",
    # The English/code draft vocabulary: 81MiB of VRAM instead of 213MiB for
    # the default CJK one -- part of what makes 256K context fit.
    "--mtp-draft-vocab", "/opt/strata/terminal/data/draft_vocab_en.bin",
    # Hold 2048MiB of VRAM back from the expert cache (default 700). With
    # UD-IQ4_XS the default left <420MiB free mid-request, and at 1280 the
    # driver still saw <750MiB free near 245K context; amdgpu then pages
    # GPU memory to RAM and GPU<->host copies and verify windows stall
    # (exit -6/-15, #2065). Costs ~600 of ~10.9K cache slots.
    "--vram-reserve-mib", "2048",
    # Park a conversation only when its snapshot plus this much would still
    # be MemAvailable (default 2560). ryzen's vm.min_free_kbytes=1G and
    # vm.watermark_scale_factor=100 already keep RAM free ahead of these
    # multi-GB allocations (without them a park waited up to 107s on reclaim
    # and the watchdog aborted the engine), and MemAvailable excludes that
    # headroom, so the full default floor counted it twice and refused
    # parking 220K-token conversations.
    "--conversation-cache-min-free-mib", "1024",
    # Fixed, not sized from MemAvailable at start (which the watermarks
    # shrink to ~5.9GB): two 150-240K-token conversations (3.4-4.6GB each).
    # 11264 (three) filled up to leave ~3GB of RAM available, and the
    # reclaim that followed stalled the GPU (verify timeouts, twice in 7
    # minutes). The floor still gates each park.
    "--conversation-cache-mib", "7168",
  ] : [], flatten([for flag, value in local.strata.args : [flag, value]]))

  # Top-level server settings in the run settings (not engine flags).
  strata_server_settings = merge({
    # Also read a declared tool's call written in a near-miss form (JSON in
    # <tool_call>, a <function=...> block without <tool_call>, ...). Strata's
    # agent turns: 98.3% read as intended with it, 92.9% without.
    tool_call_recovery = true
  }, { for k, v in { draft_vocab = "en" } : k => v if local.strata_flash_next })
}

resource "random_password" "strata_api_key" {
  length  = 48
  special = false
}

resource "kubernetes_secret" "strata_ryzen" {
  metadata {
    name      = "strata-ryzen"
    namespace = kubernetes_namespace.namespace.metadata.0.name
  }

  data = {
    API_KEY = random_password.strata_api_key.result
  }
}

resource "kubernetes_ingress_v1" "strata_ryzen" {
  metadata {
    name      = "strata-ryzen"
    namespace = kubernetes_namespace.namespace.metadata.0.name
  }

  spec {
    rule {
      host = "strata-ryzen.${var.domain}"
      http {
        path {
          backend {
            service {
              name = kubernetes_service_v1.strata_ryzen.metadata.0.name
              port {
                number = 8080
              }
            }
          }
        }
      }
    }
  }
}

resource "kubernetes_ingress_v1" "strata_ryzen_tls" {
  metadata {
    name      = "strata-ryzen-tls"
    namespace = kubernetes_namespace.namespace.metadata.0.name
    annotations = {
      "traefik.ingress.kubernetes.io/router.middlewares" = "cert-manager-redirect-https@kubernetescrd,cert-manager-hsts-headers@kubernetescrd"
    }
  }

  spec {
    rule {
      host = "strata-ryzen.${var.tls_domain}"
      http {
        path {
          backend {
            service {
              name = kubernetes_service_v1.strata_ryzen.metadata.0.name
              port {
                number = 8080
              }
            }
          }
        }
      }
    }
  }
}

resource "kubernetes_service_v1" "strata_ryzen" {
  metadata {
    name      = "strata-ryzen"
    namespace = kubernetes_namespace.namespace.metadata.0.name
  }
  spec {
    selector = {
      name = "strata-ryzen"
    }
    port {
      port        = 8080
      target_port = 8080
    }
  }
}

resource "kubernetes_deployment_v1" "strata_ryzen" {
  wait_for_rollout = false
  metadata {
    name      = "strata-ryzen"
    namespace = kubernetes_namespace.namespace.metadata.0.name
  }
  spec {
    replicas = local.ryzen_server == "strata" ? 1 : 0 # ryzen_server: llama_cpp.tf
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        name = "strata-ryzen"
      }
    }

    template {
      metadata {
        # For the "LLM servers" Grafana dashboard; see llama_cpp.tf.
        labels = {
          name       = "strata-ryzen"
          llm_engine = "strata"
          llm_model  = lower(local.strata_flash_next ? "qwen3.8-flash-next-${local.strata_model}" : local.strata_model)
        }
      }
      spec {
        node_selector = {
          "amd.com/gpu.type"       = "r9700"
          "kubernetes.io/hostname" = "ryzen"
        }

        # ryzen is tainted dedicated=strata (amd-device-plugin/main.tf).
        toleration {
          key      = "dedicated"
          operator = "Equal"
          value    = "strata"
          effect   = "NoSchedule"
        }

        # Strata's docker/compose files ask for a two-minute stop.
        termination_grace_period_seconds = 120

        # Same downloader as llama-cpp-ryzen's, plus a check against Strata's
        # pinned hashes (a wrong file would otherwise only show up as a
        # failed "prepare" step minutes into the first start).
        init_container {
          name  = "init-model"
          image = "curlimages/curl:8.11.1"
          command = ["sh", "-c", <<-EOT
            set -e
            apk add --no-cache aria2 coreutils >/dev/null
            cd /models
            %{for f, sum in local.strata_files~}
            if [ ! -f ${f} ]; then
              echo "downloading ${f}"
              aria2c -x8 -s8 -k1M -c --max-tries=20 --retry-wait=10 \
                --file-allocation=none --summary-interval=30 \
                -d /models -o ${f} "https://huggingface.co/${local.strata_hf_path}/${f}"
              echo "${sum}  ${f}" | sha256sum -c
            fi
            %{endfor~}
          EOT
          ]
          security_context {
            run_as_user = 0
          }
          volume_mount {
            name       = "strata-models"
            mount_path = "/models"
          }
        }

        container {
          name = "strata"
          # Not 0.2.20 or 0.2.21: a request without sampling ran greedy with
          # --mtp there (#7070, fixed in 0.2.22).
          image = "ghcr.io/niko1221/strata:0.2.27-rocm-gfx120x"

          # Wraps the image's entrypoint (tini -> entrypoint.sh run) for what
          # its env vars can't set:
          #  - memlock: Strata pins host memory for the experts and the
          #    streamed K/V; the container default here is 8MiB.
          #  - strata_user_args and strata_server_settings, written into the
          #    served model's saved run settings (the ones whose args name
          #    strata_main_file), which launch reads. They don't exist before the
          #    first start has prepared the model, so a new size may need one
          #    restart to pick these up.
          command = ["/bin/sh", "-c", <<-EOT
            ulimit -l unlimited
            /opt/strata/terminal/python/bin/python3 -c '
            import glob, json, sys
            want, user_args, settings = sys.argv[1], json.loads(sys.argv[2]), json.loads(sys.argv[3])
            for p in glob.glob("/data/install/strata-*.json"):
                d = json.load(open(p))
                if not any(want in x for x in d["args"]):
                    continue
                d["user_args"] = user_args
                d.update(settings)
                json.dump(d, open(p, "w"), indent=1)
            ' "${local.strata_main_file}" '${jsonencode(local.strata_user_args)}' '${jsonencode(local.strata_server_settings)}'
            exec /usr/bin/tini -- /opt/strata/entrypoint.sh run
          EOT
          ]

          env {
            name  = "MODEL"
            value = try(local.strata.model, local.strata_model)
          }
          dynamic "env" {
            for_each = try([local.strata.preset], [])
            content {
              name  = "PRESET"
              value = env.value
            }
          }
          dynamic "env" {
            for_each = local.strata.family != "" ? [local.strata.family] : []
            content {
              name  = "FAMILY"
              value = env.value
            }
          }
          # The per-size flags again, as `strata launch --set flag=value`
          # (the entrypoint passes each word of STRATA_SET): applied to the
          # launch config at every start, including a new size's first,
          # before any run settings exist for the wrapper above to patch.
          env {
            name  = "STRATA_SET"
            value = join(" ", [for flag, value in local.strata.args : "${trimprefix(flag, "--")}=${value}"])
          }
          env {
            name  = "MODEL_PATH"
            value = "/models"
          }
          env {
            name  = "CONTEXT"
            value = "256k"
          }
          env {
            name  = "PARALLEL"
            value = "1"
          }
          env {
            name  = "VISION"
            value = "off"
          }
          env {
            name  = "TUNE"
            value = "skip"
          }
          # Route tail skip (on by default on RDNA4) leaves out a missed expert
          # that every token of a verify window ranks 7th or lower: faster on
          # cards that miss often, but the answers drift from the model's. Here
          # 97-99% of experts hit VRAM, so it saved little, and long agent
          # conversations started writing the wrong tool's name.
          env {
            name  = "STRATA_ROUTE_TAIL_SKIP"
            value = "0"
          }
          # Two gfx12 speed defaults that change the answers, off. Each costs about
          # as much as UD-IQ4_XS -> UD-Q4_K_XL gained (mean KL vs Q8_0 0.101 ->
          # 0.056). CPU share: the CPU takes part of every prompt chunk of 1,536
          # tokens or less (first-token KL ~0.02), so nearly every agent turn,
          # which appends 40-800 tokens; it saved a few hundred ms on those.
          # MMQ_KQ: K-quant prompts on llama.cpp's MMQ kernels (KL ~0.03, +10-17%
          # prompt speed); 0.2.14 moved prompts to Strata's own kernels, so this
          # may be a no-op now -- the engine log's gfx12 lines say which are on.
          env {
            name  = "STRATA_PREFILL_CPU_SHARE"
            value = "0"
          }
          env {
            name  = "STRATA_MMQ_KQ"
            value = "0"
          }
          # The hyper-connection projections stay bf16 instead of being
          # quantized to Q8_0 at load ("decode faster, answers differ
          # slightly"; no KL given). Measured 2026-11-26 on 0.2.22, 12 replies of
          # 200+ tokens each: decode at 0-50K context 62.4 tok/s vs 63.0 with
          # Q8 (within noise); the expert cache is 129 slots (1.7%) smaller.
          env {
            name  = "STRATA_HC_Q8"
            value = "0"
          }
          # One log line per finished request.
          env {
            name  = "STRATA_REQUEST_LINES"
            value = "1"
          }
          # Not HSA_USERPTR_FOR_PAGED_MEM=0 (docs/AMD_HIP.md, #750): tried
          # against the reclaim stalls, it didn't stop them (verify timeouts
          # at 245K context still came) and GPU->host copies to paged memory
          # went through staging at 20-60MB/s -- a 4.6GB park took 230s.
          # The engine's stall watchdog (default 60s). Parking a conversation
          # with nothing to reuse copies 2-4.4GB into fresh RAM, which on ryzen
          # has taken 9-51s (and once 107s) -- slow, not stuck. 180s keeps the
          # watchdog for real hangs without killing the engine mid-park.
          env {
            name  = "STRATA_WATCHDOG_S"
            value = "180"
          }
          env {
            name = "API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.strata_ryzen.metadata.0.name
                key  = "API_KEY"
              }
            }
          }

          port {
            container_port = 8080
          }

          # Ready once the server listens. Not the image's HEALTHCHECK
          # (/v1/models must list a loaded model): after the engine exits the
          # server starts it again only on the next request, and that probe
          # took the pod out of the Service until then -- so none came, and
          # clients got 503 "no available server" until a request was sent
          # from inside the pod.
          readiness_probe {
            tcp_socket {
              port = 8080
            }
            period_seconds  = 15
            timeout_seconds = 8
          }

          security_context {
            capabilities {
              add = ["IPC_LOCK", "SYS_RESOURCE"]
            }
          }

          resources {
            requests = {
              cpu             = "16"
              memory          = "72Gi"
              "amd.com/r9700" = "1"
            }
            limits = {
              "amd.com/r9700" = "1"
            }
          }

          volume_mount {
            name       = "strata-models"
            mount_path = "/models"
            read_only  = true
          }
          volume_mount {
            name       = "strata-data"
            mount_path = "/data"
          }
          volume_mount {
            name       = "shm"
            mount_path = "/dev/shm"
          }
        }

        volume {
          name = "strata-models"
          host_path {
            path = local.strata_model_dir
            type = "DirectoryOrCreate"
          }
        }
        # Prepared pack, MTP draft layer, run settings and logs.
        volume {
          name = "strata-data"
          host_path {
            path = "/var/lib/rancher/strata/data"
            type = "DirectoryOrCreate"
          }
        }
        volume {
          name = "shm"
          empty_dir {
            medium     = "Memory"
            size_limit = "2Gi"
          }
        }
      }
    }
  }

  # `kubectl rollout restart` stamps this on the pod template. Without
  # ignoring it, the next apply removes it, and that template change restarts
  # strata again (an 87GiB model reload).
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],
    ]
  }
}

# For Prometheus's scrape of /metrics (monitoring/config/prometheus.yml).
output "strata_api_key" {
  value     = random_password.strata_api_key.result
  sensitive = true
}
