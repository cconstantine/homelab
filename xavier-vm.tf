# xavier-vm is the k3s agent in a Firecracker VM on the Xavier (8 slow
# Carmel cores, no GPU). It's there for the arm runners and smelt sandboxes,
# so other pods should go elsewhere when they can -- except what's moved here
# on purpose to free the amd64 nodes: the smelt server, and Prometheus and
# Grafana (2026-12-25), which tolerate the taint below and pin themselves here.
#
# Unlike ryzen's NoSchedule, PreferNoSchedule is a soft taint: the scheduler
# ranks this node last, but still uses it when it's the only node that fits
# (the arm runners, or a pod that doesn't fit anywhere else). A pod that
# tolerates homelab/vm=firecracker opts in without the penalty. Running pods
# aren't moved, and DaemonSets aren't affected.
resource "kubernetes_node_taint" "xavier_vm" {
  metadata {
    name = "xavier-vm"
  }
  # Its own server-side-apply manager, as with ryzen's taint
  # (amd-device-plugin/main.tf), so applying it can't drop other node fields.
  field_manager = "terraform-xavier-vm-taint"
  taint {
    key    = "homelab/vm"
    value  = "firecracker"
    effect = "PreferNoSchedule"
  }
}

# sysbox-runc: sysbox-ce 0.7.2 is installed by hand in the xavier-vm guest
# (apt .deb, plus fuse3), and k3s's containerd gets the handler from
# /var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.tmpl there. No other
# node has it, so the RuntimeClass's scheduling pins its pods to xavier-vm and
# tolerates the taint above. Pods also need hostUsers: false: sysbox under
# containerd only runs in a pod user namespace.
#
# kubectl_manifest because kubernetes_runtime_class_v1 has no scheduling block.
resource "kubectl_manifest" "sysbox_runtime_class" {
  yaml_body = yamlencode({
    apiVersion = "node.k8s.io/v1"
    kind       = "RuntimeClass"
    metadata = {
      name = "sysbox-runc"
    }
    handler = "sysbox-runc"
    scheduling = {
      nodeSelector = {
        "kubernetes.io/hostname" = "xavier-vm"
      }
      tolerations = [{
        key      = "homelab/vm"
        operator = "Equal"
        value    = "firecracker"
        effect   = "PreferNoSchedule"
      }]
    }
  })
}
