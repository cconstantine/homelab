# Node-to-node ping mesh ("netmesh"): every node pings every other node once
# a second, so "is the LAN stalling between nodes?" has data behind it.
#
# Two meshes, same prober (smokeping_prober, as in smokeping.tf):
#
#   host  hostNetwork pods pinging each node's LAN IP (InternalIP). Tests the
#         physical network only: NIC -> cable/Wi-Fi -> switch -> NIC.
#   pod   ordinary pods pinging each other node's cni0 address (the .1 of its
#         podCIDR). The echo goes pod -> veth -> flannel.1 VXLAN -> LAN ->
#         remote flannel.1 -> remote cni0, i.e. the overlay path pod traffic
#         takes, minus the last bridge->veth hop into a remote pod. Pod IPs
#         change on every restart and the prober takes a fixed target list,
#         so cni0 is the stable stand-in.
#
# Reading the two together: both stall -> the LAN; only `pod` stalls ->
# flannel/VXLAN/conntrack on the nodes; neither -> not the network.
#
# The target list is read from the cluster at plan time, so a node that joins
# needs an apply before it is probed (and probes others). Each prober drops
# its own address from the list. Prometheus scrapes both through the `netmesh`
# job (config/prometheus.yml), which adds `mesh` and `source_node`; the
# netmesh rules in config/rules.yml map the pinged `ip` to `target_node` and
# hold the loss/latency series and alerts that the "Node network mesh"
# dashboard reads.

data "kubernetes_nodes" "all" {}

locals {
  netmesh_nodes = data.kubernetes_nodes.all.nodes

  netmesh_host_targets = sort(flatten([
    for n in local.netmesh_nodes : [
      for a in n.status[0].addresses : a.address if a.type == "InternalIP"
    ]
  ]))

  # 10.42.N.0/24 -> 10.42.N.1 (cni0 on that node).
  netmesh_pod_targets = sort([
    for n in local.netmesh_nodes : cidrhost(n.spec[0].pod_cidr, 1)
    if n.spec[0].pod_cidr != ""
  ])

  # Fine at the low end for a LAN (~0.1-1 ms) and out to multi-second stalls:
  # a reply that comes back late is recorded at its real latency, one that
  # never comes back counts as loss.
  netmesh_buckets = "0.0001,0.0002,0.0005,0.001,0.002,0.005,0.01,0.02,0.05,0.1,0.25,0.5,1,2,5,10"

  netmesh = {
    host = {
      host_network = true
      targets      = local.netmesh_host_targets
      # The node's own LAN IP.
      self_ip = "$HOST_IP"
    }
    pod = {
      host_network = false
      targets      = local.netmesh_pod_targets
      # This node's cni0: the pod's own IP with the last octet set to 1
      # (podCIDRs are /24 here).
      self_ip = "$${POD_IP%.*}.1"
    }
  }
}

resource "kubernetes_daemonset" "netmesh" {
  for_each = local.netmesh

  metadata {
    name      = "netmesh-${each.key}"
    namespace = kubernetes_namespace.monitoring.metadata.0.name
  }
  wait_for_rollout = false

  spec {
    selector {
      match_labels = {
        app  = "netmesh"
        mesh = each.key
      }
    }
    template {
      metadata {
        labels = {
          app  = "netmesh"
          mesh = each.key
        }
      }
      spec {
        host_network = each.value.host_network
        # Every node, whatever it's tainted with (ryzen's dedicated=strata,
        # xavier-vm's homelab/vm): a node the mesh skips is a blind spot.
        toleration {
          operator = "Exists"
        }
        termination_grace_period_seconds = 5

        container {
          name  = "prober"
          image = "quay.io/superq/smokeping-prober:v0.12.0"

          command = ["/bin/sh", "-c", <<-EOT
            self="${each.value.self_ip}"
            set --
            for t in $TARGETS; do [ "$t" = "$self" ] || set -- "$@" "$t"; done
            echo "netmesh-${each.key}: self=$self targets=$*"
            exec smokeping_prober \
              --web.listen-address=:9375 \
              --ping.interval=1s \
              --buckets=${local.netmesh_buckets} \
              "$@"
          EOT
          ]

          env {
            name  = "TARGETS"
            value = join(" ", each.value.targets)
          }
          env {
            name = "HOST_IP"
            value_from {
              field_ref {
                field_path = "status.hostIP"
              }
            }
          }
          env {
            name = "POD_IP"
            value_from {
              field_ref {
                field_path = "status.podIP"
              }
            }
          }

          port {
            name           = "metrics"
            container_port = 9375
            protocol       = "TCP"
          }

          resources {
            requests = {
              cpu    = "250m"
              memory = "32Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
        }
      }
    }
  }
}
