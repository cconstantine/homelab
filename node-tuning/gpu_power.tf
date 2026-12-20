# GPU power caps, so ryzen and homelab working at once stay inside the UPS
# (an APC Back-UPS RS 1350MS, 810 W, shared by the cluster). Its overload
# alarm went off on 2026-12-04 with both GPUs busy: the cluster idles at
# ~340 W (40-49%), ryzen's R9700 under inference takes it to 71-84% and
# homelab's 3070 to 56-61%.
#
# Measured that night (one request at a time):
#   R9700, Strata GGUF engine, Qwen4 UD-Q4_K_XL
#     300 W (default)   115.3 tok/s, prompts 5,417-5,647 tok/s, draws 239-268 W
#     210 W (minimum)   111.4 tok/s, prompts 5,057-5,145 tok/s, draws 200-208 W
#   3070, llama-cpp-homelab (ai/llama_cpp_homelab.tf)
#     270 W down to 130 W: no change (32-35 tok/s, ~350 tok/s prompts); it
#     drew 90-117 W, bound by homelab's CPU and RAM, not the GPU. 150 W
#     leaves room for a Jellyfin transcode on top without stacking more.
#
# The R9700 is back at its 300 W default since 2026-12-20, because homelab's
# LLM server is off (replicas in ai/llama_cpp_homelab.tf). Put it back to 210
# before turning that on again.
#
# Each pod sets the cap, then sets it again every 5 minutes: a GPU reset or
# driver reload puts the default back.
locals {
  r9700_power_cap_w = 300
  rtx_power_cap_w   = 150
}

resource "kubernetes_daemon_set_v1" "gpu_power_cap_amd" {
  metadata {
    name      = "gpu-power-cap-amd"
    namespace = "kube-system"
  }
  wait_for_rollout = false

  spec {
    selector {
      match_labels = {
        name = "gpu-power-cap-amd"
      }
    }

    template {
      metadata {
        labels = {
          name = "gpu-power-cap-amd"
        }
      }

      spec {
        node_selector = {
          "amd.com/gpu.present" = "true"
        }
        priority_class_name = "system-node-critical"
        toleration {
          operator = "Exists"
        }

        container {
          name  = "cap"
          image = "busybox:1.37.0"
          # Every Radeon AI PRO R9700 (PCI 1002:7551); ryzen's integrated
          # Radeon 610M is left alone.
          command = ["sh", "-c", <<-EOT
            want=$((${local.r9700_power_cap_w} * 1000000))
            while true; do
              for d in /sys/bus/pci/devices/*; do
                [ "$(cat $d/vendor 2>/dev/null)" = 0x1002 ] && [ "$(cat $d/device 2>/dev/null)" = 0x7551 ] || continue
                for f in $d/hwmon/hwmon*/power1_cap; do
                  [ -f "$f" ] || continue
                  cur=$(cat "$f")
                  if [ "$cur" != "$want" ]; then
                    echo "$want" > "$f" && echo "$(date) $${d##*/}: power cap $((cur / 1000000)) W -> $(( $(cat "$f") / 1000000 )) W"
                  fi
                done
              done
              sleep 300
            done
          EOT
          ]

          security_context {
            privileged = true
          }
          resources {
            requests = {
              cpu    = "1m"
              memory = "8Mi"
            }
            limits = {
              memory = "16Mi"
            }
          }
        }
      }
    }
  }
}

resource "kubernetes_daemon_set_v1" "gpu_power_cap_nvidia" {
  metadata {
    name      = "gpu-power-cap-nvidia"
    namespace = "kube-system"
  }
  wait_for_rollout = false

  spec {
    selector {
      match_labels = {
        name = "gpu-power-cap-nvidia"
      }
    }

    template {
      metadata {
        labels = {
          name = "gpu-power-cap-nvidia"
        }
      }

      spec {
        node_selector = {
          "nvidia.com/gpu.type" = "discrete"
        }
        runtime_class_name  = "nvidia"
        priority_class_name = "system-node-critical"
        toleration {
          operator = "Exists"
        }

        container {
          name  = "cap"
          image = "ubuntu:24.04"
          command = ["sh", "-c", <<-EOT
            while true; do
              cur=$(nvidia-smi --query-gpu=power.limit --format=csv,noheader,nounits | head -1)
              case "$cur" in
                ${local.rtx_power_cap_w}.00) ;;
                *) nvidia-smi -pl ${local.rtx_power_cap_w} | tail -1; echo "$(date) power cap was $cur W" ;;
              esac
              sleep 300
            done
          EOT
          ]

          # nvidia-smi comes from the runtime; no device-plugin slot is
          # taken. Privileged, as gpu-exporter-discrete is, so a systemd
          # reload on the host can't revoke its device access, and because
          # setting the limit needs root on the device.
          env {
            name  = "NVIDIA_VISIBLE_DEVICES"
            value = "all"
          }
          env {
            name  = "NVIDIA_DRIVER_CAPABILITIES"
            value = "utility"
          }
          security_context {
            privileged = true
          }
          resources {
            requests = {
              cpu    = "1m"
              memory = "32Mi"
            }
            limits = {
              # nvidia-smi was OOM-killed at 64Mi.
              memory = "256Mi"
            }
          }
        }
      }
    }
  }
}
