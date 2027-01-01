locals {
  runner_node_arch = {
    amd64 = "amd64"
    arm64 = "arm64"
    armv7 = "arm64"
  }

  runner_targets = merge(
    { for p in var.runner_platforms : p => {
      github_config_url    = "https://github.com/twinkle-astronomy/srvr"
      github_config_secret = "arc-github-pat"
      platform             = p
      host_storage         = null
      dind_resources       = null
      min_runners          = 1
      max_runners          = 1
    } },
    # One runner per smelt CI job, so the jobs run side by side and each
    # keeps a cache of its own; ci.yml names them. Docker storage and the CI
    # build cache (see ci_storage_path) are on the node's own disk rather than
    # local-path PVCs: those live on homelab's SATA SSD with the rest of k3s,
    # which smelt's tests kept 95-100% busy. This path is on the node's root
    # disk, and every runner needs its own: two dockerds can't share one.
    # Except on homelab, whose 250G root couldn't hold them: there both paths
    # are bind mounts of /var/lib/arc-runner/smelt{,-browser}, an ext4 zvol
    # (storage/arc-runner, sync=disabled) on the storage pool, set up by hand
    # in /etc/fstab, and k3s.service.d/arc-runner-storage.conf makes k3s wait
    # for them so a hostPath never lands on / (2026-11-27).
    #
    # A runner may land on any of `nodes`; each keeps its own copy of the
    # cache at the same path, so a run builds on whatever that node's last
    # run left (a node's first run starts cold). Not shared over the
    # network: target/ is 20-60GB of small files cargo stats, and Docker's
    # storage can't live on NFS -- whose only server here is homelab anyway.
    #
    # dind_resources reserve what a job's containers (the cargo build,
    # Postgres, a nested k3s) use, which run in the dind container's cgroup
    # (see nested_dockerd). Measured over the fortnight to 2026-11-19, from
    # the jobs' own memory reports (SME-578) and cAdvisor: server's dind
    # peaked at 14.2GiB and ~5.9 cores, browser's at 13.3GiB and 2.6 cores
    # (its cargo build caps its jobs' memory, SME-575) -- against the old
    # 16Gi/14Gi limits that was 88% and 95%: memory includes the page cache
    # the builds want, and a cgroup that full makes every allocation compete
    # with reclaim. Anonymous-only, the peaks are under 5.5GiB each, so the
    # limits are headroom, not expectation. Requests were set at the working
    # set the jobs hold (12Gi/10Gi), but that let a server and a browser
    # runner share a 31GiB node whose limits (20Gi + 16Gi) don't fit it: on
    # 2026-12-11 the two jobs (13.8 + 13.0GiB) and a 4.1GiB dev pod
    # OOM-killed the browser job's dockerd on cachyos-x8664 (SME-1114). Both
    # then requested 16Gi (SME-1115), to keep them apart on a 31GiB node.
    # browser is back down to 8Gi (2026-12-25): its job no longer compiles
    # smelt's unit tests (SME-1114, SME-1257), and over the day to then its
    # pods peaked at 6.5GiB without page cache, server's at 15.1GiB (12.0GiB
    # once smelt-sandbox was its own crate, SME-1258). So the two can share a
    # 31GiB node again, 21.6GiB at those peaks, and leave no room there for a
    # Developer sandbox's request. browser's limit stays at 16Gi for the page
    # cache its build fills. SME-1260 sizes both sets again once the crate
    # split is done.
    # browser went from 8Gi to 5Gi on 2026-12-30: over the 4 days to then its
    # dind peaked at 4.4GiB without page cache (9.4GiB working set).
    # No CPU limit: a cold build uses every idle core.
    #
    # Runners exist only while jobs run (min 0), so the reservations are
    # held only then; a job waits about a minute for its pod. Up to three per
    # job, so three PRs can build at once (2026-11-25; was two). Runners
    # prefer a node with no other (podAntiAffinity below) but share one when
    # they must, each in a slot of its own (see nested_dockerd): two dockerds
    # can't share a directory. A second runner of one set on a node uses
    # slot-1, which starts cold and holds another cache's worth of disk. A
    # server and a browser runner (16Gi + 5Gi)
    # fit together on any of the nodes when no big sandbox is there; with
    # one on a 31GiB node, only a browser runner fits beside it, and the
    # rest wait for room.
    #
    # smelt has no arm64 runners: since SME-879 (2026-11-27) publish-images
    # cross-compiles its arm64 legs on these amd64 sets. The native
    # arc-runner-smelt-arm64 set on xavier-vm (SME-747) went with it.
    #
    # avoid lists nodes a runner goes to only when the rest are full: ryzen
    # runs Glimmer (ai/llama_cpp.tf), which slows down when its CPU is busy.
    #
    # Every entry spells out platform, nodes, avoid, max and dir: the map's entries
    # are unified to one object type, so a key left out arrives as null.
    { for name, r in {
      "smelt-amd64" = {
        platform = "amd64"
        # framework is the laptop, which leaves the network: a job running
        # there then just fails and can be re-run. Its first run there, and
        # each after it's been away a while, starts with a cold cache.
        # ryzen only when the others are full: see avoid.
        nodes = ["homelab", "system76", "cachyos-x8664", "framework", "ryzen"]
        avoid = ["ryzen"]
        max   = 3
        dir   = "/var/lib/arc-runner-smelt"
        resources = {
          requests = { cpu = "5", memory = "16Gi" }
          limits   = { memory = "20Gi" }
        }
      }
      "smelt-amd64-browser" = {
        platform = "amd64"
        nodes    = ["homelab", "system76", "cachyos-x8664", "framework", "ryzen"]
        avoid    = ["ryzen"]
        max      = 3
        dir      = "/var/lib/arc-runner-smelt-browser"
        resources = {
          requests = { cpu = "3", memory = "5Gi" }
          limits   = { memory = "16Gi" }
        }
      }
      # The per-crate jobs (ci.yml's `crate` matrix), which build and test one
      # crate; scripts/ci-changes-scan picks a crate's class. Measured per
      # crate on 2026-12-31: a cold build without sccache at
      # CARGO_BUILD_JOBS=4, then its tests, memory without page cache and
      # with the job's Postgres (and k3s where it has one):
      # - small, 12 crates: 1.3GiB at most, no k3s.
      # - medium, the other 12: 2.3-3.2GiB for most, 4.5GiB for smelt-turn
      #   and 5.8GiB for smelt-sandbox with its k3s.
      # Requests cover that and dockerd; the limits leave room for the page
      # cache. The builds average 2-3.5 cores and most tests about one, and
      # there's no CPU limit, so the CPU requests are only a floor.
      # Up to 8 small and 7 medium (2027-01-01; was 5 each): with the first
      # run's five of each going, the nodes had CPU and memory left to reserve
      # for about that many more. Keep each max at 10 or under: nested_dockerd
      # has 10 slots per node.
      # Each dir is inside smelt-amd64's, so on homelab it's on the same bind
      # mount and needs nothing set up by hand.
      "smelt-amd64-small" = {
        platform = "amd64"
        nodes    = ["homelab", "system76", "cachyos-x8664", "framework", "ryzen"]
        avoid    = ["ryzen"]
        max      = 8
        dir      = "/var/lib/arc-runner-smelt/small"
        resources = {
          requests = { cpu = "1", memory = "2Gi" }
          limits   = { memory = "6Gi" }
        }
      }
      "smelt-amd64-medium" = {
        platform = "amd64"
        nodes    = ["homelab", "system76", "cachyos-x8664", "framework", "ryzen"]
        avoid    = ["ryzen"]
        max      = 7
        dir      = "/var/lib/arc-runner-smelt/medium"
        resources = {
          requests = { cpu = "2", memory = "6Gi" }
          limits   = { memory = "12Gi" }
        }
      }
      } : name => {
      github_config_url    = "https://github.com/cconstantine/smelt"
      github_config_secret = "arc-github-pat-smelt"
      platform             = r.platform
      host_storage = {
        nodes = r.nodes
        avoid = r.avoid
        path  = r.dir
      }
      dind_resources = r.resources
      min_runners    = 0
      max_runners    = r.max
    } }
  )

  # dind's command on amd64, in place of the docker:dind entrypoint (taken
  # from smelt's docker/sandbox/start-dockerd.sh). A privileged container
  # shares the node's cgroup namespace here, so /sys/fs/cgroup is the node's
  # whole tree: the dind entrypoint, assuming a private one, moved every
  # process in the node's root cgroup into /init and enabled controllers at
  # the node's root, and dockerd then put a job's containers under /docker at
  # the node's root -- outside the pod, its requests and limits, and
  # Prometheus. This keeps dockerd and every container it starts inside the
  # dind container's own cgroup, and writes nowhere else. Runs as `sh -c
  # <this> start-dockerd <dockerd args>`.
  #
  # With SLOT_ROOT set (host_storage sets), it first claims a slot: the first
  # directory of $SLOT_ROOT, $SLOT_ROOT/slot-1, slot-2... whose lock no runner
  # on the node holds. The slot holds the runner's Docker storage and CI cache,
  # so runners of one set can share a node. dockerd inherits the lock (fd 9),
  # so it's held until the container's last process ends, however it ends.
  # /var/run/ci-slot tells the runner container which slot it has.
  nested_dockerd = <<-EOT
    set -eu
    if [ -n "$${SLOT_ROOT:-}" ]; then
      n=0
      while :; do
        slot=$SLOT_ROOT
        [ "$n" -eq 0 ] || slot=$SLOT_ROOT/slot-$n
        mkdir -p "$slot/docker" "$slot/ci-cache"
        exec 9>"$slot/.runner-lock"
        flock -n 9 && break
        n=$((n + 1))
        [ "$n" -lt 10 ] || { echo "no free slot in $SLOT_ROOT" >&2; exit 1; }
      done
      # The runner user writes the cache.
      chown 1001:1001 "$slot/ci-cache"
      mkdir -p /var/lib/docker
      mount --bind "$slot/docker" /var/lib/docker
      echo "$slot" > /var/run/ci-slot
      echo "claimed $slot"
    fi
    self=$(sed -n 's/^0:://p' /proc/self/cgroup)
    base=/sys/fs/cgroup$self
    mkdir -p "$base/dockerd"
    # cgroup v2: a cgroup whose children get controllers can't hold
    # processes itself, so move ours into a leaf first. Retried: an exec
    # probe can land a new process in $base between the move and the write.
    until {
      for pid in $(cat "$base/cgroup.procs"); do
        echo "$pid" > "$base/dockerd/cgroup.procs" 2>/dev/null || :
      done
      sed -e 's/ / +/g' -e 's/^/+/' < "$base/cgroup.controllers" > "$base/cgroup.subtree_control"
    } 2>/dev/null; do
      sleep 0.1
    done
    # As the dind entrypoint does; only this container's mount namespace.
    mount --make-rshared /
    exec dockerd --cgroup-parent="$self/docker" "$@"
  EOT

  # The set's directory on the node, mounted at the same path in the runner and
  # dind containers, so a job can bind-mount its cache (CI_CACHE_DIR, in the
  # runner's slot) into its own containers. Runners with host_storage get one.
  ci_storage_path = "/home/runner/ci-storage"

  # Which node a run landed on, for every runner container: smelt's CI prints
  # it and puts it in its test-time artifacts' names (SME-1230).
  node_env = [
    { name = "NODE_NAME", valueFrom = { fieldRef = { fieldPath = "spec.nodeName" } } },
    { name = "NODE_IP", valueFrom = { fieldRef = { fieldPath = "status.hostIP" } } },
  ]
}

resource "kubernetes_secret" "arc_github_pat" {
  metadata {
    name      = "arc-github-pat"
    namespace = kubernetes_namespace.arc_runners.metadata.0.name
  }

  data = {
    github_token = var.github_pat
  }
}

resource "kubernetes_secret" "arc_github_pat_smelt" {
  metadata {
    name      = "arc-github-pat-smelt"
    namespace = kubernetes_namespace.arc_runners.metadata.0.name
  }

  data = {
    github_token = var.github_pat_smelt
  }
}

# The controller and the listeners are small, always-on and not
# performance-critical, so they prefer xavier-vm (see xavier-vm.tf) and leave
# memory requests on the busier nodes. Only a preference: if xavier-vm drops
# off the network they reschedule elsewhere instead of waiting for it.
locals {
  prefer_xavier_vm = {
    tolerations = [{
      key      = "homelab/vm"
      operator = "Equal"
      value    = "firecracker"
      effect   = "PreferNoSchedule"
    }]
    affinity = {
      nodeAffinity = {
        preferredDuringSchedulingIgnoredDuringExecution = [{
          weight = 100
          preference = {
            matchExpressions = [{
              key      = "homelab/vm"
              operator = "In"
              values   = ["firecracker"]
            }]
          }
        }]
      }
    }
  }
}

resource "helm_release" "arc_controller" {
  name       = "arc"
  namespace  = kubernetes_namespace.arc.metadata.0.name
  repository = "oci://ghcr.io/actions/actions-runner-controller-charts"
  chart      = "gha-runner-scale-set-controller"
  version    = "0.14.0"

  values = [yamlencode(merge(local.prefer_xavier_vm, {
    resources = {
      requests = { cpu = "10m", memory = "64Mi" }
      limits   = { memory = "96Mi" }
    }
  }))]

  wait = true
}

resource "kubernetes_persistent_volume_claim" "arc_docker_data" {
  for_each         = { for k, v in local.runner_targets : k => v if v.host_storage == null }
  wait_until_bound = false
  metadata {
    name      = "arc-docker-data-${each.key}"
    namespace = kubernetes_namespace.arc_runners.metadata.0.name
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "local-path"
    resources {
      requests = {
        storage = "50Gi"
      }
    }
  }
}

resource "helm_release" "arc_runner_set" {
  for_each   = local.runner_targets
  name       = "arc-runner-${each.key}"
  namespace  = kubernetes_namespace.arc_runners.metadata.0.name
  repository = "oci://ghcr.io/actions/actions-runner-controller-charts"
  chart      = "gha-runner-scale-set"
  version    = "0.14.0"

  depends_on = [
    helm_release.arc_controller,
    kubernetes_secret.arc_github_pat,
    kubernetes_secret.arc_github_pat_smelt,
  ]

  values = [yamlencode({
    githubConfigUrl    = each.value.github_config_url
    githubConfigSecret = each.value.github_config_secret
    runnerScaleSetName = "arc-runner-${each.key}"
    minRunners         = each.value.min_runners
    maxRunners         = each.value.max_runners
    # Listeners prefer xavier-vm (local.prefer_xavier_vm). They used to be
    # pinned to amd64 because pixo-8 (an arm node, since removed) couldn't
    # resolve api.github.com; xavier-vm's own runners reach GitHub fine.
    listenerTemplate = {
      spec = {
        tolerations = local.prefer_xavier_vm.tolerations
        affinity    = local.prefer_xavier_vm.affinity
        containers = [{
          name = "listener"
          # It only polls GitHub for jobs and watches the scale set; it is
          # idle by design, and no request made it evictable first, as for
          # the runner container below.
          resources = {
            requests = { cpu = "100m", memory = "256Mi" }
            limits   = { memory = "512Mi" }
          }
        }]
      }
    }
    template = {
      spec = {
        nodeSelector = {
          "kubernetes.io/arch" = local.runner_node_arch[each.value.platform]
        }
        # Only nodes that keep a copy of the cache (host_storage.nodes).
        affinity = each.value.host_storage == null ? null : {
          nodeAffinity = {
            requiredDuringSchedulingIgnoredDuringExecution = {
              nodeSelectorTerms = [{
                matchExpressions = [{
                  key      = "kubernetes.io/hostname"
                  operator = "In"
                  values   = each.value.host_storage.nodes
                }]
              }]
            }
            # Elsewhere when there's room (host_storage.avoid). None when
            # empty: a NotIn with no values is refused.
            preferredDuringSchedulingIgnoredDuringExecution = [for avoid in [each.value.host_storage.avoid] : {
              weight = 100
              preference = {
                matchExpressions = [{
                  key      = "kubernetes.io/hostname"
                  operator = "NotIn"
                  values   = avoid
                }]
              }
            } if length(avoid) > 0]
          }
          podAntiAffinity = {
            # Where there's room, not beside another host_storage runner, of
            # this set or another: each is cores and GiB of cargo, Postgres
            # and k3s, and a second of this set gets a colder slot. Only a
            # preference: they share a node when the others are full. Only
            # sets of its own platform: the others can't share its nodes.
            preferredDuringSchedulingIgnoredDuringExecution = [{
              weight = 100
              podAffinityTerm = {
                topologyKey = "kubernetes.io/hostname"
                labelSelector = {
                  matchExpressions = [{
                    key      = "actions.github.com/scale-set-name"
                    operator = "In"
                    values   = [for k, t in local.runner_targets : "arc-runner-${k}" if t.host_storage != null && t.platform == each.value.platform]
                  }]
                }
              }
            }]
          }
        }
        initContainers = [
          {
            name    = "init-dind-externals"
            image   = "ghcr.io/actions/actions-runner:latest"
            command = ["cp", "-r", "/home/runner/externals/.", "/home/runner/tmpDir/"]
            volumeMounts = [{
              name      = "dind-externals"
              mountPath = "/home/runner/tmpDir"
            }]
          },
          merge(
            {
              name  = "dind"
              image = "docker:dind"
              env = concat([{
                name  = "DOCKER_GROUP_GID"
                value = "123"
              }], each.value.host_storage != null ? [{ name = "SLOT_ROOT", value = local.ci_storage_path }] : [])
              securityContext = {
                privileged = true
              }
              restartPolicy = "Always"
              startupProbe = {
                exec = {
                  command = ["docker", "info"]
                }
                initialDelaySeconds = 0
                failureThreshold    = 24
                periodSeconds       = 5
              }
              volumeMounts = concat([
                { name = "work", mountPath = "/home/runner/_work" },
                { name = "dind-sock", mountPath = "/var/run" },
                { name = "dind-externals", mountPath = "/home/runner/externals" }
                ], each.value.host_storage != null ? [
                { name = "ci-storage", mountPath = local.ci_storage_path }
                ] : [
                { name = "dind-docker", mountPath = "/var/lib/docker" }
              ])
            },
            # Every platform starts dockerd the same way. The arm runners used
            # to pin docker:26-dind with iptables-legacy for xavier's L4T host
            # kernel; on xavier-vm (6.18, cgroup v2, nftables) they don't.
            {
              command = ["sh", "-c", local.nested_dockerd, "start-dockerd"]
              args    = ["--host=unix:///var/run/docker.sock", "--group=$(DOCKER_GROUP_GID)", "--mtu=1450", "--default-network-opt=bridge=com.docker.network.driver.mtu=1450"]
            },
            each.value.dind_resources == null ? {} : { resources = each.value.dind_resources },
          )
        ]
        containers = [
          {
            name  = "runner"
            image = "ghcr.io/actions/actions-runner:latest"
            # dind has claimed its slot by now: its startup probe passed.
            command = each.value.host_storage == null ? ["/home/runner/run.sh"] : [
              "bash", "-c", "set -eu; slot=$(cat /var/run/ci-slot); export CI_CACHE_DIR=\"$slot/ci-cache\"; exec /home/runner/run.sh"
            ]
            # The runner process and the job's non-docker steps (checkout,
            # git, node actions) peaked at 0.35GiB and under a core over a
            # fortnight. It had no resources at all before: invisible to the
            # scheduler, and first in line for eviction, since usage against
            # no request reads as unbounded over-commit. The limit is headroom
            # for a build step that forgets to run under dind.
            resources = {
              requests = { cpu = "250m", memory = "512Mi" }
              limits   = { memory = "2Gi" }
            }
            env = concat([
              {
                name  = "DOCKER_HOST"
                value = "unix:///var/run/docker.sock"
              },
              {
                name  = "RUNNER_WAIT_FOR_DOCKER_IN_SECONDS"
                value = "120"
              }
            ], local.node_env)
            volumeMounts = concat([
              { name = "work", mountPath = "/home/runner/_work" },
              { name = "dind-sock", mountPath = "/var/run" },
              { name = "dind-externals", mountPath = "/home/runner/externals" }
            ], each.value.host_storage != null ? [{ name = "ci-storage", mountPath = local.ci_storage_path }] : [])
          }
        ]
        volumes = concat([
          { name = "dind-sock", emptyDir = {} },
          { name = "dind-externals", emptyDir = {} },
          { name = "work", emptyDir = {} },
          ],
          each.value.host_storage == null ? [{
            name = "dind-docker"
            persistentVolumeClaim = {
              claimName = kubernetes_persistent_volume_claim.arc_docker_data[each.key].metadata.0.name
            }
          }] : [],
          each.value.host_storage == null ? [] : [{
            name     = "ci-storage"
            hostPath = { path = each.value.host_storage.path, type = "DirectoryOrCreate" }
        }])
      }
    }
  })]
}

# smelt's sub-minute jobs that need no Docker daemon (SME-753): ci.yml's
# `changes`, publish-images.yml's `source` and its two manifest jobs. A plain
# runner, no dind: those jobs waited 94-633 s for room on the dind sets
# (10-12Gi each) while the median runner pod peaked at 0.2GiB. A job that
# needs Docker stays on arc-runner-smelt-amd64(-browser): there is no daemon
# here. Not in runner_targets, whose template always adds dind.
resource "helm_release" "arc_runner_set_smelt_light" {
  name       = "arc-runner-smelt-amd64-light"
  namespace  = kubernetes_namespace.arc_runners.metadata.0.name
  repository = "oci://ghcr.io/actions/actions-runner-controller-charts"
  chart      = "gha-runner-scale-set"
  version    = "0.14.0"

  depends_on = [
    helm_release.arc_controller,
    kubernetes_secret.arc_github_pat_smelt,
  ]

  values = [yamlencode({
    githubConfigUrl    = "https://github.com/cconstantine/smelt"
    githubConfigSecret = kubernetes_secret.arc_github_pat_smelt.metadata.0.name
    runnerScaleSetName = "arc-runner-smelt-amd64-light"
    minRunners         = 0
    # Three PRs' worth of these at once, with room for publish jobs.
    maxRunners = 6
    listenerTemplate = {
      spec = {
        tolerations = local.prefer_xavier_vm.tolerations
        affinity    = local.prefer_xavier_vm.affinity
        containers = [{
          name = "listener"
          resources = {
            requests = { cpu = "100m", memory = "256Mi" }
            limits   = { memory = "512Mi" }
          }
        }]
      }
    }
    template = {
      spec = {
        nodeSelector = { "kubernetes.io/arch" = "amd64" }
        containers = [{
          name    = "runner"
          image   = "ghcr.io/actions/actions-runner:latest"
          command = ["/home/runner/run.sh"]
          env     = local.node_env
          resources = {
            requests = { cpu = "500m", memory = "1Gi" }
            limits   = { memory = "2Gi" }
          }
        }]
      }
    }
  })]
}
