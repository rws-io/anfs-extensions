# tofu test, offline: the provider is mocked, so this checks what a tenant is made of, without a
# cluster.
#
#   cd lib/anfs/tools/ctm/modules/tenant && tofu init -backend=false && tofu test

mock_provider "proxmox" {}

variables {
  tenant = {
    ref       = "lab/acme"
    tenant    = "acme"
    site      = "lab"
    pool      = "ctm/acme"
    zone      = "tenants"
    vnet      = "t430011"
    vni       = 430011
    cidr      = "10.43.1.0/24"
    gateway   = "10.43.1.1"
    dns       = ["1.1.1.1"]
    cpu       = "x86-64-v2-AES"
    datastore = "local-zfs"
    ssh_keys  = ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEXAMPLE op"]
    instances = {
      web1 = {
        vm_id   = 4300101, vm_name = "web1.acme", node = "pve2", cores = 1, memory = 512, disk = 10
        image   = "nas-images:import/debian-13-20261217.qcow2", image_name = "debian-13"
        address = "10.43.1.11/24", mac = "02:00:00:00:00:01"
      }
      web2 = {
        vm_id   = 4300102, vm_name = "web2.acme", node = "pve3", cores = 1, memory = 512, disk = 10
        image   = "nas-images:import/debian-13-20261217.qcow2", image_name = "debian-13"
        address = "10.43.1.12/24", mac = "02:00:00:00:00:02", running = false
      }
      web3 = {
        vm_id   = 4300103, vm_name = "web3.acme", node = "pve1", cores = 1, memory = 512, disk = 10
        image   = "nas-images:import/debian-13-20261217.qcow2", image_name = "debian-13"
        address = "10.43.1.13/24", mac = "02:00:00:00:00:03", ssh_public_key = "ssh-ed25519 AAAAOWN app"
      }
      web4 = {
        vm_id   = 4300104, vm_name = "web4.acme", node = "pve1", cores = 1, memory = 512, disk = 10
        image   = "nas-images:import/debian-13-20261217.qcow2", image_name = "debian-13"
        address = "10.43.1.14/24", mac = "02:00:00:00:00:04", ssh_public_key = "ssh-ed25519 AAAAOWN app", tenant_keys = false
      }
    }
  }
}

run "tenant" {
  command = apply

  assert {
    condition     = proxmox_virtual_environment_pool.this.pool_id == "ctm/acme"
    error_message = "the tenant's pool is below ctm's"
  }
  assert {
    condition     = proxmox_sdn_vnet.default.zone == "tenants" && proxmox_sdn_vnet.default.tag == 430011 && proxmox_sdn_vnet.default.id == "t430011"
    error_message = "one VNet in the site's zone, with its own VNI"
  }
  assert {
    condition     = proxmox_sdn_subnet.default.gateway == "10.43.1.1" && proxmox_sdn_subnet.default.vnet == "t430011"
    error_message = "its subnet, the router's address the gateway"
  }
  assert {
    condition     = !proxmox_sdn_applier.finalizer.on_create && proxmox_sdn_applier.finalizer.on_destroy && proxmox_sdn_applier.this.on_create && !proxmox_sdn_applier.this.on_destroy
    error_message = "SDN is applied once made, and once removed"
  }
  assert {
    condition     = alltrue([for i in proxmox_virtual_environment_vm.instance : i.initialization[0].upgrade == false])
    error_message = "no instance upgrades its packages at its first boot: dpkg is locked meanwhile"
  }
  assert {
    condition     = proxmox_virtual_environment_vm.instance["web1"].pool_id == "ctm/acme" && proxmox_virtual_environment_vm.instance["web1"].vm_id == 4300101
    error_message = "the instance is in the tenant's pool, or ctm's token could not make it"
  }
  assert {
    condition     = proxmox_virtual_environment_vm.instance["web1"].network_device[0].bridge == "t430011" && proxmox_virtual_environment_vm.instance["web1"].network_device[0].mtu == 1
    error_message = "one NIC, on the tenant's network, with the bridge's MTU"
  }
  assert {
    condition     = proxmox_virtual_environment_vm.instance["web1"].initialization[0].ip_config[0].ipv4[0].address == "10.43.1.11/24" && proxmox_virtual_environment_vm.instance["web1"].initialization[0].ip_config[0].ipv4[0].gateway == "10.43.1.1"
    error_message = "its address is given, not asked for"
  }
  assert {
    condition     = proxmox_virtual_environment_vm.instance["web1"].initialization[0].dns[0].servers == tolist(["1.1.1.1"])
    error_message = "the resolvers are the network's"
  }
  assert {
    condition     = proxmox_virtual_environment_vm.instance["web1"].cpu[0].type == "x86-64-v2-AES" && !proxmox_virtual_environment_vm.instance["web1"].agent[0].enabled
    error_message = "the offered CPU type; no agent to wait for"
  }
  assert {
    condition     = proxmox_virtual_environment_vm.instance["web1"].disk[0].import_from == "nas-images:import/debian-13-20261217.qcow2" && proxmox_virtual_environment_vm.instance["web1"].disk[0].datastore_id == "local-zfs"
    error_message = "its disk is the image, imported to the offered storage"
  }
  assert {
    condition     = proxmox_virtual_environment_vm.instance["web1"].started && proxmox_virtual_environment_vm.instance["web1"].on_boot
    error_message = "an instance runs, and starts with its node, when nothing is said"
  }
  assert {
    condition     = !proxmox_virtual_environment_vm.instance["web2"].started && !proxmox_virtual_environment_vm.instance["web2"].on_boot
    error_message = "one that is shut down is not started, by its node's boot neither"
  }
  assert {
    condition     = proxmox_virtual_environment_vm.instance["web1"].initialization[0].user_account[0].keys == tolist(var.tenant.ssh_keys)
    error_message = "the tenant's keys, and no other's"
  }
  assert {
    condition     = proxmox_virtual_environment_vm.instance["web3"].initialization[0].user_account[0].keys == tolist(concat(var.tenant.ssh_keys, ["ssh-ed25519 AAAAOWN app"]))
    error_message = "a key of its own comes after the tenant's"
  }
  assert {
    condition     = proxmox_virtual_environment_vm.instance["web4"].initialization[0].user_account[0].keys == tolist(["ssh-ed25519 AAAAOWN app"])
    error_message = "one that does without the tenant's keys has its own alone"
  }
}

# The same tenant at a site that gives other resolvers by now: one instance that was there, one that is new
run "resolvers_changed" {
  command = apply
  variables {
    tenant = {
      ref      = "lab/acme", tenant = "acme", site = "lab", pool = "ctm/acme", zone = "tenants", vnet = "t430011", vni = 430011
      cidr     = "10.43.1.0/24", gateway = "10.43.1.1", dns = ["10.43.1.1"], cpu = "x86-64-v2-AES", datastore = "local-zfs"
      ssh_keys = ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEXAMPLE op"]
      instances = {
        web1 = {
          vm_id   = 4300101, vm_name = "web1.acme", node = "pve2", cores = 1, memory = 512, disk = 10
          image   = "nas-images:import/debian-13-20261217.qcow2", image_name = "debian-13"
          address = "10.43.1.11/24", mac = "02:00:00:00:00:01"
        }
        web5 = {
          vm_id   = 4300105, vm_name = "web5.acme", node = "pve1", cores = 1, memory = 512, disk = 10
          image   = "nas-images:import/debian-13-20261217.qcow2", image_name = "debian-13"
          address = "10.43.1.15/24", mac = "02:00:00:00:00:05"
        }
      }
    }
  }
  assert {
    condition     = proxmox_virtual_environment_vm.instance["web1"].initialization[0].dns[0].servers == tolist(["1.1.1.1"])
    error_message = "other resolvers are not put on an instance there is: it would be power cycled"
  }
  assert {
    condition     = proxmox_virtual_environment_vm.instance["web5"].initialization[0].dns[0].servers == tolist(["10.43.1.1"])
    error_message = "a new one has them"
  }
}

run "vnet_too_long" {
  command = plan
  variables {
    tenant = {
      ref  = "lab/acme", tenant = "acme", site = "lab", pool = "ctm/acme", zone = "tenants", vnet = "t43000111", vni = 1
      cidr = "10.43.1.0/24", gateway = "10.43.1.1", dns = [], cpu = "x86-64-v2-AES", datastore = "local-zfs", ssh_keys = [], instances = {}
    }
  }
  expect_failures = [var.tenant]
}

run "pool_elsewhere" {
  command = plan
  variables {
    tenant = {
      ref  = "lab/acme", tenant = "acme", site = "lab", pool = "cim", zone = "tenants", vnet = "t430011", vni = 1
      cidr = "10.43.1.0/24", gateway = "10.43.1.1", dns = [], cpu = "x86-64-v2-AES", datastore = "local-zfs", ssh_keys = [], instances = {}
    }
  }
  expect_failures = [var.tenant]
}

run "address_outside" {
  command = plan
  variables {
    tenant = {
      ref  = "lab/acme", tenant = "acme", site = "lab", pool = "ctm/acme", zone = "tenants", vnet = "t430011", vni = 1
      cidr = "10.43.1.0/24", gateway = "10.43.1.1", dns = [], cpu = "x86-64-v2-AES", datastore = "local-zfs", ssh_keys = []
      instances = { web1 = {
        vm_id = 4300101, vm_name = "web1.acme", node = "pve2", cores = 1, memory = 512, disk = 10
        image = "x:import/y.qcow2", image_name = "y", address = "10.43.2.11/24", mac = "02:00:00:00:00:01"
      } }
    }
  }
  expect_failures = [var.tenant]
}
