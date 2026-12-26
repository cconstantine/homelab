output "restic_password" {
  description = "The repo's encryption password: keep a copy outside the cluster."
  value       = random_password.restic.result
  sensitive   = true
}
