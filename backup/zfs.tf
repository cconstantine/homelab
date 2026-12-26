# ZFS on homelab, from k8s: a privileged pod that enters the host's mount
# namespace (nsenter -t 1 -m) and runs the host's own zfs, so the userland
# always matches the kernel module (zfs-2.0.3 on Debian 11 as of 2026-12-25).
#
# storage/backups is its own dataset so that:
#   - it isn't in the /storage NFS export: /etc/exports shares /storage to
#     every host with no_root_squash, and without crossmnt/nohide nfsd
#     doesn't cross into a child filesystem (the dataset Job checks this);
#   - it has its own snapshot policy, which protects the restic repo itself.
#
# Snapshots are the layer nothing over NFS or in the cluster can undo short of
# root on homelab: a client can't delete a snapshot, only live files.

locals {
  backup_uid = 65532

  # Snapshot retention: <dataset> => { <kind> => count }. Kinds are hourly
  # (auto-hourly-YYYYmmddHH), daily (auto-daily-YYYYmmdd) and monthly
  # (auto-monthly-YYYYmm). `storage` is one dataset, so downloads (~800G) and
  # registry churn are pinned too; keep its retention short.
  snapshot_policy = {
    "storage"         = { hourly = 24, daily = 14 }
    "storage/backups" = { daily = 30, monthly = 6 }
  }

  host_pod_image = "alpine:3.22"

  dataset_script = <<-EOT
    set -eu
    PATH=/usr/sbin:/sbin:/usr/bin:/bin
    if zfs list -H -o name storage/backups >/dev/null 2>&1; then
      echo "storage/backups exists"
    else
      if [ -e /storage/backups ]; then
        echo "/storage/backups exists but is not a dataset; refusing" >&2
        exit 1
      fi
      zfs create -o sharenfs=off -o compression=lz4 -o atime=off storage/backups
      echo "created storage/backups"
    fi
    [ "$(zfs get -H -o value sharenfs storage/backups)" = off ] || { echo "sharenfs is on for storage/backups" >&2; exit 1; }
    [ "$(zfs get -H -o value mounted storage/backups)" = yes ] || { echo "storage/backups not mounted" >&2; exit 1; }
    if exportfs -v | grep -Eq 'crossmnt|nohide'; then
      echo "an NFS export uses crossmnt/nohide: storage/backups may be exported" >&2
      exit 1
    fi
    if exportfs -v | grep -q '^/storage/backups'; then
      echo "storage/backups is NFS-exported" >&2
      exit 1
    fi
    mkdir -p /storage/backups/restic
    chown ${local.backup_uid}:${local.backup_uid} /storage/backups/restic
    chmod 0700 /storage/backups/restic
    ls -ldn /storage/backups /storage/backups/restic
  EOT

  # Idempotent: each kind's snapshot is created only if this period's doesn't
  # exist yet, so a missed or repeated run does no harm. Pruning only ever
  # destroys names matching <dataset>@auto-<kind>-<digits>.
  snapshot_script = <<-EOT
    set -eu
    PATH=/usr/sbin:/sbin:/usr/bin:/bin
    stamp() {
      case "$1" in
        hourly) date +%Y%m%d%H ;;
        daily) date +%Y%m%d ;;
        monthly) date +%Y%m ;;
      esac
    }
    snap() {
      ds=$1; kind=$2; keep=$3
      name="$ds@auto-$kind-$(stamp "$kind")"
      if ! zfs list -H -t snapshot -o name "$name" >/dev/null 2>&1; then
        zfs snapshot "$name"
        echo "created $name"
      fi
      zfs list -H -t snapshot -o name -s creation -d 1 "$ds" \
        | grep -E "^$ds@auto-$kind-[0-9]+\$" \
        | head -n -"$keep" \
        | while read -r old; do
            case "$old" in
              "$ds"@auto-"$kind"-*) zfs destroy "$old" && echo "destroyed $old" ;;
            esac
          done
    }
    %{for ds, kinds in local.snapshot_policy~}
    %{for kind, keep in kinds~}
    snap ${ds} ${kind} ${keep}
    %{endfor~}
    %{endfor~}
  EOT
}

resource "kubernetes_service_account_v1" "zfs" {
  metadata {
    name      = "zfs"
    namespace = kubernetes_namespace_v1.backup.metadata.0.name
  }
  automount_service_account_token = false
}

# One-shot: creates storage/backups and the restic repo directory. Its spec
# changing (the script) replaces it, which re-runs it; it is idempotent.
resource "kubernetes_job_v1" "dataset" {
  metadata {
    name      = "zfs-dataset"
    namespace = kubernetes_namespace_v1.backup.metadata.0.name
  }
  spec {
    backoff_limit = 0
    template {
      metadata {
        labels = { name = "zfs-dataset" }
      }
      spec {
        restart_policy                   = "Never"
        service_account_name             = kubernetes_service_account_v1.zfs.metadata.0.name
        automount_service_account_token  = false
        host_pid                         = true
        node_selector                    = { "kubernetes.io/hostname" = "homelab" }
        termination_grace_period_seconds = 5
        container {
          name    = "zfs"
          image   = local.host_pod_image
          command = ["nsenter", "-t", "1", "-m", "--", "sh", "-c", local.dataset_script]
          security_context {
            privileged = true
          }
        }
      }
    }
  }
  wait_for_completion = true
  timeouts {
    create = "5m"
    update = "5m"
  }
}

resource "kubernetes_cron_job_v1" "snapshots" {
  metadata {
    name      = "zfs-snapshots"
    namespace = kubernetes_namespace_v1.backup.metadata.0.name
    labels    = { "homelab/backup" = "true" }
  }
  spec {
    schedule                      = "5 * * * *"
    concurrency_policy            = "Forbid"
    starting_deadline_seconds     = 1800
    successful_jobs_history_limit = 2
    failed_jobs_history_limit     = 3
    job_template {
      metadata {
        labels = { name = "zfs-snapshots" }
      }
      spec {
        backoff_limit              = 1
        active_deadline_seconds    = 1800
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = { name = "zfs-snapshots" }
          }
          spec {
            restart_policy                   = "Never"
            service_account_name             = kubernetes_service_account_v1.zfs.metadata.0.name
            automount_service_account_token  = false
            host_pid                         = true
            node_selector                    = { "kubernetes.io/hostname" = "homelab" }
            termination_grace_period_seconds = 5
            container {
              name    = "zfs"
              image   = local.host_pod_image
              command = ["nsenter", "-t", "1", "-m", "--", "sh", "-c", local.snapshot_script]
              security_context {
                privileged = true
              }
              resources {
                requests = { cpu = "10m", memory = "16Mi" }
                limits   = { memory = "64Mi" }
              }
            }
          }
        }
      }
    }
  }
  depends_on = [kubernetes_job_v1.dataset]
}
