# The ServiceAccount a deploy uses to run `terraform apply` in the
# groceries repo (groceries/terraform, module.groceries). See
# groceries-deployer/main.tf.
module "groceries_deployer" {
  source = "./groceries-deployer"
}
