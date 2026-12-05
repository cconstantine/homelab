resource "kubernetes_service" "frigate" {
  metadata {
    name      = "frigate"
    namespace = kubernetes_namespace.namespace.metadata.0.name
  }
  spec {
    selector = {
      name = "frigate"
    }
    port {
      port = 5000
    }
  }
}

resource "kubernetes_storage_class" "nfs" {
  metadata {
    name = "nfs-storage"
  }
  storage_provisioner = "kubernetes.io/no-provisioner"
  reclaim_policy      = "Retain"
  volume_binding_mode = "Immediate"
}

resource "kubernetes_persistent_volume" "frigate_nfs_media" {
  metadata {
    name = "frigate-media"
    labels = {
      type = "nfs"
      app  = "frigate"
      use  = "media"
    }
  }
  spec {
    capacity = {
      storage = "100Gi"
    }
    access_modes       = ["ReadWriteMany"]
    storage_class_name = kubernetes_storage_class.nfs.metadata[0].name
    persistent_volume_source {
      nfs {
        server = "homelab.local"
        path   = "/storage/frigate/media"
      }
    }
    persistent_volume_reclaim_policy = "Retain"
  }
}

resource "kubernetes_persistent_volume" "frigate_nfs_config" {
  metadata {
    name = "frigate-config"
    labels = {
      type = "nfs"
      app  = "frigate"
      use  = "config"
    }
  }
  spec {
    capacity = {
      storage = "1Gi"
    }
    access_modes       = ["ReadWriteMany"]
    storage_class_name = kubernetes_storage_class.nfs.metadata[0].name
    persistent_volume_source {
      nfs {
        server = "homelab.local"
        path   = "/storage/frigate/config"
      }
    }
    persistent_volume_reclaim_policy = "Retain"
  }
}


resource "kubernetes_config_map" "config_yml" {
  metadata {
    name      = "frigate-config-yml-${sha1(file("${path.module}/config/config.yml"))}"
    namespace = kubernetes_namespace.namespace.metadata.0.name
  }

  data = {
    "config.yml" = "${file("${path.module}/config/config.yml")}"
  }
}

resource "kubernetes_stateful_set" "frigate" {
  wait_for_rollout = false
  metadata {
    name      = "frigate"
    namespace = kubernetes_namespace.namespace.metadata.0.name
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        name = "frigate"
      }
    }
    service_name = kubernetes_service.frigate.metadata.0.name

    template {
      metadata {
        labels = {
          name = "frigate"
        }
      }
      spec {
        # homelab's RTX 3070, shared with jellyfin and llama-cpp-homelab (the
        # node advertises three nvidia.com/gpu). homelab is also the NFS
        # server for both volumes.
        node_selector = {
          "nvidia.com/gpu.type"    = "discrete"
          "kubernetes.io/hostname" = "homelab"
        }
        runtime_class_name = "nvidia"

        volume {
          name = "config-yml"
          config_map {
            name = kubernetes_config_map.config_yml.metadata.0.name
          }
        }

        volume {
          name = "tmp-cache"
          empty_dir {
            medium     = "Memory"
            size_limit = "1G"
          }
        }

        volume {
          name = "dshm"
          empty_dir {
            medium     = "Memory"
            size_limit = "256M"
          }
        }

        container {
          name = "frigate"
          # The -tensorrt image is the Nvidia desktop build: the ONNX detector
          # runs on the GPU. Upgrading from 0.15.2 (xavier's jp5 image)
          # migrates frigate.db forward on first start; the pre-upgrade copy
          # is in /config/backup-0.15.2/ on the NFS share.
          image = "ghcr.io/blakeblackshear/frigate:0.18.2-tensorrt"
          env {
            name  = "FRIGATE_RTSP_PASSWORD"
            value = "password"
          }
          env {
            name  = "NVIDIA_VISIBLE_DEVICES"
            value = "all"
          }
          # "all" includes `video`, which NVDEC (ffmpeg preset-nvidia) needs.
          env {
            name  = "NVIDIA_DRIVER_CAPABILITIES"
            value = "all"
          }
          volume_mount {
            name       = "frigate-media"
            mount_path = "/media/frigate"
          }

          volume_mount {
            name       = "frigate-config"
            mount_path = "/config"
          }

          volume_mount {
            name       = "config-yml"
            mount_path = "/config/config.yml"
            sub_path   = "config.yml"
          }

          volume_mount {
            name       = "tmp-cache"
            mount_path = "/tmp/cache"
          }

          volume_mount {
            name       = "dshm"
            mount_path = "/dev/shm"
          }

          resources {
            requests = {
              cpu              = "450m"
              memory           = "1856Mi"
              "nvidia.com/gpu" = "1"
            }
            limits = {
              memory           = "3Gi"
              "nvidia.com/gpu" = "1"
            }
          }
        }
      }
    }

    volume_claim_template {
      metadata {
        name = "frigate-config"
        labels = {
          type = "nfs"
          app  = "frigate"
          use  = "config"
        }
      }
      spec {
        access_modes       = ["ReadWriteMany"]
        storage_class_name = kubernetes_storage_class.nfs.metadata[0].name
        resources {
          requests = {
            storage = "1Gi"
          }
        }
        selector {
          match_labels = {
            type = "nfs"
            app  = "frigate"
            use  = "config"
          }
        }
      }
    }
    volume_claim_template {
      metadata {
        name = "frigate-media"
        labels = {
          type = "nfs"
          app  = "frigate"
          use  = "media"
        }
      }
      spec {
        access_modes       = ["ReadWriteMany"]
        storage_class_name = kubernetes_storage_class.nfs.metadata[0].name
        resources {
          requests = {
            storage = "100Gi"
          }
        }
        selector {
          match_labels = {
            type = "nfs"
            app  = "frigate"
            use  = "media"
          }
        }
      }
    }
  }
}

resource "kubernetes_ingress_v1" "frigate" {
  metadata {
    name      = "frigate"
    namespace = kubernetes_namespace.namespace.metadata.0.name
  }

  spec {
    rule {
      host = "frigate.${var.domain}"
      http {
        path {
          backend {
            service {
              name = kubernetes_service.frigate.metadata.0.name
              port {
                number = 5000
              }
            }
          }
        }
      }
    }

  }
}

resource "kubernetes_ingress_v1" "frigate_tls" {
  metadata {
    name      = "frigate-tls"
    namespace = kubernetes_namespace.namespace.metadata.0.name
    annotations = {
      "traefik.ingress.kubernetes.io/router.middlewares" = "cert-manager-redirect-https@kubernetescrd,cert-manager-hsts-headers@kubernetescrd"
    }
  }

  spec {
    rule {
      host = "frigate.${var.tls_domain}"
      http {
        path {
          backend {
            service {
              name = kubernetes_service.frigate.metadata.0.name
              port {
                number = 5000
              }
            }
          }
        }
      }
    }
  }
}

module "frigate_dns" {
  source = "../pi-hole-service"

  record  = "frigate.${var.domain}"
  ingress = kubernetes_ingress_v1.frigate
}
