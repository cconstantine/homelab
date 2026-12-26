# Cluster backups

First pass, 2026-12-25. Everything lands on homelab's `storage` pool, which is
treated as safe for now; off-site copies (`zfs send` of `storage/backups`, or
`restic copy` to a remote repo) are a separate project.

Backups here guard against more than a dead disk: deletion (`rm -rf`, a bad
apply, a deleted PVC), an app corrupting its own data, anything with write
access to a volume, and finding out late. So everything is versioned, kept
apart from the live data, and can't be deleted by the jobs that write it.

Code: `backup/` (module), `backup.tf`, alerts in
`monitoring/config/rules.yml` (group `backups`).

## Layers

1. **ZFS snapshots** (`backup/zfs.tf`), hourly CronJob `backup/zfs-snapshots`:
   - `storage`: hourly ×24, daily ×14. Covers everything on /storage,
     media included.
   - `storage/backups`: daily ×30, monthly ×6. Protects the restic repo.

   Names are `<dataset>@auto-<hourly|daily|monthly>-<stamp>`; pruning only
   ever destroys names of that form. Snapshots can't be deleted over NFS or
   from a pod without root on homelab. `storage` is one dataset, so churn in
   downloads and the registry is pinned for up to 14 days.

2. **restic repo** (`backup/repo.tf`): `/storage/backups/restic/cluster`,
   served by `backup/rest-server` in `--append-only` mode. Jobs can add
   snapshots but can't delete or overwrite anything. Only `backup/restic-prune`
   (Sundays 12:00) removes data. It opens the repo on disk, keeps 14 daily,
   8 weekly and 12 monthly snapshots per host, then reads back 5% of the data.

   `storage/backups` is its own dataset: `/etc/exports` shares `/storage` to
   every host (`no_root_squash`), but without `crossmnt`/`nohide` nfsd doesn't
   cross into a child filesystem. The dataset Job fails if that ever changes.

**The repo password** is in the `backup/restic-local-repo` Secret, and in every
`backup-*-restic` Secret:

    kubectl get secret -n backup restic-local-repo \
      -o jsonpath='{.data.RESTIC_PASSWORD}' | base64 -d; echo

Keep a copy in the password manager. The k3s datastore is itself in this
repo, so without an outside copy a lost cluster means a locked repo.

## Jobs

Each job is a CronJob `backup-<name>` and restic host `<name>`.

| Job | Namespace | When | What |
|---|---|---|---|
| cluster | backup | 01:00 | k3s `state.db` (sqlite3 `.backup`), `token`, `tls/`, `cred/`; the TF state Secret as host `cluster-tfstate` |
| smelt-db | backup | every 6h at :15 | plain `pg_dump` streamed into restic as `/smelt.sql` |
| storage-apps | backup | 01:30 | from the newest `storage@auto-hourly-*`: loki, jellyfin/config, sonarr, radarr, qbittorrent, frigate/config, pihole; staged at `/backup/storage/<path>`, tagged `zfs:<snapshot>` |
| prowlarr | arr | 01:40 | Longhorn `prowlarr-config-longhorn`, `prowlarr.db` via `.backup` |
| srvr | srvr | 01:45 | `data.db` via `.backup` |
| alertmanager | monitoring | 02:00 | `/alertmanager` (silences, notification log) |
| tempo | monitoring | 02:10 | `/var/tempo/blocks` |
| grafana | monitoring | 02:20 | `grafana.db` via `.backup`, plus `alerting/` |
| prometheus | monitoring | 02:30 | the live TSDB minus `wal/`, `chunks_head/` and `*.tmp-for-*`: a restore loses the last ~2-3h |
| restore-test | backup | 1st of the month, 13:00 | see below |

Not backed up: media (ZFS snapshots only), the registry, downloads, sccache,
Docker and CI caches, llama-cpp models, claude-park and every workspace or
sandbox volume.

Retention: Prometheus 365d, Loki 365d, Tempo 30d.

## Alerts

- `BackupStale`: a `backup-*` job's last scheduled success was more than 26h
  ago.
- `BackupNeverSucceeded`: a `backup-*` job has never succeeded 26h after
  creation. Runs made by hand (`kubectl create job --from=cronjob/...`) don't
  set `lastSuccessfulTime`.
- `ZfsSnapshotsStale` (3h), `ResticPruneStale` (8d),
  `BackupRestoreTestStale` (32d).

## Restore test

`backup/backup-restore-test`, monthly. It restores, through rest-server like
any client, and fails if any check fails:

- `integrity_check` on the k3s datastore and on sonarr's and prowlarr's DBs;
  the TF state export is the Secret.
- the newest Prometheus block, then `promtool tsdb analyze`.
- the latest smelt dump, loaded into a throwaway Postgres, then a check that
  its tables have rows.

Run it by hand: `kubectl create job -n backup --from=cronjob/backup-restore-test restore-test-$(date +%s)`.

## Restoring

### A restic shell

Any pod in `backup`, `monitoring`, `srvr` or `arr` labelled
`homelab/backup-client=true` can reach rest-server. Each job's Secret holds
the repo settings:

    kubectl run -n backup restic --rm -it --restart=Never \
      --image=restic/restic:0.19.1 --labels=homelab/backup-client=true \
      --overrides='{"spec":{"containers":[{"name":"restic","image":"restic/restic:0.19.1","stdin":true,"tty":true,"command":["sh"],"envFrom":[{"secretRef":{"name":"backup-cluster-restic"}}]}]}}'
    # then: restic snapshots [--host <name>]; restic ls latest --host <name>

If the cluster is down, use the repo on disk as root on homelab, with a restic
binary and the password from the password manager:

    RESTIC_REPOSITORY=/storage/backups/restic/cluster restic snapshots

### Files from a ZFS snapshot

Read-only, at `/storage/.zfs/snapshot/<name>/<path>` on homelab. Stop the app
first, then copy files back. Don't `zfs rollback`: it rolls back all of
`storage`.

### /storage apps (storage-apps)

Scale the app to 0. Restore with
`restic restore latest --host storage-apps --include /backup/storage/<path> --target /tmp/r`
from a pod with `/storage` mounted, or on homelab. Replace the directory's
contents, keeping each DB together with its `-wal`/`-shm`. Fix ownership:
the arr apps are 1000, loki is 10001, jellyfin, frigate and pihole are root.
Then scale back up.

### SQLite jobs (prowlarr, srvr, grafana)

Scale the app to 0. In a pod mounting the PVC, restore
`/backup/<job>/` and replace the DB, deleting the old `-wal` and `-shm`.
Then scale back up.

### smelt-db

Stop smelt, then restore into an empty database:

    restic dump latest --host smelt-db /smelt.sql \
      | psql -h smelt-db.smelt-park.svc.cluster.local -U postgres -d smelt -v ON_ERROR_STOP=1

### Prometheus

Scale `monitoring/prometheus` to 0. In a pod mounting
`prometheus-storage-prometheus-0` at `/prometheus`, run
`restic restore latest --host prometheus --target /`. Then scale back up.
The `wal/` isn't in the backup, so up to the last 2-3h before the backup is
missing.

### k3s datastore (homelab)

From the repo on disk, since the cluster is down. Stop k3s, then move
`/var/lib/rancher/k3s/server/db` aside. Restore `--host cluster` and put
`db/state.db`, `token`, `tls/` and `cred/` back under
`/var/lib/rancher/k3s/server/`. Start k3s.

### Terraform state

    restic dump latest --host cluster-tfstate /tfstate-default-state.json \
      | jq -r .data.tfstate | base64 -d | gunzip > restored.tfstate
    terraform state push restored.tfstate   # check its serial and lineage first

## Cleanup done

On 2026-12-26, after the first restore test passed:

- Deleted `/storage/prometheus` (268G), the homelab copy from before
  Prometheus moved to xavier-vm, and dropped its `prometheus-local-data` PV
  from Terraform.
- Deleted `/storage/prometheus_snapshot` (104G), an admin snapshot from
  2024-09-02 with metrics for 2023-09-01..2024-09-02. It was older than the
  live TSDB's 365 days, so those metrics are gone; that was intended.
- Dropped the old `grafana-data` PVC on homelab from Terraform; local-path
  deleted its data. Deleted `grafana.db.bak-10.1.9`
  from `grafana-data-xavier`.
- Deleted `/storage/arr/prowlarr` and dropped its `prowlarr-config` PV/PVC
  from Terraform. They were the Longhorn move's rollback.

The ZFS snapshots of `storage` hold the deleted files (~370G) for up to 14
more days, so that space comes back as they expire.
