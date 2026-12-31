# tenant: what one tenant has at one site (ctm; sh/model.py makes the whole of it)

variable "tenant" {
  description = "The model: the tenant's files, the site's offer and the numbers, already checked"
  type = object({
    ref       = string # lab/acme
    tenant    = string # acme
    site      = string
    pool      = string       # ctm/acme: below the pool cim made for ctm
    zone      = string       # the site's VXLAN zone
    vnet      = string       # t430011
    vni       = number       # 430011
    cidr      = string       # 10.43.1.0/24
    gateway   = string       # 10.43.1.1: the router's, once its leg is there
    dns       = list(string) # the instances' resolvers
    cpu       = string       # the type every node has
    datastore = string
    ssh_keys  = list(string)
    instances = map(object({
      vm_id      = number
      vm_name    = string # web1.acme: the guest's hostname is what is before the dot
      node       = string
      cores      = number
      memory     = number # MiB
      disk       = number # GiB
      image      = string # nas-images:import/debian-13-20261217.qcow2
      image_name = string # as the tenant's file names it
      address    = string # 10.43.1.11/24
      mac        = string
      running    = optional(bool, true) # false: shut down, and left so when its node boots
      # whether the tenant's keys log in to it, and a key for it alone
      tenant_keys    = optional(bool, true)
      ssh_public_key = optional(string)
      # who may log in at its console, in the place of the image's user; the hash is var.console's
      console_user = optional(string)
    }))
  })

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{0,7}$", var.tenant.vnet))
    error_message = "vnet: Proxmox takes a name of at most 8 characters, a letter first."
  }

  validation {
    condition     = startswith(var.tenant.pool, "ctm/")
    error_message = "pool: a tenant's is below ctm's own (ctm/<tenant>): ctm has no rights elsewhere."
  }

  validation {
    condition = alltrue([for i in values(var.tenant.instances) :
    cidrhost(i.address, 0) == cidrhost(var.tenant.cidr, 0) && split("/", i.address)[0] != var.tenant.gateway])
    error_message = "instances: an address outside the tenant's network, or its gateway's."
  }

  validation {
    condition     = length(distinct([for i in values(var.tenant.instances) : i.vm_id])) == length(var.tenant.instances)
    error_message = "instances: two with one VM ID."
  }
}

variable "console" {
  description = "The hash of the password of each instance that has a console_user, by its name"
  type        = map(string)
  default     = {}
  sensitive   = true
}
