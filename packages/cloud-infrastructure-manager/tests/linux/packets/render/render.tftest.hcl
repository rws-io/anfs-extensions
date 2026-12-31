mock_provider "proxmox" {
  mock_resource "proxmox_virtual_environment_file" {
    defaults = { id = "local:snippets/mock.yaml" }
  }
}

run "render" {
  command = apply
}
