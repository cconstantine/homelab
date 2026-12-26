# The restic repo: /storage/backups/restic/cluster on homelab, served by
# rest-server in --append-only mode. Backup jobs can add snapshots but can't
# delete or overwrite anything (lock files aside), so a job, or whatever takes
# one over, can't destroy the history. Only the weekly prune job, which opens
# the repo on disk and never goes through rest-server, removes data.
#
# The repo password is in TF state, in each job's Secret and nowhere else in
# the cluster. Keep a copy outside it (`terraform output -raw
# backup_restic_password` into the password manager): the k3s datastore is
# itself in this repo, so a lost cluster can't hold the only copy.

locals {
  restic_image      = "restic/restic:0.19.1"
  rest_server_image = "restic/rest-server:0.15.0"
  rest_server_port  = 8000
  repo_host_path    = "/storage/backups/restic"
  repo_name         = "cluster"

  # Namespaces whose labelled pods (homelab/backup-client=true) may reach
  # rest-server.
  client_namespaces = ["backup", "monitoring", "srvr", "arr"]

  restic_env = {
    RESTIC_REPOSITORY    = "rest:http://rest-server.backup.svc.cluster.local:${local.rest_server_port}/${local.repo_name}/"
    RESTIC_PASSWORD      = random_password.restic.result
    RESTIC_REST_USERNAME = "backup"
    RESTIC_REST_PASSWORD = random_password.rest.result
  }

  # Direct, on-disk access: init and prune only.
  local_repo_env = {
    RESTIC_REPOSITORY = "/repo/${local.repo_name}"
    RESTIC_PASSWORD   = random_password.restic.result
  }
}

resource "random_password" "restic" {
  length  = 48
  special = false
}

resource "random_password" "rest" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "htpasswd" {
  metadata {
    name      = "rest-server-htpasswd"
    namespace = kubernetes_namespace_v1.backup.metadata.0.name
  }
  data = {
    ".htpasswd" = "backup:${random_password.rest.bcrypt_hash}\n"
  }
}

resource "kubernetes_secret_v1" "local_repo" {
  metadata {
    name      = "restic-local-repo"
    namespace = kubernetes_namespace_v1.backup.metadata.0.name
  }
  data = local.local_repo_env
}

resource "kubernetes_deployment_v1" "rest_server" {
  wait_for_rollout = true
  metadata {
    name      = "rest-server"
    namespace = kubernetes_namespace_v1.backup.metadata.0.name
    labels    = { name = "rest-server" }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = { name = "rest-server" }
    }
    template {
      metadata {
        labels = { name = "rest-server" }
      }
      spec {
        node_selector                   = { "kubernetes.io/hostname" = "homelab" }
        automount_service_account_token = false
        security_context {
          run_as_user     = local.backup_uid
          run_as_group    = local.backup_uid
          run_as_non_root = true
        }
        container {
          name    = "rest-server"
          image   = local.rest_server_image
          command = ["rest-server"]
          args = [
            "--path", "/data",
            "--listen", ":${local.rest_server_port}",
            "--htpasswd-file", "/etc/rest-server/.htpasswd",
            "--append-only",
            "--prometheus",
            "--prometheus-no-auth",
          ]
          port {
            name           = "http"
            container_port = local.rest_server_port
          }
          readiness_probe {
            tcp_socket {
              port = local.rest_server_port
            }
            period_seconds = 10
          }
          resources {
            requests = { cpu = "50m", memory = "64Mi" }
            limits   = { memory = "512Mi" }
          }
          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
          }
          volume_mount {
            name       = "repo"
            mount_path = "/data"
          }
          volume_mount {
            name       = "htpasswd"
            mount_path = "/etc/rest-server"
            read_only  = true
          }
        }
        volume {
          name = "repo"
          host_path {
            path = local.repo_host_path
            type = "Directory"
          }
        }
        volume {
          name = "htpasswd"
          secret {
            secret_name = kubernetes_secret_v1.htpasswd.metadata.0.name
          }
        }
      }
    }
  }
  depends_on = [kubernetes_job_v1.dataset]
}

resource "kubernetes_service_v1" "rest_server" {
  metadata {
    name      = "rest-server"
    namespace = kubernetes_namespace_v1.backup.metadata.0.name
    annotations = {
      "prometheus.io/scrape" = "true"
      "prometheus.io/port"   = tostring(local.rest_server_port)
      "prometheus.io/path"   = "/metrics"
    }
  }
  spec {
    selector = { name = "rest-server" }
    port {
      name        = "http"
      port        = local.rest_server_port
      target_port = local.rest_server_port
    }
  }
}

resource "kubernetes_network_policy_v1" "rest_server" {
  metadata {
    name      = "rest-server"
    namespace = kubernetes_namespace_v1.backup.metadata.0.name
  }
  spec {
    pod_selector {
      match_labels = { name = "rest-server" }
    }
    policy_types = ["Ingress"]
    ingress {
      from {
        namespace_selector {
          match_expressions {
            key      = "kubernetes.io/metadata.name"
            operator = "In"
            values   = local.client_namespaces
          }
        }
        pod_selector {
          match_labels = { "homelab/backup-client" = "true" }
        }
      }
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "monitoring" }
        }
        pod_selector {
          match_labels = { name = "prometheus" }
        }
      }
      ports {
        port     = local.rest_server_port
        protocol = "TCP"
      }
    }
  }
}

# Pods that open the repo on disk (init, prune): homelab, as the repo's owner.
locals {
  local_repo_pod = {
    node_selector = { "kubernetes.io/hostname" = "homelab" }
  }
}

resource "kubernetes_job_v1" "repo_init" {
  metadata {
    name      = "restic-init"
    namespace = kubernetes_namespace_v1.backup.metadata.0.name
  }
  spec {
    backoff_limit = 0
    template {
      metadata {
        labels = { name = "restic-init" }
      }
      spec {
        restart_policy                  = "Never"
        automount_service_account_token = false
        node_selector                   = local.local_repo_pod.node_selector
        security_context {
          run_as_user  = local.backup_uid
          run_as_group = local.backup_uid
        }
        container {
          name    = "init"
          image   = local.restic_image
          command = ["/bin/sh", "-c", "set -eu; if [ -f \"$RESTIC_REPOSITORY/config\" ]; then echo 'repo exists'; else restic init; fi; restic cat config >/dev/null && echo 'repo opens'"]
          env {
            name  = "RESTIC_CACHE_DIR"
            value = "/cache"
          }
          env_from {
            secret_ref {
              name = kubernetes_secret_v1.local_repo.metadata.0.name
            }
          }
          volume_mount {
            name       = "repo"
            mount_path = "/repo"
          }
          volume_mount {
            name       = "cache"
            mount_path = "/cache"
          }
        }
        volume {
          name = "repo"
          host_path {
            path = local.repo_host_path
            type = "Directory"
          }
        }
        volume {
          name = "cache"
          empty_dir {}
        }
      }
    }
  }
  wait_for_completion = true
  timeouts {
    create = "5m"
    update = "5m"
  }
  depends_on = [kubernetes_job_v1.dataset]
}

# Weekly, Sunday noon: well clear of the overnight backups. Keeps per host
# (one host per backup job) 14 daily, 8 weekly and 12 monthly snapshots,
# then reads back 5% of the data to catch bit rot in the repo.
resource "kubernetes_cron_job_v1" "prune" {
  metadata {
    name      = "restic-prune"
    namespace = kubernetes_namespace_v1.backup.metadata.0.name
    labels    = { "homelab/backup" = "true" }
  }
  spec {
    schedule                      = "0 12 * * 0"
    concurrency_policy            = "Forbid"
    starting_deadline_seconds     = 3600
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    job_template {
      metadata {
        labels = { name = "restic-prune" }
      }
      spec {
        backoff_limit           = 0
        active_deadline_seconds = 12 * 3600
        template {
          metadata {
            labels = { name = "restic-prune" }
          }
          spec {
            restart_policy                  = "Never"
            automount_service_account_token = false
            node_selector                   = local.local_repo_pod.node_selector
            security_context {
              run_as_user  = local.backup_uid
              run_as_group = local.backup_uid
            }
            container {
              name  = "prune"
              image = local.restic_image
              command = ["/bin/sh", "-c", <<-EOT
                set -eu
                restic forget --retry-lock 2h --group-by host \
                  --keep-daily 14 --keep-weekly 8 --keep-monthly 12 --prune
                restic check --retry-lock 2h --read-data-subset=5%
              EOT
              ]
              env {
                name  = "RESTIC_CACHE_DIR"
                value = "/cache"
              }
              env_from {
                secret_ref {
                  name = kubernetes_secret_v1.local_repo.metadata.0.name
                }
              }
              resources {
                requests = { cpu = "100m", memory = "256Mi" }
                limits   = { memory = "4Gi" }
              }
              volume_mount {
                name       = "repo"
                mount_path = "/repo"
              }
              volume_mount {
                name       = "cache"
                mount_path = "/cache"
              }
            }
            volume {
              name = "repo"
              host_path {
                path = local.repo_host_path
                type = "Directory"
              }
            }
            volume {
              name = "cache"
              empty_dir {
                size_limit = "10Gi"
              }
            }
          }
        }
      }
    }
  }
  depends_on = [kubernetes_job_v1.repo_init]
}
