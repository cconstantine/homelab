# The backup jobs (backup-plan.md §5), staggered overnight. Each is restic
# host <name>: `restic snapshots --host <name>` lists one job's history, and
# prune's retention applies per host.

locals {
  sqlite_image   = "keinos/sqlite3:3.55.0"
  postgres_image = "postgres:17-alpine" # smelt-db's major version
  kubectl_image  = "registry.k8s.io/kubectl:v1.34.6"

  # stage_sqlite SRC DST DB...: copy SRC to DST minus SQLite files (and the
  # tar --exclude patterns in $EXCL), then take each DB with sqlite3 .backup,
  # a consistent copy while the app keeps writing, and check it.
  stage_sqlite = <<-EOT
    set -eu
    stage_sqlite() {
      src=$1; dst=$2; shift 2
      mkdir -p "$dst"
      # $EXCL is word-split, unquoted patterns: no globbing, so tar sees them.
      set -f
      # shellcheck disable=SC2086
      (cd "$src" && tar -cf - --exclude='./*.db' --exclude='./*.db-wal' \
        --exclude='./*.db-shm' --exclude='./*.db-journal' $${EXCL:-} .) \
        | tar -xf - -C "$dst"
      set +f
      for db in "$@"; do
        sqlite3 "$src/$db" ".backup '$dst/$db'"
        check=$(sqlite3 "$dst/$db" 'PRAGMA integrity_check')
        [ "$check" = ok ] || { echo "integrity_check $db: $check" >&2; exit 1; }
        echo "staged $src/$db ($(du -h "$dst/$db" | cut -f1))"
      done
    }
  EOT

  # Apps whose data is on /storage, read from the newest hourly ZFS snapshot
  # (crash-consistent at one instant: SQLite and Loki recover from that as
  # from a power cut). Path => tar excludes.
  storage_paths = {
    "loki"                   = ""
    "jellyfin/config"        = "--exclude=./log --exclude=./cache"
    "arr/sonarr/config"      = "--exclude=./logs --exclude='./logs.db*' --exclude=./MediaCover --exclude=./Backups --exclude=./Sentry --exclude=./sonarr.pid"
    "arr/radarr/config"      = "--exclude=./logs --exclude='./logs.db*' --exclude=./MediaCover --exclude=./Backups --exclude=./Sentry --exclude=./radarr.pid"
    "arr/qbittorrent/config" = ""
    "frigate/config"         = ""
    "pihole"                 = ""
  }
}

# --- cluster: the k3s datastore and the Terraform state -----------------------

resource "kubernetes_service_account_v1" "cluster" {
  metadata {
    name      = "backup-cluster"
    namespace = kubernetes_namespace_v1.backup.metadata.0.name
  }
}

resource "kubernetes_role_v1" "tfstate_read" {
  metadata {
    name      = "backup-tfstate-read"
    namespace = "default"
  }
  rule {
    api_groups     = [""]
    resources      = ["secrets"]
    resource_names = ["tfstate-default-state"]
    verbs          = ["get"]
  }
}

resource "kubernetes_role_binding_v1" "tfstate_read" {
  metadata {
    name      = "backup-tfstate-read"
    namespace = "default"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.tfstate_read.metadata.0.name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.cluster.metadata.0.name
    namespace = kubernetes_namespace_v1.backup.metadata.0.name
  }
}

# k3s here is single-server SQLite (kine), not etcd: `k3s etcd-snapshot`
# doesn't apply. A restore needs state.db plus the token and server CA (tls/)
# it was written with. The TF state Secret is also uploaded on its own (host
# cluster-tfstate), so it can be restored without the whole datastore.
module "cluster" {
  source       = "./job"
  name         = "cluster"
  namespace    = kubernetes_namespace_v1.backup.metadata.0.name
  schedule     = "0 1 * * *"
  restic_env   = local.restic_env
  restic_image = local.restic_image

  node_selector        = { "kubernetes.io/hostname" = "homelab" }
  service_account_name = kubernetes_service_account_v1.cluster.metadata.0.name
  env                  = { HOME = "/cache" }

  volumes = [
    # Read-write only for SQLite's -shm (state.db is in WAL mode).
    { name = "k3s-db", mount_path = "/k3s-db", host_path = "/var/lib/rancher/k3s/server/db", read_only = false },
    { name = "k3s", mount_path = "/k3s", host_path = "/var/lib/rancher/k3s/server" },
  ]

  prepare = [
    {
      name  = "k3s"
      image = local.sqlite_image
      command = ["/bin/sh", "-c", <<-EOT
        set -eu
        mkdir -p /backup/k3s/db
        sqlite3 /k3s-db/state.db ".backup '/backup/k3s/db/state.db'"
        check=$(sqlite3 /backup/k3s/db/state.db 'PRAGMA integrity_check')
        [ "$check" = ok ] || { echo "integrity_check: $check" >&2; exit 1; }
        cp -a /k3s/token /k3s/tls /k3s/cred /backup/k3s/
        du -sh /backup/k3s
      EOT
      ]
    },
    {
      name  = "tfstate"
      image = local.kubectl_image
      command = [
        "/tools/restic", "backup", "--host", "cluster-tfstate", "--retry-lock", "1h",
        "--stdin-from-command", "--stdin-filename", "tfstate-default-state.json", "--",
        "kubectl", "get", "secret", "-n", "default", "tfstate-default-state", "-o", "json",
      ]
    },
  ]

  script = "bk /backup/k3s"
}

# --- smelt-db ----------------------------------------------------------------

# smelt's own policy (smelt module, deployed by the smelt Deployer) admits only
# the smelt server to 5432. Policies are additive: this lets the dump job in.
resource "kubernetes_network_policy_v1" "smelt_db_backup" {
  metadata {
    name      = "smelt-db-backup"
    namespace = "smelt-park"
  }
  spec {
    pod_selector {
      match_labels = {
        "app.kubernetes.io/name"      = "smelt"
        "app.kubernetes.io/component" = "database"
      }
    }
    policy_types = ["Ingress"]
    ingress {
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = kubernetes_namespace_v1.backup.metadata.0.name }
        }
        pod_selector {
          match_labels = { name = "backup-smelt-db" }
        }
      }
      ports {
        port     = 5432
        protocol = "TCP"
      }
    }
  }
}

data "kubernetes_secret_v1" "smelt_db" {
  metadata {
    name      = "smelt-db"
    namespace = "smelt-park"
  }
}

# Plain-format pg_dump streamed straight into restic: uncompressed, so restic
# dedups it against the last dump and compresses it itself.
module "smelt_db" {
  source       = "./job"
  name         = "smelt-db"
  namespace    = kubernetes_namespace_v1.backup.metadata.0.name
  schedule     = "15 */6 * * *"
  restic_env   = local.restic_env
  restic_image = local.restic_image
  image        = local.postgres_image

  # smelt's own Secret (smelt module), read at apply: the job runs here, not in
  # smelt-park, so the restic credentials stay out of smelt's namespace.
  secret_env = { PGPASSWORD = data.kubernetes_secret_v1.smelt_db.data["POSTGRES_PASSWORD"] }

  script = <<-EOT
    bk --stdin-from-command --stdin-filename smelt.sql -- \
      pg_dump -h smelt-db.smelt-park.svc.cluster.local -U postgres smelt
  EOT
  limits = { memory = "1Gi" }

  depends_on = [kubernetes_network_policy_v1.smelt_db_backup]
}

# --- /storage apps, from the newest hourly ZFS snapshot -----------------------

module "storage_apps" {
  source       = "./job"
  name         = "storage-apps"
  namespace    = kubernetes_namespace_v1.backup.metadata.0.name
  schedule     = "30 1 * * *"
  restic_env   = local.restic_env
  restic_image = local.restic_image

  node_selector = { "kubernetes.io/hostname" = "homelab" }
  volumes = [
    # HostToContainer: .zfs/snapshot/<name> is automounted on the host when
    # first read, and has to propagate into the pod.
    { name = "storage", mount_path = "/storage", host_path = "/storage", mount_propagation = "HostToContainer" },
  ]

  # Staged into /backup/storage/<path> so every run backs up the same paths
  # (restic finds its parent snapshot), whatever the ZFS snapshot is called;
  # the snapshot's name is the restic tag.
  script = <<-EOT
    snap=$(ls -1 /storage/.zfs/snapshot | grep -E '^auto-hourly-[0-9]+$' | sort | tail -n 1)
    [ -n "$snap" ] || { echo "no auto-hourly snapshot" >&2; exit 1; }
    root=/storage/.zfs/snapshot/$snap
    echo "from $root"
    %{for path, excl in local.storage_paths~}
    mkdir -p /backup/storage/${path}
    (cd "$root/${path}" && tar -cf - ${excl} .) | tar -xf - -C /backup/storage/${path}
    %{endfor~}
    du -sh /backup/storage/*
    bk --tag "zfs:$snap" /backup/storage
  EOT
}

# --- prowlarr: on Longhorn, not /storage --------------------------------------

module "prowlarr" {
  source       = "./job"
  name         = "prowlarr"
  namespace    = "arr"
  schedule     = "40 1 * * *"
  restic_env   = local.restic_env
  restic_image = local.restic_image

  pod_affinity = { name = "prowlarr" }
  volumes = [
    { name = "config", mount_path = "/config", pvc = "prowlarr-config-longhorn", read_only = false },
  ]
  env = { EXCL = "--exclude=./logs --exclude=./Backups --exclude=./Sentry --exclude=./lost+found --exclude=./prowlarr.pid" }
  prepare = [{
    name    = "sqlite"
    image   = local.sqlite_image
    command = ["/bin/sh", "-c", "${local.stage_sqlite}\nstage_sqlite /config /backup/prowlarr prowlarr.db"]
  }]
  script = "bk /backup/prowlarr"
}

# --- srvr ----------------------------------------------------------------------

module "srvr" {
  source       = "./job"
  name         = "srvr"
  namespace    = "srvr"
  schedule     = "45 1 * * *"
  restic_env   = local.restic_env
  restic_image = local.restic_image

  volumes = [
    { name = "data", mount_path = "/data", pvc = "srvr-data-srvr-0", read_only = false },
  ]
  prepare = [{
    name    = "sqlite"
    image   = local.sqlite_image
    command = ["/bin/sh", "-c", "${local.stage_sqlite}\nstage_sqlite /data /backup/srvr data.db"]
  }]
  script = "bk /backup/srvr"
}

# --- monitoring ---------------------------------------------------------------

module "alertmanager" {
  source       = "./job"
  name         = "alertmanager"
  namespace    = "monitoring"
  schedule     = "0 2 * * *"
  restic_env   = local.restic_env
  restic_image = local.restic_image

  pod_affinity = { name = "alertmanager" }
  volumes = [
    { name = "data", mount_path = "/alertmanager", pvc = "alertmanager-data" },
  ]
  script = "bk /alertmanager"
}

module "tempo" {
  source       = "./job"
  name         = "tempo"
  namespace    = "monitoring"
  schedule     = "10 2 * * *"
  restic_env   = local.restic_env
  restic_image = local.restic_image

  volumes = [
    { name = "data", mount_path = "/var/tempo", pvc = "tempo-data" },
  ]
  # Blocks only: wal/ and the generator's state are rebuilt on start.
  script = "retry3 bk /var/tempo/blocks"
}

module "grafana" {
  source       = "./job"
  name         = "grafana"
  namespace    = "monitoring"
  schedule     = "20 2 * * *"
  restic_env   = local.restic_env
  restic_image = local.restic_image

  tolerate_xavier = true
  volumes = [
    { name = "data", mount_path = "/var/lib/grafana", pvc = "grafana-data-xavier" },
  ]
  env = { EXCL = "--exclude=./plugins --exclude=./grafana.db.bak-* --exclude=./csv --exclude=./pdf" }
  prepare = [{
    name    = "sqlite"
    image   = local.sqlite_image
    command = ["/bin/sh", "-c", "${local.stage_sqlite}\nstage_sqlite /var/lib/grafana /backup/grafana grafana.db"]
  }]
  script = "bk /backup/grafana"
}

# Live TSDB, not a snapshot (--web.enable-admin-api stays off, SME-922).
# Finished blocks never change; wal/ and chunks_head/ (the last ~2-3h) are
# skipped, as are blocks being written or deleted (*.tmp-for-*). Always the
# same path, so restic skips unchanged blocks by mtime and size instead of
# re-reading 268G. --compression off: chunks are already compressed, and
# xavier's Carmel cores are slow. A block compacted away mid-run is exit 3:
# retried once.
module "prometheus" {
  source       = "./job"
  name         = "prometheus"
  namespace    = "monitoring"
  schedule     = "30 2 * * *"
  restic_env   = local.restic_env
  restic_image = local.restic_image

  tolerate_xavier         = true
  active_deadline_seconds = 24 * 3600
  volumes = [
    { name = "data", mount_path = "/prometheus", pvc = "prometheus-storage-prometheus-0" },
  ]
  requests = { cpu = "100m", memory = "256Mi" }
  limits   = { cpu = "1", memory = "2Gi" }
  script   = <<-EOT
    run() {
      nice -n 19 restic backup --host prometheus --retry-lock 1h --compression off \
        --exclude /prometheus/wal --exclude /prometheus/chunks_head \
        --exclude '/prometheus/*.tmp-for-*' --exclude /prometheus/lock \
        --exclude /prometheus/queries.active \
        /prometheus
    }
    retry3 run
  EOT
}
