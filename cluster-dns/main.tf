# Cluster DNS: keep the router's own zones on the router, and give every other
# lookup a public fallback that takes traffic only while the router is failing
# (SME-855, delivered by SME-998).
#
# k3s v1.34.6+k3s1 ships CoreDNS as a plain manifest
# (/var/lib/rancher/k3s/server/manifests/coredns.yaml), not a Helm chart, so
# there is no HelmChartConfig to tune it with. Its Corefile imports
# /etc/coredns/custom/*.server outside the `.:53` block and *.override inside
# it, from this ConfigMap, which the Deployment mounts optional: true. k3s
# never manages coredns-custom (it carries no k3s addon owner), so its
# manifest controller neither rewrites nor prunes it.
#
# lan.server and homelab.server: one server block per router zone. CoreDNS
# routes a query to the server whose zone is the longest suffix match, so
# *.lan and *.homelab (grafana, pihole, prometheus, jellyfin: names only the
# router knows; 1.1.1.1 answers NXDOMAIN for them) always go to the router,
# never to the public fallback. failfast_all_unhealthy_upstreams answers
# SERVFAIL at once while the router is marked down, instead of every lookup
# waiting out forward's timeouts; health_check 5s keeps the probe light on a
# router that is already struggling. `prometheus :9153` puts the zones on the
# shared metrics listener, so coredns_dns_requests_total shows them.
#
# lan-reverse.server does the same for PTR lookups of 192.168.x.x: without it
# they fall through k3s's `kubernetes ... fallthrough in-addr.arpa` to the
# public fallback whenever the router fails, leaking private PTR queries to
# 1.1.1.1. Pod addresses are 10.42.x (live kube_pod_info) and not under it;
# the nodes and hostNetwork pods (node-exporter) sit on 192.168.8.x, whose
# PTRs the router now answers instead of the `hosts` plugin (k3s's NodeHosts)
# or the kubernetes plugin.
#
# While the router is down, `<name>.lan` lookups answer SERVFAIL. A pod whose
# search path still holds `lan` (kubelet copies it from the node's resolv.conf;
# ndots:5 tries the search domains first) then fails every lookup that must
# fall through to the bare name if its libc is musl (Alpine): external names,
# and cluster FQDNs with fewer than 5 dots. musl stops at the first SERVFAIL
# and never asks the bare name; a short service name that an earlier search
# domain answers still resolves. glibc goes on. So removing `lan` from
# every node's search domains is required for musl workloads to ride out a
# router outage; this ConfigMap can't do it (SME-998, homelab#13 review M).
#
# fallback.override: a `forward .` imported into the `.:53` block ahead of
# k3s's own `forward . /etc/resolv.conf`. CoreDNS chains several forward
# stanzas in order and the first whose zone matches answers, so this one takes
# every query and k3s's line is never reached: the nodes' resolv.conf no
# longer decides the cluster's upstreams. `policy sequential` tries the router
# first every time; 1.1.1.1 is asked only when the router fails a query or is
# marked down by its health check. `failover SERVFAIL` also sends a query on
# to 1.1.1.1 when the router is up but answers it SERVFAIL (without it, a
# reachable router's SERVFAIL is final). Verified in throwaway coredns 1.14.2
# containers with k3s's Corefile: see the PR that added this text.
#
# No restart is needed after an apply: the Corefile's `reload` plugin hashes
# the imported files too and reloads within about a minute of the ConfigMap
# change reaching the pods (`Reloading complete` in the CoreDNS log).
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
          prometheus :9153
          forward . 192.168.8.1 {
              health_check 5s
              max_fails 2
              failfast_all_unhealthy_upstreams
          }
      }
    EOT

    "homelab.server" = <<-EOT
      homelab:53 {
          errors
          cache 30
          prometheus :9153
          forward . 192.168.8.1 {
              health_check 5s
              max_fails 2
              failfast_all_unhealthy_upstreams
          }
      }
    EOT

    "lan-reverse.server" = <<-EOT
      168.192.in-addr.arpa:53 {
          errors
          cache 30
          prometheus :9153
          forward . 192.168.8.1 {
              health_check 5s
              max_fails 2
              failfast_all_unhealthy_upstreams
          }
      }
    EOT

    "fallback.override" = <<-EOT
      forward . 192.168.8.1 1.1.1.1 {
          policy sequential
          failover SERVFAIL
          health_check 5s
          max_fails 2
      }
    EOT
  }
}
