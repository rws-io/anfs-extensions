# The router kind's files, as it makes them, written to a file for the packets' bench. Its provider is
# mocked (render.tftest.hcl): nothing is made.
terraform {
  required_providers {
    proxmox = { source = "bpg/proxmox" }
  }
}

variable "site" { type = any }
variable "entry" { type = any }
variable "out" { type = string }

module "router" {
  source = "../router"
  site   = var.site
  entry  = var.entry
}

resource "terraform_data" "files" {
  provisioner "local-exec" {
    command = "printf %s \"$FILES\" > \"$OUT\""
    environment = {
      OUT   = var.out
      FILES = jsonencode({ files = module.router.files, network = { for n, y in module.router.network_config : n => yamldecode(y) }, outputs = { lan_hosts = module.router.lan_hosts } })
    }
  }
}
