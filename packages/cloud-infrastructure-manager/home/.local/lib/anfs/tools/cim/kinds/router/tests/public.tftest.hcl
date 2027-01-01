# tofu test, offline: the router of a site with a public block (var.site.public). What it is without
# one is router.tftest.hcl's no_public_block_is_as_it_was.

mock_provider "proxmox" {
  mock_resource "proxmox_virtual_environment_file" {
    defaults = { id = "local:snippets/mock.yaml" }
  }
  mock_resource "proxmox_download_file" {
    defaults = { id = "local:import/mock.qcow2" }
  }
}

run "base" {
  module {
    source = "./tests/base"
  }
}

# A nested lab: the site's host answers for the block and routes it here, so no member holds it
run "public_block_of_a_nested_lab" {
  command = plan
  variables {
    site  = merge(run.base.site, { public = { cidr = "172.31.9.160/29", host = "node3" } })
    entry = run.base.entry
  }
  assert {
    condition     = !strcontains(output.files.router1["/etc/keepalived/keepalived.conf"], "172.31.9.") && !strcontains(output.network_config.router1, "172.31.9.")
    error_message = "a nested lab's routers hold no public address: its host answers for them"
  }
  assert {
    condition     = strcontains(output.files.router1["/etc/keepalived/keepalived.conf"], "vrrp_script public_table") && strcontains(output.files.router1["/etc/keepalived/keepalived.conf"], "  track_script {\n    public_table\n  }")
    error_message = "a member without today's table leaves the shared address to its peer"
  }
  assert {
    condition     = alltrue([for w in ["set public_pair {", "set public_open {", "set public_ping {", "map public_in {", "map public_out {", "ip daddr @public drop", "include \"/etc/cim/public*.nft\""] : strcontains(output.files.router2["/etc/nftables.conf"], w)])
    error_message = "the fixed rules look in sets"
  }
  assert {
    condition     = !strcontains(output.files.router1["/etc/nftables.conf"], "elements = { 172.31.9.160 ") && !strcontains(output.files.router1["/etc/nftables.conf"], "add element")
    error_message = "the sets start empty: closed"
  }
}

# On metal the routers are on the LAN: the master holds the eight, and answers for them
run "public_block_on_the_lan" {
  command = plan
  variables {
    site  = merge(run.base.site, { public = { cidr = "172.31.1.160/29" } })
    entry = run.base.entry
  }
  assert {
    condition     = alltrue([for i in range(160, 168) : strcontains(output.files.router1["/etc/keepalived/keepalived.conf"], "    172.31.1.${i}/24 dev lan\n")])
    error_message = "the block's eight addresses are the master's, left out of the announcement"
  }
}

run "public_block_on_the_lan_of_one_router" {
  command = plan
  variables {
    site  = merge(run.base.site, { public = { cidr = "172.31.1.160/29" } })
    entry = merge(run.base.entry, { members = { router1 = { node = "node1" } } })
  }
  assert {
    condition     = length(yamldecode(output.network_config.router1).ethernets.lan.addresses) == 11
    error_message = "a router alone holds its own, the shared, the exposed and the eight"
  }
}

run "public_block_not_a_network" {
  command = plan
  variables {
    site  = merge(run.base.site, { public = { cidr = "172.31.9.161/29", host = "node3" } })
    entry = run.base.entry
  }
  expect_failures = [terraform_data.guards]
}

run "public_block_outside_exposed" {
  command = plan
  variables {
    site  = merge(run.base.site, { public = { cidr = "172.31.1.144/29" } })
    entry = run.base.entry
  }
  expect_failures = [terraform_data.guards]
}

run "public_block_on_a_nested_lan" {
  command = plan
  variables {
    site  = merge(run.base.site, { public = { cidr = "172.31.1.160/29", host = "node3" } })
    entry = run.base.entry
  }
  expect_failures = [terraform_data.guards]
}

run "public_block_with_an_exposed_address" {
  command = plan
  variables {
    site  = merge(run.base.site, { public = { cidr = "172.31.1.144/28" }, ip_blocks = { routing = [40, 49], exposed = [140, 199] } })
    entry = run.base.entry
  }
  expect_failures = [terraform_data.guards]
}

# The tenants' storage: one port of one address, asked of the NAS by the shared address
run "storage" {
  command = plan
  variables {
    site  = merge(run.base.site, { public = { cidr = "172.31.9.160/29", host = "node3" } })
    entry = merge(run.base.entry, { storage = { address = "172.31.9.164", to = cidrhost(run.base.site.lan.cidr, 20) } })
  }
  assert {
    condition     = strcontains(output.files.router1["/etc/nftables.conf"], "ip daddr 172.31.9.164 tcp dport 443 dnat to ${cidrhost(run.base.site.lan.cidr, 20)}:8443") && strcontains(output.files.router1["/etc/nftables.conf"], "ct original ip daddr 172.31.9.164 snat to ") && strcontains(output.files.router1["/etc/nftables.conf"], "ct status dnat ct original ip daddr 172.31.9.164 ct original protocol tcp ct original proto-dst 443 accept")
    error_message = "https alone, to the one port, by the shared address"
  }
}

run "storage_outside_the_block" {
  command = plan
  variables {
    site  = merge(run.base.site, { public = { cidr = "172.31.9.160/29", host = "node3" } })
    entry = merge(run.base.entry, { storage = { address = "172.31.9.170", to = cidrhost(run.base.site.lan.cidr, 20) } })
  }
  expect_failures = [terraform_data.guards]
}

run "storage_without_a_block" {
  command = plan
  variables {
    site  = run.base.site
    entry = merge(run.base.entry, { storage = { address = "172.31.9.164", to = cidrhost(run.base.site.lan.cidr, 20) } })
  }
  expect_failures = [terraform_data.guards]
}
