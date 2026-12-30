output "instances" {
  value = { for n, i in local.t.instances : n => { vm_id = i.vm_id, address = i.address } }
}
