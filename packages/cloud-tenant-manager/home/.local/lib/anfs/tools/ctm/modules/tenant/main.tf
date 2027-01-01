# tenant: a pool, a network and its instances, all with ctm's own token (ctm@pve!ctm), whose rights
# are cim's to give (its cluster role's tenants.py). So nothing here asks for more:
#   no ssh and no snippet files: an instance is set up by Proxmox's own cloud-init fields
#   no data source: listing nodes or storage is not among the rights
#   no node is asked for its memory: which one an instance starts on is the model's
#
# SDN changes wait until they are applied, for all of SDN at once (PUT /cluster/sdn). In order:
# finalizer, VNet, subnet, applier, instances; removed the other way round, so the finalizer goes
# last and applies the VNet's removal.

terraform {
  required_providers {
    proxmox = { source = "bpg/proxmox" }
  }
}

locals {
  t = var.tenant
}

resource "proxmox_virtual_environment_pool" "this" {
  pool_id = local.t.pool
  comment = "ctm: ${local.t.ref}"
}

resource "proxmox_sdn_applier" "finalizer" {
  on_create  = false
  on_destroy = true
}

resource "proxmox_sdn_vnet" "default" {
  id    = local.t.vnet
  zone  = local.t.zone
  tag   = local.t.vni
  alias = "ctm ${local.t.tenant} default"

  depends_on = [proxmox_sdn_applier.finalizer]
}

resource "proxmox_sdn_subnet" "default" {
  vnet    = proxmox_sdn_vnet.default.id
  cidr    = local.t.cidr
  gateway = local.t.gateway

  depends_on = [proxmox_sdn_applier.finalizer]
}

resource "proxmox_sdn_applier" "this" {
  on_create  = true
  on_destroy = false

  lifecycle {
    replace_triggered_by = [proxmox_sdn_vnet.default, proxmox_sdn_subnet.default]
  }
}

# The image's name as the tenant's file has it: another name is another instance. The file it
# stands for may change (a newer debian-13): what runs is not rebuilt for that.
resource "terraform_data" "image" {
  for_each = local.t.instances
  input    = each.value.image_name
}

resource "proxmox_virtual_environment_vm" "instance" {
  for_each = local.t.instances

  vm_id       = each.value.vm_id
  name        = each.value.vm_name
  node_name   = each.value.node
  pool_id     = proxmox_virtual_environment_pool.this.pool_id
  description = "${each.key} of ${local.t.ref}. Managed by ctm"
  # No tags: Proxmox checks the right to set them before a new VM is in the pool, where ctm has it

  # One whose file says stopped stays so when its node boots too. ctm instance down sets both at
  # Proxmox itself, so that nothing is left for an apply; one that still runs has its power cut
  # by it, as the provider asks nothing of a guest without an agent
  on_boot = each.value.running
  started = each.value.running
  # The cloud images have no guest agent
  stop_on_destroy = true

  operating_system {
    type = "l26"
  }

  cpu {
    cores = each.value.cores
    type  = local.t.cpu
  }

  memory {
    dedicated = each.value.memory
  }

  agent {
    enabled = false
  }

  # The cloud images log to the serial console, and ask for a login there: ctm instance attach
  serial_device {
    device = "socket"
  }

  disk {
    interface    = "virtio0"
    datastore_id = local.t.datastore
    import_from  = each.value.image
    size         = each.value.disk
    discard      = "on"
  }

  network_device {
    bridge      = proxmox_sdn_vnet.default.id
    mac_address = each.value.mac
    model       = "virtio"
    mtu         = 1 # the bridge's own: the zone's, VXLAN's bytes already taken off
  }

  initialization {
    datastore_id = local.t.datastore
    interface    = "ide2"
    # Not said, Proxmox has cloud-init upgrade every package at the end of the first boot: minutes with
    # dpkg locked, after it answers. The image's own unattended-upgrades does it, daily. (Proxmox takes
    # this with VM.Config.Cloudinit since qemu-server 8.0.7; the provider's docs still say root alone.)
    upgrade = false

    ip_config {
      ipv4 {
        address = each.value.address
        gateway = local.t.gateway
      }
    }

    dns {
      servers = local.t.dns
    }

    # The keys alone: they go to the image's own user, and no password is made. One with a login at
    # its console has that user in the image's place, keys and all, and its password's hash
    # (Proxmox takes a $6$ one as it is). Its sshd takes no password either way. The tenant's
    # keys are there unless it does without, and then its own: for its first boot alone (lifecycle)
    user_account {
      keys     = distinct(concat(each.value.tenant_keys ? local.t.ssh_keys : [], each.value.ssh_public_key == null ? [] : [each.value.ssh_public_key]))
      username = each.value.console_user
      password = each.value.console_user == null ? null : var.console[each.key]
    }
  }

  lifecycle {
    replace_triggered_by = [terraform_data.image[each.key]]
    # Where it runs is HA's to say after a failover; which file its image was, its past. Its keys were
    # put in at its first boot: others on the drive would cut its power, and take none out inside. The
    # upgrade was its first boot's too: one made before it was off is left as it is. So are its resolvers:
    # a site that gives others would have the power of every instance cut, for a file that is its owner's by now
    ignore_changes = [node_name, disk[0].import_from, initialization[0].user_account[0].keys, initialization[0].upgrade, initialization[0].dns]
  }

  depends_on = [proxmox_sdn_applier.this]
}
