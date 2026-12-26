# Cluster backups (backup-plan.md). Everything lands in storage/backups on
# homelab: ZFS snapshots of /storage, and one restic repo served by an
# append-only rest-server. Jobs that read a PVC run in that PVC's namespace
# (job/); the rest run here.
resource "kubernetes_namespace_v1" "backup" {
  metadata {
    name = "backup"
  }
}
