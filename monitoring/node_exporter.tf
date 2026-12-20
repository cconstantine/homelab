resource "kubernetes_daemonset" "node_exporter" {
  metadata {
    name      = "node-exporter"
    namespace = kubernetes_namespace.monitoring.metadata.0.name

  }
  wait_for_rollout = false
  spec {
    selector {
      match_labels = {
        name = "node-exporter"
      }
    }
    template {
      metadata {
        labels = {
          name = "node-exporter"
        }
        annotations = {
          prometheus_io_scrape = true
        }
      }
      spec {
        host_network = true
        host_pid     = true

        # Runs on every node, including ryzen (tainted dedicated=strata
        # while Strata runs there).
        toleration {
          key      = "dedicated"
          operator = "Equal"
          value    = "strata"
          effect   = "NoSchedule"
        }
        container {
          name = "node-exporter"

          resources {
            requests = {
              # It uses far less, but has to answer within Prometheus's 10 s
              # on a full node. With every thread of ryzen busy (2026-12-19),
              # scrapes succeeded 0/5 at 10m and 100m, 3/5 at 250m, 5/5 at 500m.
              cpu    = "500m"
              memory = "48Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
          image = "prom/node-exporter:v1.8.2"
          port {
            container_port = 9100
            protocol       = "TCP"
          }

          args = [
            "--path.sysfs=/host/sys",
            "--path.rootfs=/host/root",
            "--collector.filesystem.mount-points-exclude=^/(dev|proc|sys|var/lib/docker/.+|var/lib/kubelet/.+)($|/)",
            # "--collector.filesystem.ignored-mount-points=^/(dev|proc|sys|var/lib/docker/.+|var/lib/kubelet/pods/.+)($|/)",
            "--collector.netclass.ignored-devices=^(veth.*)$",
            "--no-collector.thermal_zone",
            # amdgpu busy % and VRAM/GTT usage (ryzen's R9700). Temp/power
            # come from the default-on hwmon collector.
            "--collector.drm",
            # NIC flow-control (PAUSE/XON/XOFF) counters, for the ~10 s LAN
            # stalls (smelt SME-1087, SME-1082). No NET_ADMIN needed: the
            # ethtool get ioctls work unprivileged (checked SME-1136).
            "--collector.ethtool",
            "--collector.ethtool.metrics-include=.*(pause|xoff|xon).*",
          ]
          volume_mount {
            name              = "sys"
            mount_path        = "/host/sys"
            mount_propagation = "HostToContainer"
            read_only         = true
          }

          volume_mount {
            name              = "root"
            mount_path        = "/host/root"
            mount_propagation = "HostToContainer"
            read_only         = true
          }
        }
        volume {
          name = "sys"
          host_path {
            path = "/sys"
          }
        }
        volume {
          name = "root"
          host_path {
            path = "/"
          }
        }
      }
    }
  }
}
