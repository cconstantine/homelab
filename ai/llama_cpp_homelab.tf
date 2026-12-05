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
  llama_cpp_homelab_args = [
    "-m", "/models/Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf",
    "--alias", "qwen4-35b-a3b",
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
    replicas = 1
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
        labels = {
          name = "llama-cpp-homelab"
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
            B=https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/85a51187d937d87d799be9a10fa30732ee31432c/UD-IQ4_XS
            get() {
              [ -f "$1" ] && return 0
              echo "downloading $1"
              aria2c -x8 -s8 -k1M -c --max-tries=20 --retry-wait=10 \
                --file-allocation=none --summary-interval=30 \
                --console-log-level=warn -o "$1.part" "$B/$1"
              echo "$2  $1.part" | sha256sum -c
              mv "$1.part" "$1"
            }
            get Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf 513d029c8c267ee07c9d6742dd9958629bb73d4046604524ce3a6734b813120c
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
          # server-cuda12 as of 2026-12-04 (build 12977, commit 1579b0254).
          image   = "ghcr.io/ggml-org/llama.cpp@sha256:e401af28fa80f68225d6190cec7e7d4c2743bb14cbfa0ec201a36abf12a4a620"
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
