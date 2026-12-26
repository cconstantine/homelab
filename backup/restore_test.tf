# Monthly restore test (backup-plan.md §6): restores from the repo, through
# rest-server like any client, and checks what comes back. Any check failing
# fails the job; BackupRestoreTestStale alerts when none has passed in 32d.
#
#   1. sqlite: the k3s datastore, sonarr's DB (from the ZFS-snapshot copy,
#      WAL and all) and prowlarr's: PRAGMA integrity_check on each; the TF
#      state export parses as a Secret.
#   2. prometheus: the newest TSDB block, then promtool tsdb analyze on it.
#   3. main: the latest smelt-db dump into a throwaway Postgres, then a
#      sanity check that the tables came back with rows.
#
# Everything goes to the pod's /backup emptyDir on homelab and is gone when
# the pod is.

module "restore_test" {
  source       = "./job"
  name         = "restore-test"
  namespace    = kubernetes_namespace_v1.backup.metadata.0.name
  schedule     = "0 13 1 * *"
  restic_env   = local.restic_env
  restic_image = local.restic_image
  image        = local.postgres_image

  node_selector           = { "kubernetes.io/hostname" = "homelab" }
  staging_size            = "60Gi"
  active_deadline_seconds = 6 * 3600
  limits                  = { memory = "2Gi" }

  prepare = [
    {
      name  = "sqlite"
      image = local.sqlite_image
      command = ["/bin/sh", "-c", <<-EOT
        set -eu
        export PATH=/tools:$PATH
        r=/backup/sqlite
        check() {
          out=$(sqlite3 "$1" 'PRAGMA integrity_check')
          [ "$out" = ok ] || { echo "FAIL integrity_check $1: $out" >&2; exit 1; }
          echo "ok   $1 ($(du -h "$1" | cut -f1))"
        }
        restic restore latest --host cluster --target $r --include /backup/k3s/db
        check $r/backup/k3s/db/state.db
        restic restore latest --host storage-apps --target $r \
          --include '/backup/storage/arr/sonarr/config/sonarr.db*'
        check $r/backup/storage/arr/sonarr/config/sonarr.db
        restic restore latest --host prowlarr --target $r --include /backup/prowlarr/prowlarr.db
        check $r/backup/prowlarr/prowlarr.db
        restic dump latest --host cluster-tfstate /tfstate-default-state.json > $r/tfstate.json
        grep -q '"name": "tfstate-default-state"' $r/tfstate.json \
          || { echo "FAIL tfstate export isn't the Secret" >&2; exit 1; }
        echo "ok   tfstate-default-state.json ($(du -h $r/tfstate.json | cut -f1))"
        rm -rf $r
      EOT
      ]
    },
    {
      name  = "prometheus"
      image = "prom/prometheus:v3.8.0" # promtool, same version as the server
      command = ["/bin/sh", "-c", <<-EOT
        set -eu
        export PATH=/tools:$PATH
        r=/backup/prom
        blk=$(restic ls latest --host prometheus /prometheus \
          | grep -E '^/prometheus/01[0-9A-Z]{24}$' | sort | tail -n 1)
        [ -n "$blk" ] || { echo "FAIL no block in the latest prometheus snapshot" >&2; exit 1; }
        restic restore latest --host prometheus --target $r --include "$blk"
        promtool tsdb analyze $r/prometheus "$${blk##*/}" | head -n 20
        echo "ok   prometheus block $${blk##*/}"
        rm -rf $r
      EOT
      ]
    },
  ]

  script = <<-EOT
    pg=/backup/pg
    mkdir -p $pg && chown postgres:postgres $pg
    gosu postgres initdb -D $pg -U postgres --auth=trust >/dev/null
    gosu postgres pg_ctl -D $pg -w -l /backup/pg.log \
      -o "-c listen_addresses='' -c unix_socket_directories=/tmp" start
    q() { psql -h /tmp -U postgres -v ON_ERROR_STOP=1 -qtA "$@"; }
    q -d postgres -c 'CREATE DATABASE smelt'
    restic dump latest --host smelt-db /smelt.sql | q -d smelt -f - >/dev/null
    tables=$(q -d smelt -c "SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public'")
    rows=$(q -d smelt -c "SELECT coalesce(sum(n_live_tup), 0) FROM pg_stat_user_tables")
    echo "smelt-db restored: $tables tables, $rows rows"
    q -d smelt -c "SELECT relname || ': ' || n_live_tup FROM pg_stat_user_tables ORDER BY n_live_tup DESC LIMIT 5"
    [ "$tables" -gt 0 ] && [ "$rows" -gt 0 ] || { echo "FAIL smelt-db restored empty" >&2; exit 1; }
    gosu postgres pg_ctl -D $pg -w stop >/dev/null
    echo "ok   smelt-db"
  EOT
}
