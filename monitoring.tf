# One htpasswd line for Prometheus's admin/lifecycle ingress paths (SME-922):
# set TF_VAR_prometheus_admin_basic_auth to the output of
#   htpasswd -nbB promadmin '<password>'
# Defaults to "" so a plan that doesn't touch module.monitoring (the smelt
# Deployer's -target=module.smelt) needs no value; any plan that does fails
# closed on the Secret's precondition (monitoring/prometheus.tf).
variable "prometheus_admin_basic_auth" {
  type      = string
  sensitive = true
  default   = ""
}

module "monitoring" {
  source     = "./monitoring"
  domain     = "homelab"
  tls_domain = "constantlee.us"

  strata_api_key              = module.ai.strata_api_key
  prometheus_admin_basic_auth = var.prometheus_admin_basic_auth
}
