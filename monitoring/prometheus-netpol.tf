# Who may connect to the prometheus pods (SME-937). The remote-write
# receiver (--web.enable-remote-write-receiver, prometheus.tf) shares :9090
# with every read, so without this any pod in the cluster -- the ARC runners
# included -- could push or overwrite the series alerts read.
#
# Selecting the pods puts them in default-deny for ingress; these two rules
# are the whole allow-list:
#
#   1. the monitoring namespace, every port: Tempo's metrics-generator
#      remote-write (config/tempo.yaml), Grafana (however its Prometheus
#      datasource is set up), the self-scrape, and the rules-sidecar's
#      :8080.
#   2. srvr, smelt-park and kube-system, :9090/TCP only: srvr's
#      PROMETHEUS_URL (srvr/main.tf), smelt's Deployer seat reading from its
#      smelt-park sandbox, and k3s's packaged Traefik (kube-system, see
#      certmanager/main.tf's HelmChartConfig) serving both ingresses. The
#      namespace rather than a Traefik pod label: k3s owns that chart's
#      labels, and a wrong narrow selector would black out every external
#      read; the ingress check after apply tests it.
#
# A blocked client gets "Connection refused" at once (about 2 ms), not a
# timeout: kube-router REJECTs the SYN rather than dropping it. That refusal
# is the enforced result, but alone it can't tell this policy from a closed
# port, so a probe of it needs a control: the same probe with no policy (or
# with it removed) must connect. The kubelet's probes come from the node and
# kube-router admits node-local traffic, so the rules-sidecar's probes are
# unaffected.
#
# A brand-new pod can fail to connect for a few seconds even from an allowed
# namespace, most likely kube-router's lag adding new pod IPs to its allow
# ipsets (a curl probe pod in monitoring printed "Could not connect" right
# after it started, and got 200 after a 15 s sleep). Long-running callers
# won't notice; a short-lived Job or CronJob that calls Prometheus as soon
# as it starts should retry, or wait a few seconds first.
#
# Not closed: smelt-park's sandbox pods can still write, since one port can't
# tell a read from a write and the Deployer seat must keep reading.
# SME-63 (sandbox egress) owns that residual.
#
# Enforcement is k3s's embedded kube-router policy controller; a server
# started with --disable-network-policy, or a CNI swap, makes this inert
# (fail-open to the old exposure). SME-937's enforcement probe runs after
# the apply and is recorded on that ticket.
resource "kubernetes_network_policy_v1" "prometheus_9090" {
  metadata {
    name      = "prometheus-9090"
    namespace = kubernetes_namespace.monitoring.metadata.0.name
  }

  spec {
    pod_selector {
      match_labels = {
        name = "prometheus"
      }
    }
    policy_types = ["Ingress"]

    ingress {
      from {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = kubernetes_namespace.monitoring.metadata.0.name
          }
        }
      }
    }

    ingress {
      from {
        namespace_selector {
          match_expressions {
            key      = "kubernetes.io/metadata.name"
            operator = "In"
            values   = ["srvr", "smelt-park", "kube-system"]
          }
        }
      }
      ports {
        port     = "9090"
        protocol = "TCP"
      }
    }
  }
}
