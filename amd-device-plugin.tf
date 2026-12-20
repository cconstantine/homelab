module "amd_device_plugin" {
  source       = "./amd-device-plugin"
  ryzen_server = module.ai.ryzen_server
}
