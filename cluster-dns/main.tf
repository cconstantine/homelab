# Cluster DNS: send the LAN zone to the router on its own, health-checked
# (SME-855 C2 + C3, delivered by SME-998).
#
# k3s v1.34.6+k3s1 ships CoreDNS as a plain manifest
# (/var/lib/rancher/k3s/server/manifests/coredns.yaml), not a Helm chart, so
# there is no HelmChartConfig to tune it with. Its Corefile imports
# /etc/coredns/custom/*.server outside the `.:53` block and *.override inside
# it, from this ConfigMap, which the Deployment mounts optional: true. k3s
# never manages coredns-custom (it carries no k3s addon owner), so its
# manifest controller neither rewrites nor prunes it.
#
# lan.server: a `lan` zone server block. CoreDNS routes a query to the server
# whose zone is the longest suffix match, so *.lan stays on the router even
# once `.` gains a public fallback upstream (C1, a node-side change: see the
# PR that added this file). failfast_all_unhealthy_upstreams answers SERVFAIL
# at once while the router is silent, instead of every lookup waiting out
# forward's read timeout; health_check 5s keeps the probe light on a router
# that is already struggling.
#
# The Corefile's `reload` plugin watches the main Corefile only, so after the
# first apply restart CoreDNS to load the import:
#   kubectl -n kube-system rollout restart deploy/coredns
resource "kubernetes_config_map_v1" "coredns_custom" {
  metadata {
    name      = "coredns-custom"
    namespace = "kube-system"
  }

  data = {
    "lan.server" = <<-EOT
      lan:53 {
          errors
          cache 30
          forward . 192.168.8.1 {
              health_check 5s
              max_fails 2
              failfast_all_unhealthy_upstreams
          }
      }
    EOT
  }
}
