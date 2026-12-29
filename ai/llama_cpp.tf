# llama.cpp server on ryzen, replacing ollama-ryzen (scaled to 0 in
# ollama.tf). Serves Muse Glimmer 1.5. It can't share the R9700's VRAM with
# strata-ryzen (strata.tf, for flash-next), so only one of them runs: see
# ryzen_server. Uses the upstream ggml-org ROCm image on ryzen's Radeon AI
# PRO R9700 (32GB, gfx1201) -- the ROCm userspace ships in the image, so the
# host only needs the amdgpu kernel driver. The GPU is exposed as
# amd.com/r9700 by amd-device-plugin.
#
# ROCm vs Vulkan (server-vulkan), flash-next, 2.5k-token prompt, 256 gen:
#   vulkan  ~589 tok/s prompt, 24.8 tok/s gen, ~15s model load
#   rocm    ~595 tok/s prompt, 27.2 tok/s gen, ~79s model load
# Vulkan also pins CPU-resident weights as GTT (~47GB); ROCm doesn't.

locals {
  # Which server has ryzen's R9700: "strata" (strata.tf) or "llama-cpp" (this
  # file, serving llama_cpp_model). The other is scaled to 0. To switch, change
  # this and apply -target=module.ai -target=module.amd_device_plugin (which
  # taints ryzen for Strata); the incoming pod stays Pending until the
  # outgoing one is gone, because their memory requests don't fit together.
  ryzen_server = "llama-cpp"

  # Which model llama-cpp-ryzen serves. Flip llama_cpp_model and re-apply.
  #
  #   flash-next     Qwen3.8-Flash-Next UD-Q3_K_XL (~90GB, ~4B active, hybrid
  #                  attention). Hardware-matched: tiny active expert set.
  #                  Quant-size swept on the R9700 against a near-full
  #                  262144-ctx correctness probe (a fact buried early in a
  #                  ~240k-token document, asked for back at the end), not
  #                  just a short-prompt throughput check:
  #                    UD-Q2_K_XL (~79GB): passes, 24.8 tok/s -- previously
  #                      the deployed quant, now one notch below best verified.
  #                    UD-Q3_K_XL (~90GB): passes, 22.4 tok/s -- picked: the
  #                      largest quant that passes, for ~10% less speed.
  #                    UD-Q4_K_XL (~111GB): FAILS the near-full-context probe
  #                      (immediate empty response, reproduced twice) despite
  #                      being higher-precision and despite using the same
  #                      q8_0 KV cache that works at Q2/Q3. Cause not
  #                      understood (quant-specific vs. the specific
  #                      --n-cpu-moe split tried) -- do not use until this is
  #                      explained.
  #                    UD-Q5_K_XL (~158GB) and up: hard ceiling, not a tuning
  #                      problem. Crash-loops (SIGKILL/137, kernel OOM) a few
  #                      minutes into loading on every offload split tried,
  #                      including an all-CPU fallback. Ryzen has 93GB RAM;
  #                      this quant's CPU-resident portion alone exceeds that
  #                      regardless of how much the R9700's 32GB VRAM holds.
  #                  Good general/agentic model, but massively overkill (and
  #                  too slow, ~20-25 tok/s, single stream only) for
  #                  high-volume short-text classification.
  #
  #   qwen3-235b     Qwen3-235B-A22B Q4_K_M (~142GB, 22B active). TRIED IT:
  #                  cold-cache measured 0.46 tok/s prompt / 0.59 tok/s gen
  #                  -- far worse than hoped, confirms it doesn't fit this
  #                  box. Model files removed from ryzen; re-downloading
  #                  needed if revisited.
  #
  #   qwen3-4b       Qwen3-4B-Instruct-2507 Q8_0 (~4.3GB). Non-thinking
  #                  instruct variant (no <think> overhead) -- entirely fits
  #                  in the 3070's 8GB VRAM alongside KV cache, so it runs
  #                  fully GPU-resident with room for --parallel batching.
  #                  Picked as the classification model: best accuracy/speed
  #                  balance of the small Qwen3 sizes for a short-message,
  #                  fixed-label-set categorization task.
  #
  #   qwen3-1.7b     Qwen3-1.7B Q8_0 (~1.9GB). Fallback if qwen3-4b's
  #                  throughput isn't enough for the 100k+/day volume --
  #                  roughly 2-3x the tok/s of qwen3-4b with a real but
  #                  smaller accuracy hit on nuanced category boundaries.
  #
  #   qwen3-0.6b     Qwen3-0.6B Q8_0 (~0.6GB). Max-throughput fallback;
  #                  only worth it if even qwen3-1.7b can't keep up, and
  #                  needs the most careful prompt/few-shot tuning to stay
  #                  "accurate enough".
  #
  #   muse-glimmer-1.5  Meta's Muse Glimmer 1.5, 30B dense, its own
  #                  quantization-aware-trained INT4 file (15.7GB) plus the
  #                  1.9GB DFlash2 draft model. All in VRAM. Picked over
  #                  Strata's flash-next on 2026-12-19: three runs each of
  #                  evals/crashkv in smelt scored 100/100/100 in 17-22 min
  #                  (flash-next: 93/100/100 in 41-50), at the same ~59
  #                  tok/s but with half the tokens. Reads prompts 2-3x
  #                  slower. Reads images and video too (--mmproj).
  llama_cpp_model = "muse-glimmer-1.5"

  llama_cpp_models = {
    flash-next = {
      hf_path = "unsloth/Qwen3.8-Flash-Next-GGUF/resolve/main/UD-Q3_K_XL"
      files   = [for i in range(1, 4) : "Qwen3.8-Flash-Next-UD-Q3_K_XL-0000${i}-of-00003.gguf"]
    }
    "muse-glimmer-1.5" = {
      hf_path = "meta-models/Muse-Glimmer-1.5-30B-GGUF/resolve/916bf4e6737f6e99751310a7d4c569f21da516aa"
      files = [
        "Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf",
        "dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf",
        "mmproj-Muse-Glimmer-1.5-30B-INT4.gguf",
      ]
      # Checked after a download; optional for the other models.
      sha256 = {
        "Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf"        = "ded20b3bb3e98b9872a53e6e4c59b4b2e4c77d793c9559ac5c534d415addeb91"
        "dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf" = "f60ab6dee1087d830cea161e8b9aa0190fe4e1dd857a78caa892aa2664f461d2"
        "mmproj-Muse-Glimmer-1.5-30B-INT4.gguf"      = "7b7ccaf0d05732d42c6c41add16616086cffdf426c7c55b9460db82429da2827"
      }
      # Swept 2026-12-19 on the R9700 (evals/crashkv/harness/sweep.py).
      #
      # Context: only 13 of the 52 layers keep all of it, so 1M tokens of
      # q8_0 K/V fit, at 26.4 of 32GB. Facts buried in a prompt were all found
      # at 250K, 511K and 743K tokens. Reading is what limits it (tok/s):
      #   945 at 88K, 675 over a fresh 250K (6 min), 366 from there to 511K
      #   (18 min in all), 254 on to 743K. Decode hardly changes (33-40).
      # Slots, each with its own 30K context, tok/s each / together:
      #   1: 47 / 47    2: 34 / 66    3: 24 / 68
      # Three slots add little speed over two, but let a third workload run
      # instead of queueing. Each may grow to 512K; the three share the 1M
      # pool, so they can't all be that long at once.
      parallel = 3
      # All in VRAM, so the rest of ryzen is open to other pods.
      #
      # CPU: it only uses 2 cores, but one thread has to run all the time, and
      # on this kernel a request acts as a share of every core rather than as
      # whole cores. Tok/s thinking / writing code, with a pod spinning on all
      # 32 threads (the CPU idle: 54 / 83):
      #   4 cores: 6-12 / 10-27    12: 38 / 85    20: 38 / 70    24: 47 / 63
      # Other pods still get to use whatever it leaves idle. 12 cores keeps
      # most of the speed above when ryzen is busy and leaves 20 for others.
      #
      # Memory: about 5Gi without the prompt cache, plus --cache-ram once it
      # fills, plus room for images and context checkpoints: it peaked at
      # 40.6Gi with a 32GiB cache. The rest of ryzen used 10Gi typically and
      # 18Gi at p99.9 (4 days to 2026-12-29), not counting smelt sandboxes,
      # which amd-device-plugin/main.tf steers to other nodes.
      requests = { cpu = "12", memory = "74Gi" }
      ctx_size = 1048576
      args = [
        "--n-gpu-layers", "99",
        "--kv-unified",
        "--kv-unified-per-slot", "524288",
        # Conversations that lose their slot wait in RAM rather than being
        # read again. The default 8GiB holds few long ones; 32GiB kept an
        # idle one for about two hours.
        "--cache-ram", "65536",
        # Those that RAM drops go to ryzen's NVMe, up to 100GiB (about 27, at
        # 3.7GiB each), and survive a restart. Experimental in llama.cpp;
        # other requests wait while one is written or read. To see whether it
        # pays off: the llamacpp:prompt_cache_disk_* metrics.
        "--cache-disk", "/prompt-cache",
        "--cache-disk-max-size", "102400",
        # Not a bigger --ubatch-size: 1024 to 4096 read prompts within 3% of
        # the default 512, for up to 3.8GB more VRAM.
        #
        # Drafting, tok/s thinking / writing code (runs vary by ~7%):
        #   off 32 / 32    n-max 3: 48 / 65    7: 48 / 83    15: 48 / 111
        #   15, probabilistic: 52 / 108
        "--model-draft", "/models/dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf",
        "--spec-type", "draft-dflash2",
        "--spec-draft-n-max", "15",
        "--spec-draft-sampling", "probabilistic",
        "--spec-draft-ngl", "99",
        # Images and video: the vision encoder and projector (1.66GB), on the
        # GPU. Up to 4,096 tokens of context per image.
        "--mmproj", "/models/mmproj-Muse-Glimmer-1.5-30B-INT4.gguf",
        # Meta's sampling defaults, for clients that send none. It gives no
        # min-p; llama.cpp's own default isn't 0.
        "--temp", "1.0",
        "--top-p", "0.95",
        "--top-k", "64",
        "--min-p", "0",
        # Reasoning effort is left at the chat template's default, xhigh. A
        # request can send reasoning_effort: low, medium, high or xhigh.
      ]
    }
    qwen3-235b = {
      hf_path = "unsloth/Qwen3-235B-A22B-GGUF/resolve/main/Q4_K_M"
      files   = [for i in range(1, 4) : "Qwen3-235B-A22B-Q4_K_M-0000${i}-of-00003.gguf"]
    }
    qwen3-4b = {
      hf_path = "unsloth/Qwen3-4B-Instruct-2507-GGUF/resolve/main"
      files   = ["Qwen3-4B-Instruct-2507-Q8_0.gguf"]
    }
    "qwen3-1.7b" = {
      hf_path = "unsloth/Qwen3-1.7B-GGUF/resolve/main"
      files   = ["Qwen3-1.7B-Q8_0.gguf"]
    }
    "qwen3-0.6b" = {
      hf_path = "unsloth/Qwen3-0.6B-GGUF/resolve/main"
      files   = ["Qwen3-0.6B-Q8_0.gguf"]
    }
  }

  llama_cpp_m       = local.llama_cpp_models[local.llama_cpp_model]
  llama_cpp_model_0 = local.llama_cpp_m.files[0]
  # Small single-file classification models fit entirely in VRAM, so batch
  # requests via continuous batching instead of the single-stream setup
  # flash-next needed. Ignored (harmlessly) if flash-next/qwen3-235b are
  # selected, though those don't fit VRAM well enough to benefit anyway.
  llama_cpp_parallel = contains(["qwen3-4b", "qwen3-1.7b", "qwen3-0.6b"], local.llama_cpp_model) ? 32 : try(local.llama_cpp_m.parallel, 1)
  llama_cpp_ctx_size = contains(["qwen3-4b", "qwen3-1.7b", "qwen3-0.6b"], local.llama_cpp_model) ? 32768 : try(local.llama_cpp_m.ctx_size, 262144)

  # The default is for models that run partly on the CPU.
  llama_cpp_requests = try(local.llama_cpp_m.requests, { cpu = "12", memory = "64Gi" })

  # smelt's llama.cpp provider has this exact alias registered as its
  # model (see smelt's /providers page) -- keep it stable across a model
  # swap within flash-next's own quant ladder so smelt's existing
  # conversations/provider config don't need re-pointing. Any other
  # llama_cpp_model keeps its own name as the alias.
  llama_cpp_alias = local.llama_cpp_model == "flash-next" ? "overnight-model" : local.llama_cpp_model

  # flash-next-specific GPU/CPU split, swept on the R9700: manually fixing
  # it beats llama.cpp's own device-fit heuristic (common_fit_params) here,
  # unlike on the old 3070 where manual pinning consistently OOM'd (see the
  # init_container comment below) -- the heuristic packs VRAM right up to
  # its limit (~97%), which measurably cost decode speed (14-19 tok/s)
  # versus a deliberately roomier split (--n-cpu-moe 30, ~80-95% VRAM
  # depending on quant, ~22-25 tok/s).
  #
  # Then --moe-cache-mib (0.7.0): a VRAM cache of the hot experts of the
  # CPU-resident layers. Moving more layers' experts to the CPU and giving
  # the freed VRAM to the cache beats keeping whole layers on the GPU
  # (UD-Q3_K_XL, real-text prompts, pp / tg tok/s):
  #   --n-cpu-moe 30, no cache   4k 489 / 20.5   34k 492 / 19.3   231k 316 / 8.9
  #   --n-cpu-moe 34, 4096 MiB   4k 478 / 27.7
  #   --n-cpu-moe 40, 10500 MiB  4k 449 / 29.4   34k 398 / 25.8   231k 286 / 12.5
  #   --n-cpu-moe 48, 18000 MiB  4k ~445 / 29.8 steady, but a cold first
  #                              request and only ~14GB of host RAM left
  # The cache is allocated before the ~1.8GB compute buffer, so leave that
  # much VRAM spare: 34/6000 and 40/13000 OOM'd at load. Not generalized to
  # other large MoEs in the map above (qwen3-235b doesn't fit this box at
  # all regardless; nothing else here is a comparable size) -- re-sweep
  # before reusing these values for a different model.
  llama_cpp_offload_args = local.llama_cpp_model == "flash-next" ? ["--n-gpu-layers", "99", "--n-cpu-moe", "40", "--moe-cache-mib", "10500"] : try(local.llama_cpp_m.args, [])
}

resource "kubernetes_ingress_v1" "llama_cpp_ryzen" {
  metadata {
    name      = "llama-cpp-ryzen"
    namespace = kubernetes_namespace.namespace.metadata.0.name
  }

  spec {
    rule {
      host = "llama-cpp-ryzen.${var.domain}"
      http {
        path {
          backend {
            service {
              name = kubernetes_service_v1.llama_cpp_ryzen.metadata.0.name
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

resource "kubernetes_ingress_v1" "llama_cpp_ryzen_tls" {
  metadata {
    name      = "llama-cpp-ryzen-tls"
    namespace = kubernetes_namespace.namespace.metadata.0.name
    annotations = {
      "traefik.ingress.kubernetes.io/router.middlewares" = "cert-manager-redirect-https@kubernetescrd,cert-manager-hsts-headers@kubernetescrd"
    }
  }

  spec {
    rule {
      host = "llama-cpp-ryzen.${var.tls_domain}"
      http {
        path {
          backend {
            service {
              name = kubernetes_service_v1.llama_cpp_ryzen.metadata.0.name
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

resource "kubernetes_service_v1" "llama_cpp_ryzen" {
  metadata {
    name      = "llama-cpp-ryzen"
    namespace = kubernetes_namespace.namespace.metadata.0.name
  }
  spec {
    selector = {
      name = "llama-cpp-ryzen"
    }
    port {
      port        = 8080
      target_port = 8080
    }
  }
}

resource "kubernetes_deployment_v1" "llama_cpp_ryzen" {
  wait_for_rollout = false
  metadata {
    name      = "llama-cpp-ryzen"
    namespace = kubernetes_namespace.namespace.metadata.0.name
  }
  spec {
    replicas = local.ryzen_server == "llama-cpp" ? 1 : 0
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        name = "llama-cpp-ryzen"
      }
    }

    template {
      metadata {
        # llm_engine and llm_model put a server on the "LLM servers" Grafana
        # dashboard, which finds servers by them and names none itself
        # (monitoring/dashboards/gen_llm.py). Any new one needs both, and the
        # annotations below so Prometheus scrapes it.
        labels = {
          name       = "llama-cpp-ryzen"
          llm_engine = "llama.cpp"
          llm_model  = local.llama_cpp_alias
        }
        annotations = {
          prometheus_io_scrape = "true"
          prometheus_io_port   = "8080"
        }
      }
      spec {
        # On shutdown the RAM prompt cache is written to disk (--cache-disk),
        # which can be 64GiB. Killed before that, it's lost.
        termination_grace_period_seconds = 300

        node_selector = {
          "amd.com/gpu.type"       = "r9700"
          "kubernetes.io/hostname" = "ryzen"
        }

        # ryzen is tainted dedicated=strata while Strata runs
        # (amd-device-plugin/main.tf).
        toleration {
          key      = "dedicated"
          operator = "Equal"
          value    = "strata"
          effect   = "NoSchedule"
        }

        # On the pre-R9700 3070 (8GB VRAM), manually pinning layers/experts
        # to GPU/CPU (--n-gpu-layers/--cpu-moe/--override-tensor) consistently
        # OOM'd for the big MoEs here -- llama.cpp's own device-fit heuristic
        # (common_fit_params) was the only thing that got them to fit at all.
        # On the R9700 (32GB), that's flipped for flash-next: the heuristic
        # packs VRAM right up to ~97%, which measurably cost decode speed
        # versus a deliberately roomier manual split -- see
        # llama_cpp_offload_args above. Still relying on the heuristic (no
        # offload args) for the small qwen3-4b/1.7b/0.6b classification
        # models, where it's moot anyway: they fit entirely in VRAM either
        # way, so the heuristic just places 100% of layers on GPU.
        init_container {
          name  = "init-model"
          image = "curlimages/curl:8.11.1"
          # A single-stream curl against HF's CDN was observed stalling on
          # large files (Qwen3-235B download: ~0.75MB/s sustained despite a
          # fresh connection hitting 34MB/s in isolation -- looks like the
          # CDN throttles/resets long-lived single connections). aria2c with
          # multiple parallel range requests routes around that.
          command = ["sh", "-c", <<-EOT
            set -e
            # The cache files hold the prompts, and are created world-readable.
            chmod 700 /prompt-cache
            apk add --no-cache aria2 >/dev/null
            for f in ${join(" ", local.llama_cpp_m.files)}; do
              test -f /models/$f && continue
              echo "downloading $f"
              aria2c -x8 -s8 -k1M -c --max-tries=20 --retry-wait=10 \
                --file-allocation=none --summary-interval=30 \
                -d /models -o "$f.part" \
                "https://huggingface.co/${local.llama_cpp_m.hf_path}/$f"
              case "$f" in
              %{for f, h in try(local.llama_cpp_m.sha256, {})~}
              "${f}") echo "${h}  /models/$f.part" | sha256sum -c ;;
              %{endfor~}
              *) ;;
              esac
              mv "/models/$f.part" "/models/$f"
            done
          EOT
          ]
          security_context {
            run_as_user = 0
          }
          volume_mount {
            name       = "llama-cpp-models"
            mount_path = "/models"
          }
          volume_mount {
            name       = "prompt-cache"
            mount_path = "/prompt-cache"
          }
        }

        container {
          name = "llama-cpp"
          # server-rocm as of 2026-12-19 (build 13499, commit 79513e8f), pinned
          # so an eval's runs all use one build. Has draft-dflash2.
          image = "ghcr.io/ggml-org/llama.cpp@sha256:34c9379f029047be76ce61ec95fc56656b46cf297564587904715d05dc5ad2b0"

          args = concat([
            "-m", "/models/${local.llama_cpp_model_0}",
            "--alias", local.llama_cpp_alias,
            "--host", "0.0.0.0",
            "--port", "8080",

            "--ctx-size", tostring(local.llama_cpp_ctx_size),
            "--cache-type-k", "q8_0",
            "--cache-type-v", "q8_0",
            "--parallel", tostring(local.llama_cpp_parallel),

            "--load-mode", "none",
            "--cont-batching",
            "--jinja",
            "--metrics",
          ], local.llama_cpp_offload_args)

          port {
            container_port = 8080
          }

          resources {
            requests = {
              cpu             = local.llama_cpp_requests.cpu
              memory          = local.llama_cpp_requests.memory
              "amd.com/r9700" = "1"
            }
            limits = {
              "amd.com/r9700" = "1"
            }
          }

          volume_mount {
            name       = "llama-cpp-models"
            mount_path = "/models"
          }
          volume_mount {
            name       = "prompt-cache"
            mount_path = "/prompt-cache"
          }
        }

        volume {
          name = "prompt-cache"
          host_path {
            path = "/var/lib/rancher/llama-cpp/prompt-cache"
            type = "DirectoryOrCreate"
          }
        }

        volume {
          name = "llama-cpp-models"
          host_path {
            path = "/var/lib/rancher/llama-cpp/models"
            type = "DirectoryOrCreate"
          }
        }
      }
    }
  }
}

output "ryzen_server" {
  value = local.ryzen_server
}
