# The site and the entry that public.tftest.hcl's runs vary: a run's variables cannot build on
# the file's own. (The provider is named so the test's mock finds one; nothing here uses it.)
terraform {
  required_providers {
    proxmox = { source = "bpg/proxmox" }
  }
}

output "site" {
  value = {
    name   = "sg"
    domain = "sg.rws.internal"
    lan = {
      cidr    = "172.31.1.0/24"
      gateway = "172.31.1.1"
      dns     = ["172.31.1.1"]
    }
    ip_blocks = {
      routing = [40, 49]
      exposed = [150, 199]
      node    = [100, 119]
    }
    tenant_supernet = "10.0.0.0/16"
    automation_user = "ansible"
    authorized_keys = ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEXAMPLEKEYexamplekeyEXAMPLEKEYexample cim-sg"]
    hosts           = { bp1 = "172.31.1.11" }
    telemetry       = { address = "172.31.1.11", vl_http_port = 9428 }
    failover_nodes  = ["node1", "node2", "node3"]
  }
}

output "entry" {
  value = {
    name  = "edge"
    kind  = "router"
    image = { file_id = "local:import/router-amd64-171ab4a72356b26d.qcow2" }
    members = {
      router1 = { node = "node1" }
      router2 = { node = "node2" }
    }
    nat = {
      destination = [{ address = "172.31.1.150", to = "10.0.1.10", port = 443 }]
    }
    legs = [{ name = "lgat", bridge = "lgat", cidr = "10.0.1.0/24", vip = 1, first = 2, routes = [{ to = "10.0.9.0/24", via = "10.0.1.254" }] }]
  }
}
