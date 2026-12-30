# Loki: log storage. Alloy (alloy.tf) ships pod logs here; Grafana reads it on
# 3100 via the provisioned data source (config/grafana-datasources.yaml).
resource "kubernetes_config_map" "loki" {
  metadata {
    name      = "loki-${sha1(file("${path.module}/config/loki.yaml"))}"
    namespace = kubernetes_namespace.monitoring.metadata.0.name
  }

  data = {
    "loki.yaml" = file("${path.module}/config/loki.yaml")
  }
}

resource "kubernetes_service_account" "loki" {
  metadata {
    name      = "loki-service-account"
    namespace = kubernetes_namespace.monitoring.metadata.0.name
  }
}

# The loki-rules-sidecar container (below) reads log-rule ConfigMaps from
# smelt-park through the API -- a ConfigMap must be in the pod's own namespace
# to be mounted, and smelt-park's are not -- so the loki service account needs
# get/list/watch on configmaps there (SME-905, the same grant as prometheus.tf's
# prometheus_rules_smelt_park, SME-903). Namespaced Role, not a ClusterRole:
# smelt-park's RBAC stays in smelt-park. smelt-park is managed outside this
# module, so it's named by string (same as smelt-volume-mover.tf). Applied by
# the user's admin kubeconfig, like everything here.
resource "kubernetes_role" "loki_rules_smelt_park" {
  metadata {
    name      = "loki-rules-smelt-park"
    namespace = "smelt-park"
  }

  rule {
    api_groups = [""]
    resources  = ["configmaps"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_role_binding" "loki_rules_smelt_park" {
  metadata {
    name      = "loki-rules-smelt-park"
    namespace = "smelt-park"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.loki_rules_smelt_park.metadata.0.name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.loki.metadata.0.name
    namespace = kubernetes_namespace.monitoring.metadata.0.name
  }
}

resource "kubernetes_deployment" "loki" {
  wait_for_rollout = false
  # The sidecar's LIST/WATCH needs the RoleBinding in place first, or it
  # 403s and restart-loops until it lands.
  depends_on = [kubernetes_role_binding.loki_rules_smelt_park]
  metadata {
    name      = "loki"
    namespace = kubernetes_namespace.monitoring.metadata.0.name
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        name = "loki"
      }
    }
    template {
      metadata {
        labels = {
          name = "loki"
        }
        annotations = {
          prometheus_io_scrape = true
          prometheus_io_port   = "3100"
        }
      }
      spec {
        service_account_name = kubernetes_service_account.loki.metadata.0.name

        node_selector = {
          "kubernetes.io/hostname" = "homelab"
        }

        init_container {
          name              = "init-chown-data"
          image             = "busybox:latest"
          image_pull_policy = "IfNotPresent"
          command           = ["chown", "-R", "10001:10001", "/var/loki"]
          volume_mount {
            name       = "loki-data"
            mount_path = "/var/loki"
          }
        }

        container {
          name  = "loki"
          image = "grafana/loki:3.7.10"
          args  = ["-target=all", "-config.file=/etc/loki/loki.yaml"]

          port {
            name           = "http"
            container_port = 3100
          }
          port {
            name           = "grpc"
            container_port = 9095
          }

          readiness_probe {
            http_get {
              path = "/ready"
              port = "http"
            }
            initial_delay_seconds = 15
          }

          resources {
            # In the 14 days to 2026-12-29 it used about 1Gi typically, 1.5Gi
            # at p99 and 1.7Gi at most.
            requests = {
              cpu    = "1"
              memory = "2Gi"
            }
            limits = {
              memory = "3Gi"
            }
          }
          # About 90% of the limit, so Go collects harder near it instead of
          # being OOMKilled (see grafana.tf).
          env {
            name  = "GOMEMLIMIT"
            value = "2700MiB"
          }

          volume_mount {
            name       = "loki-config"
            mount_path = "/etc/loki"
          }
          volume_mount {
            name       = "loki-data"
            mount_path = "/var/loki"
          }
          # Nested under loki-data above -- kubelet mounts parents before
          # children, so the two coexist. The ruler's local store
          # (config/loki.yaml ruler.storage.local.directory).
          volume_mount {
            name       = "loki-rules"
            mount_path = "/var/loki/rules"
          }
        }

        # kiwigrid k8s-sidecar, as prometheus.tf's rules-sidecar (SME-903):
        # watches ConfigMaps labelled loki_rule=1 in smelt-park and writes each
        # data key as a file named after the key, removing it on DELETED. On
        # start it does an initial LIST sync before watching, so a fresh pod
        # (and its fresh emptyDir) converges from the API. FOLDER ends in
        # /fake, the one tenant while auth_enabled is false (config/loki.yaml);
        # the local store reads <directory>/<tenant>/<file> and skips
        # subdirectories. No REQ_URL: the ruler re-reads the directory on its
        # own poll (60 s), so there is nothing to reload. Runs as uid 65534;
        # the files it writes are world-readable, which loki (10001) needs.
        container {
          name  = "loki-rules-sidecar"
          image = "kiwigrid/k8s-sidecar:2.14.3"

          env {
            name  = "LABEL"
            value = "loki_rule"
          }
          env {
            name  = "LABEL_VALUE"
            value = "1"
          }
          env {
            name  = "NAMESPACE"
            value = "smelt-park"
          }
          env {
            name  = "RESOURCE"
            value = "configmap"
          }
          env {
            name  = "FOLDER"
            value = "/var/loki/rules/fake"
          }

          volume_mount {
            name       = "loki-rules"
            mount_path = "/var/loki/rules"
          }

          # /healthz on :8080 answers 503 when the watcher threads die, so a
          # 403-RBAC sidecar restart-loops instead of silently serving stale
          # rules. Liveness only: a readiness probe here would take the whole
          # pod -- Loki's log ingest and queries -- out of its Service
          # whenever the rules sync lags (SME-905 review round 1, L3).
          liveness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 2
            failure_threshold     = 6
          }

          resources {
            requests = {
              cpu    = "5m"
              memory = "64Mi"
            }
            limits = {
              memory = "192Mi"
            }
          }
        }

        # Runtime state the sidecar syncs from smelt-park, deliberately
        # outside the sha1-named loki ConfigMap: a rule file landing here must
        # not roll the pod (same as prometheus.tf's rules.d).
        volume {
          name = "loki-rules"

          empty_dir {}
        }
        volume {
          name = "loki-config"
          config_map {
            name = kubernetes_config_map.loki.metadata.0.name
          }
        }
        volume {
          name = "loki-data"
          # homelab's large /storage disk (same as Prometheus).
          host_path {
            path = "/storage/loki"
            type = "DirectoryOrCreate"
          }
        }
      }
    }
  }
}

resource "kubernetes_service" "loki" {
  metadata {
    name      = "loki"
    namespace = kubernetes_namespace.monitoring.metadata.0.name
  }
  spec {
    selector = {
      name = "loki"
    }
    port {
      name = "http"
      port = 3100
    }
  }
}

output "loki_push_endpoint" {
  value = "http://${kubernetes_service.loki.metadata.0.name}.${kubernetes_namespace.monitoring.metadata.0.name}.svc.cluster.local:3100/loki/api/v1/push"
}
