# Grafana runs on xavier-vm (2026-12-25), to free homelab for other
# workloads. local-path puts this on the VM's data disk, under
# /var/lib/rancher/k3s/storage, on the node of the first pod to use it.
resource "kubernetes_persistent_volume_claim" "grafana_data_xavier" {
  metadata {
    name      = "grafana-data-xavier"
    namespace = kubernetes_namespace.monitoring.metadata.0.name
  }
  wait_until_bound = false
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "local-path"
    resources {
      requests = {
        storage = "5Gi"
      }
    }
  }
}

resource "kubernetes_config_map" "grafana_datasources" {
  metadata {
    name      = "grafana-datasources"
    namespace = kubernetes_namespace.monitoring.metadata.0.name
  }

  data = {
    "datasources.yaml" = file("${path.module}/config/grafana-datasources.yaml")
  }
}

resource "kubernetes_config_map" "grafana_dashboard_providers" {
  metadata {
    name      = "grafana-dashboard-providers"
    namespace = kubernetes_namespace.monitoring.metadata.0.name
  }

  data = {
    "dashboards.yaml" = file("${path.module}/config/grafana-dashboards.yaml")
  }
}

resource "kubernetes_config_map" "grafana_dashboards" {
  metadata {
    name      = "grafana-dashboards"
    namespace = kubernetes_namespace.monitoring.metadata.0.name
  }

  data = {
    for f in fileset("${path.module}/dashboards", "*.json") : f => file("${path.module}/dashboards/${f}")
  }
}

resource "kubernetes_deployment" "grafana" {
  timeouts {
    create = "2m"
    delete = "2m"
  }
  metadata {
    name      = "grafana"
    namespace = kubernetes_namespace.monitoring.metadata.0.name
  }
  wait_for_rollout = false
  spec {
    replicas = 1
    selector {
      match_labels = {
        name = "grafana"
      }
    }
    template {
      metadata {
        labels = {
          name = "grafana"
        }
        annotations = {
          "checksum/datasources" = sha1(file("${path.module}/config/grafana-datasources.yaml"))
        }
      }
      spec {
        # On xavier-vm, with its data (grafana_data_xavier above).
        node_selector = {
          "kubernetes.io/hostname" = "xavier-vm"
        }
        toleration {
          key      = "homelab/vm"
          operator = "Equal"
          value    = "firecracker"
          effect   = "PreferNoSchedule"
        }
        init_container {
          name              = "init-chown-data"
          image             = "busybox:latest"
          image_pull_policy = "IfNotPresent"
          command           = ["chown", "-R", "472:472", "/var/lib/grafana"]
          volume_mount {
            mount_path = "/var/lib/grafana"
            name       = "grafana-data"
          }
        }
        container {
          name = "grafana"

          resources {
            requests = {
              cpu    = "100m"
              memory = "1728Mi"
            }
            # Raised from 3Gi on 2026-12-28: it idles near 2.5 GiB, and a
            # heavy dashboard on top (Node Exporter Full, the smelt ticket's
            # SQL) got it OOMKilled three times that day. xavier-vm has room,
            # but its Jetson host's RAM is nearly all the VM's and already
            # swapping: watch the host's swap before going bigger.
            limits = {
              memory = "6Gi"
            }
          }
          image = "grafana/grafana:13.2.4"

          volume_mount {
            mount_path = "/var/lib/grafana"
            name       = "grafana-data"
          }
          volume_mount {
            mount_path = "/etc/grafana/provisioning/datasources"
            name       = "grafana-datasources"
          }
          volume_mount {
            mount_path = "/etc/grafana/provisioning/dashboards"
            name       = "grafana-dashboard-providers"
          }
          volume_mount {
            mount_path = "/etc/grafana/dashboards"
            name       = "grafana-dashboards"
          }
          env {
            name  = "GF_AUTH_ANONYMOUS_ENABLED"
            value = "true"
          }
          # Go's GC otherwise lets the heap reach twice the live set before it
          # collects, past the limit. This makes it work harder near the limit
          # (about 90% of it) instead of being OOMKilled; far below, it
          # collects lazily, which keeps it fast.
          env {
            name  = "GOMEMLIMIT"
            value = "5400MiB"
          }
        }
        volume {
          name = "grafana-datasources"
          config_map {
            name = kubernetes_config_map.grafana_datasources.metadata.0.name
          }
        }
        volume {
          name = "grafana-dashboard-providers"
          config_map {
            name = kubernetes_config_map.grafana_dashboard_providers.metadata.0.name
          }
        }
        volume {
          name = "grafana-dashboards"
          config_map {
            name = kubernetes_config_map.grafana_dashboards.metadata.0.name
          }
        }
        volume {
          name = "grafana-data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.grafana_data_xavier.metadata.0.name
          }
        }
      }
    }
  }
}


resource "kubernetes_service" "grafana" {
  metadata {
    name      = "grafana"
    namespace = kubernetes_namespace.monitoring.metadata.0.name
  }
  spec {
    selector = {
      name = "grafana"
    }
    port {
      port = 3000
    }
  }
}

resource "kubernetes_ingress_v1" "grafana_ingress" {
  metadata {
    name      = "grafana-ingress"
    namespace = kubernetes_namespace.monitoring.metadata.0.name
  }

  spec {
    rule {
      host = "grafana.${var.domain}"
      http {
        path {
          backend {
            service {
              name = kubernetes_service.grafana.metadata.0.name
              port {
                number = 3000
              }
            }
          }
        }
      }
    }

  }
}

resource "kubernetes_ingress_v1" "grafana_ingress_tls" {
  metadata {
    name      = "grafana-ingress-tls"
    namespace = kubernetes_namespace.monitoring.metadata.0.name
    annotations = {
      "traefik.ingress.kubernetes.io/router.middlewares" = "cert-manager-redirect-https@kubernetescrd,cert-manager-hsts-headers@kubernetescrd"
    }
  }

  spec {
    rule {
      host = "grafana.${var.tls_domain}"
      http {
        path {
          backend {
            service {
              name = kubernetes_service.grafana.metadata.0.name
              port {
                number = 3000
              }
            }
          }
        }
      }
    }
  }
}

module "grafana_dns" {
  source = "../pi-hole-service"

  record  = "grafana.${var.domain}"
  ingress = kubernetes_ingress_v1.grafana_ingress
}
