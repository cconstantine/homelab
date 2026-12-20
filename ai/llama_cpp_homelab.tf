# Qwen4-35B-A3B on homelab's RTX 3070 (8GB), beside Frigate and Jellyfin,
# for smelt seats that don't need the big model on ryzen: a smelt persona
# pinned to this provider runs here. Upstream llama.cpp, CUDA 12 build.
#
# Unsloth's UD-IQ4_XS: same top token as the BF16 original 97.1% (Strata's
# qwen4_family.py; UD-Q4_K_XL 97.7%, but 4GB more to page through here).
# Only the dense part, the K/V and a cache of the hottest experts live in
# VRAM; the experts are read from RAM (mmap, page cache) and the 11.5GB
# n-gram table from the disk on demand.
#
# Measured 2026-12-04 (one request at a time, 700-token replies):
#   automatic placement (--fit), 64K    22 tok/s, 270-340 tok/s prompt,
#                                       14 tok/s at 12.6K
#   64K, 1.5GB cache, 2048 batches      39 tok/s, 618 tok/s prompt
#   these settings (128K)               35 tok/s, 355 tok/s prompt,
#                                       31 at 15K, 25 at 94K
# Prompts read slowly: 15K tokens in ~42s, 94K (the fact buried in it found)
# in ~4.5 minutes. Fine for short work and the occasional long read, not for
# long agent histories. Leaves ~1.35-1.5GB of the 3070 free. At 64K a 4K HDR
# transcode beside it ran at 6.8x real time with decode unchanged; Frigate's
# detections go from ~5 to ~8-9 ms with nothing skipped.

locals {
  llama_cpp_homelab_alias = "qwen4-35b-a3b"
  llama_cpp_homelab_args = [
    "-m", "/models/Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf",
    "--alias", local.llama_cpp_homelab_alias,
    "--host", "0.0.0.0",
    "--port", "8080",
    # 128K. Against 64K it costs ~1.4GB of VRAM (K/V and larger work
    # buffers), paid for with the batch and expert-cache cuts below.
    "-c", "131072",
    "-np", "1",
    "-ctk", "q8_0",
    "-ctv", "q8_0",
    # Every layer on the GPU but all the experts in RAM, with a VRAM cache
    # of the ones in use, and the CPU computing 90% of the misses rather
    # than uploading them (at 64K, 1.5GB cache: 39 tok/s, against 37 at 80%
    # and 29 with no CPU share). The cache was 1.5GB at 64K.
    # --fit off: its own placement is the 22 tok/s row above.
    "-fit", "off",
    "-ngl", "99",
    "--cpu-moe",
    "--moe-cache-mib", "800",
    "--moe-cache-cpu-share", "0.9",
    # 1024-token batches: 2048 read prompts at 618 tok/s against ~360, but
    # at 128K their buffers took ~550MB more than the card can spare.
    "-ub", "1024",
    "-b", "2048",
    # homelab's Ryzen 7 2700X has 8 cores, shared with everything else here.
    "-t", "8",
    # Not MTP (--spec-type draft-mtp, the layer built into these files).
    # Measured 2026-12-15 on build 13326, idle node, tok/s code / prose /
    # after a 23K prompt, prompt reading:
    #   off                       35.5 / 34.3 / 30.2, 442
    #   --spec-draft-n-max 1      37.9 / 31.5 / 30.9, 415
    #   --spec-draft-n-max 2      39.5 / 29.9 / 29.1, 417
    # Each verify step needs the experts of every drafted token, read from
    # RAM over PCIe 3, so prose (lower acceptance, ~50%) loses what code
    # gains. VRAM was not the limit: +128MiB at depth 2.
    "--jinja",
    "--metrics",
  ]
}

resource "kubernetes_service_v1" "llama_cpp_homelab" {
  metadata {
    name      = "llama-cpp-homelab"
    namespace = kubernetes_namespace.namespace.metadata.0.name
  }
  spec {
    selector = {
      name = "llama-cpp-homelab"
    }
    port {
      port        = 8080
      target_port = 8080
    }
  }
}

resource "kubernetes_ingress_v1" "llama_cpp_homelab" {
  metadata {
    name      = "llama-cpp-homelab"
    namespace = kubernetes_namespace.namespace.metadata.0.name
  }
  spec {
    rule {
      host = "llama-cpp-homelab.${var.domain}"
      http {
        path {
          backend {
            service {
              name = kubernetes_service_v1.llama_cpp_homelab.metadata.0.name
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

resource "kubernetes_deployment_v1" "llama_cpp_homelab" {
  wait_for_rollout = false
  metadata {
    name      = "llama-cpp-homelab"
    namespace = kubernetes_namespace.namespace.metadata.0.name
  }
  spec {
    # Off since 2026-12-19; 1 turns it back on.
    replicas = 0
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        name = "llama-cpp-homelab"
      }
    }

    template {
      metadata {
        # For the "LLM servers" Grafana dashboard; see llama_cpp.tf.
        labels = {
          name       = "llama-cpp-homelab"
          llm_engine = "llama.cpp"
          llm_model  = local.llama_cpp_homelab_alias
        }
        annotations = {
          prometheus_io_scrape = "true"
          prometheus_io_port   = "8080"
        }
      }
      spec {
        node_selector = {
          "nvidia.com/gpu.type"    = "discrete"
          "kubernetes.io/hostname" = "homelab"
        }
        runtime_class_name = "nvidia"

        init_container {
          name  = "init-model"
          image = "curlimages/curl:8.11.1"
          command = ["sh", "-c", <<-EOT
            set -e
            apk add --no-cache aria2 coreutils >/dev/null
            cd /models
            # 3260a77d (2026-12-09): shard 1 carries Qwen's Dec 7 MTP layer;
            # shard 2 (the n-gram table) is unchanged since 85a51187.
            B=https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/3260a77d6f04ad2a5b227b1915b6a1d148140fad/UD-IQ4_XS
            # A file is kept only if it has the pinned hash: checked once and
            # recorded in <file>.sha256, so a new pin replaces the old file.
            get() {
              [ -f "$1" ] && [ "$(cat "$1.sha256" 2>/dev/null)" = "$2" ] && return 0
              if [ -f "$1" ]; then
                echo "checking $1"
                if echo "$2  $1" | sha256sum -c; then
                  echo "$2" > "$1.sha256"
                  return 0
                fi
                rm -f "$1" "$1.sha256"
              fi
              echo "downloading $1"
              aria2c -x8 -s8 -k1M -c --max-tries=20 --retry-wait=10 \
                --file-allocation=none --summary-interval=30 \
                --console-log-level=warn -o "$1.part" "$B/$1"
              echo "$2  $1.part" | sha256sum -c
              mv "$1.part" "$1"
              echo "$2" > "$1.sha256"
            }
            get Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf 9ac1d6d207656af457571f7acd06896f0af1a71c40cd14ea1c99d2c1d2bd1832
            get Qwen4-35B-A3B-UD-IQ4_XS-00002-of-00002.gguf 419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4
          EOT
          ]
          security_context {
            run_as_user = 0
          }
          volume_mount {
            name       = "models"
            mount_path = "/models"
          }
        }

        container {
          name = "llama-cpp"
          # server-cuda12 as of 2026-12-15 (build 13326, commit 0da2b846):
          # has the qwen4exp MTP fix (#33778), not yet #34202 (the draft
          # context sharing the target's compute buffers, ~650MiB less VRAM).
          image   = "ghcr.io/ggml-org/llama.cpp@sha256:975f38f9d9eebbd53c0c0eeb76f9c1589683ac2bc659173836c79fcd0c5b0f10"
          command = ["/app/llama-server"]
          args    = local.llama_cpp_homelab_args

          # homelab's driver is 560.35 (CUDA 12.6); the image is built
          # against 12.8. CUDA 12 minor versions are compatible, but:
          #  - the nvidia hook refuses to start it unless told not to check;
          #  - the image's own 12.8 libcuda (cuda/compat) then wins the
          #    library search and fails with "forward compatibility was
          #    attempted on non supported HW", so the host's goes first.
          env {
            name  = "NVIDIA_DISABLE_REQUIRE"
            value = "1"
          }
          env {
            name  = "LD_LIBRARY_PATH"
            value = "/usr/lib/x86_64-linux-gnu"
          }
          env {
            name  = "NVIDIA_DRIVER_CAPABILITIES"
            value = "compute,utility"
          }

          port {
            container_port = 8080
          }

          readiness_probe {
            http_get {
              path = "/health"
              port = 8080
            }
            period_seconds  = 10
            timeout_seconds = 5
          }

          resources {
            requests = {
              cpu              = "2"
              memory           = "8Gi"
              "nvidia.com/gpu" = "1"
            }
            limits = {
              # Most of it is the mmapped experts in page cache, which the
              # kernel reclaims under pressure rather than killing the pod.
              memory           = "34Gi"
              "nvidia.com/gpu" = "1"
            }
          }

          volume_mount {
            name       = "models"
            mount_path = "/models"
            read_only  = true
          }
        }

        volume {
          name = "models"
          host_path {
            path = "/var/lib/rancher/llama-cpp/qwen4"
            type = "DirectoryOrCreate"
          }
        }
      }
    }
  }
}
