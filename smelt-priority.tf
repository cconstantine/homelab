# The PriorityClass smelt's SANDBOX_PRIORITY_CLASS_NAME names (SME-1409),
# matching docs/setup/environment.md in the smelt repo.
#
# With value above 0 and preemptionPolicy "Never", a waiting sandbox pod
# is considered ahead of waiting ordinary-priority pods (CI runners
# included) and a waiting sandbox never preempts a running pod. Queue
# order only: this does not govern the kubelet's node-pressure eviction.
#
# preemptionPolicy is hardcoded here, not a variable: the class
# definition is the guard, so no apply can mint a PreemptLowerPriority
# class for smelt under this name.
#
# This lives outside module.smelt on purpose: a PriorityClass is
# cluster-scoped, and the smelt deployer (smelt-deployer/main.tf) holds
# no scheduling.k8s.io verbs, so a deployer run can't create it. Apply
# it as an admin, alone, before the setting reaches a server (a pod
# naming a missing class is rejected at create):
#
#   terraform apply -target=kubernetes_priority_class_v1.smelt_sandbox
#
# then deploy the smelt SHA (setting still unset), then add the
# extra_env line by DEPLOY.md §7. Turn it off the other way round:
# remove the extra_env line first, then delete this class.
resource "kubernetes_priority_class_v1" "smelt_sandbox" {
  metadata {
    name = "smelt-sandbox"
  }

  value             = 10
  global_default    = false
  preemption_policy = "Never"
  description       = "smelt sandbox pods only; queue order only, never preempts"
}
