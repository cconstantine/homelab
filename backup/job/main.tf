# One backup CronJob, named backup-<name>, in the namespace of what it reads
# (a PVC can only be mounted from its own namespace).
#
# Pod layout, all sharing the emptyDirs /tools (the restic binary), /backup
# (staging) and /cache (restic's cache):
#   1. init "restic-bin": copies the static restic binary into /tools, so any
#      image can run it (postgres for pg_dump, kubectl, sqlite3);
#   2. init `prepare` containers, in order: stage consistent copies into
#      /backup (sqlite3 .backup, a ZFS snapshot copy), or upload on their own
#      (restic --stdin-from-command);
#   3. main: `script`, after a prelude that defines `bk` (restic backup
#      --host <name>) and `retry3` (re-run once on exit 3, "some files
#      couldn't be read": a block compacted away mid-run).
#
# Every container runs as root, to read any file in a volume; volumes are
# read-only unless a caller needs SQLite's -shm (WAL mode).

terraform {
  required_providers {
    kubernetes = {
      source = "hashicorp/kubernetes"
    }
  }
}

variable "name" {
  type = string
}

variable "namespace" {
  type = string
}

variable "schedule" {
  type = string
}

variable "restic_env" {
  type      = map(string)
  sensitive = true
}

variable "restic_image" {
  type = string
}

variable "image" {
  description = "Main container image; defaults to restic_image."
  type        = string
  default     = null
}

variable "script" {
  description = "Main container's sh script, run after the prelude."
  type        = string
}

variable "prepare" {
  description = "Init containers run after restic-bin, before main."
  type = list(object({
    name    = string
    image   = string
    command = list(string)
  }))
  default = []
}

variable "volumes" {
  type = list(object({
    name              = string
    mount_path        = string
    read_only         = optional(bool, true)
    pvc               = optional(string)
    host_path         = optional(string)
    host_path_type    = optional(string, "Directory")
    mount_propagation = optional(string)
  }))
  default = []
}

variable "env" {
  type    = map(string)
  default = {}
}

variable "secret_env" {
  description = "Extra env vars kept in the job's Secret, not its spec."
  type        = map(string)
  default     = {}
  sensitive   = true
}

variable "node_selector" {
  type    = map(string)
  default = {}
}

variable "pod_affinity" {
  description = "Run next to the pod matching these labels in var.namespace (a Longhorn RWO volume attaches to one node)."
  type        = map(string)
  default     = null
}

variable "tolerate_xavier" {
  type    = bool
  default = false
}

variable "service_account_name" {
  type    = string
  default = null
}

variable "active_deadline_seconds" {
  type    = number
  default = 6 * 3600
}

variable "staging_size" {
  type    = string
  default = "20Gi"
}

variable "requests" {
  type    = map(string)
  default = { cpu = "50m", memory = "128Mi" }
}

variable "limits" {
  type    = map(string)
  default = { memory = "1Gi" }
}

locals {
  full_name = "backup-${var.name}"
  labels = {
    name                    = local.full_name
    "homelab/backup-client" = "true"
  }

  prelude = <<-EOT
    set -eu
    export PATH=/tools:$PATH
    bk() { restic backup --host ${var.name} --retry-lock 1h "$@"; }
    retry3() {
      rc=0; "$@" || rc=$?
      if [ "$rc" = 3 ]; then
        echo "restic exit 3 (files vanished mid-run): retrying once"
        rc=0; "$@" || rc=$?
      fi
      return "$rc"
    }
  EOT

  env = merge({
    RESTIC_CACHE_DIR = "/cache"
    PATH             = "/tools:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
  }, var.env)

  mounts = concat(
    [for v in var.volumes : { name = v.name, mount_path = v.mount_path, read_only = v.read_only, mount_propagation = v.mount_propagation }],
    [
      { name = "tools", mount_path = "/tools", read_only = false, mount_propagation = null },
      { name = "backup", mount_path = "/backup", read_only = false, mount_propagation = null },
      { name = "cache", mount_path = "/cache", read_only = false, mount_propagation = null },
    ],
  )
}

resource "kubernetes_secret_v1" "restic" {
  metadata {
    name      = "${local.full_name}-restic"
    namespace = var.namespace
  }
  data = merge(var.restic_env, var.secret_env)
}

resource "kubernetes_cron_job_v1" "job" {
  metadata {
    name      = local.full_name
    namespace = var.namespace
    labels    = { "homelab/backup" = "true" }
  }
  spec {
    schedule                      = var.schedule
    concurrency_policy            = "Forbid"
    starting_deadline_seconds     = 3600
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    job_template {
      metadata {
        labels = local.labels
      }
      spec {
        backoff_limit           = 1
        active_deadline_seconds = var.active_deadline_seconds
        template {
          metadata {
            labels = local.labels
          }
          spec {
            restart_policy                  = "Never"
            service_account_name            = var.service_account_name
            automount_service_account_token = var.service_account_name != null
            node_selector                   = var.node_selector

            dynamic "affinity" {
              for_each = var.pod_affinity == null ? [] : [var.pod_affinity]
              content {
                pod_affinity {
                  required_during_scheduling_ignored_during_execution {
                    topology_key = "kubernetes.io/hostname"
                    label_selector {
                      match_labels = affinity.value
                    }
                  }
                }
              }
            }

            dynamic "toleration" {
              for_each = var.tolerate_xavier ? [1] : []
              content {
                key      = "homelab/vm"
                operator = "Equal"
                value    = "firecracker"
                effect   = "PreferNoSchedule"
              }
            }

            init_container {
              name    = "restic-bin"
              image   = var.restic_image
              command = ["cp", "/usr/bin/restic", "/tools/restic"]
              security_context {
                run_as_user = 0
              }
              volume_mount {
                name       = "tools"
                mount_path = "/tools"
              }
            }

            dynamic "init_container" {
              for_each = var.prepare
              content {
                name    = init_container.value.name
                image   = init_container.value.image
                command = init_container.value.command
                security_context {
                  run_as_user = 0
                }
                env_from {
                  secret_ref {
                    name = kubernetes_secret_v1.restic.metadata.0.name
                  }
                }
                dynamic "env" {
                  for_each = local.env
                  content {
                    name  = env.key
                    value = env.value
                  }
                }
                dynamic "volume_mount" {
                  for_each = local.mounts
                  content {
                    name              = volume_mount.value.name
                    mount_path        = volume_mount.value.mount_path
                    read_only         = volume_mount.value.read_only
                    mount_propagation = volume_mount.value.mount_propagation
                  }
                }
                resources {
                  requests = var.requests
                  limits   = var.limits
                }
              }
            }

            container {
              name    = "backup"
              image   = coalesce(var.image, var.restic_image)
              command = ["/bin/sh", "-c", "${local.prelude}\n${var.script}"]
              security_context {
                run_as_user = 0
              }
              env_from {
                secret_ref {
                  name = kubernetes_secret_v1.restic.metadata.0.name
                }
              }
              dynamic "env" {
                for_each = local.env
                content {
                  name  = env.key
                  value = env.value
                }
              }
              dynamic "volume_mount" {
                for_each = local.mounts
                content {
                  name              = volume_mount.value.name
                  mount_path        = volume_mount.value.mount_path
                  read_only         = volume_mount.value.read_only
                  mount_propagation = volume_mount.value.mount_propagation
                }
              }
              resources {
                requests = var.requests
                limits   = var.limits
              }
            }

            dynamic "volume" {
              for_each = { for v in var.volumes : v.name => v }
              content {
                name = volume.key
                dynamic "persistent_volume_claim" {
                  for_each = volume.value.pvc == null ? [] : [volume.value.pvc]
                  content {
                    claim_name = persistent_volume_claim.value
                    read_only  = volume.value.read_only
                  }
                }
                dynamic "host_path" {
                  for_each = volume.value.host_path == null ? [] : [volume.value.host_path]
                  content {
                    path = host_path.value
                    type = volume.value.host_path_type
                  }
                }
              }
            }
            volume {
              name = "tools"
              empty_dir {
                size_limit = "256Mi"
              }
            }
            volume {
              name = "backup"
              empty_dir {
                size_limit = var.staging_size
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
}

output "cronjob" {
  value = "${var.namespace}/${local.full_name}"
}
