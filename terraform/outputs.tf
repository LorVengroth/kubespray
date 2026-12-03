
# ==========================================
# Kubernetes Node Details
# ==========================================

output "node_details" {
  description = "Kubernetes node information"

  value = {
    for name, vm in google_compute_instance.nodes :
    name => {
      name         = vm.name
      machine_type = vm.machine_type
      zone         = vm.zone
      private_ip   = vm.network_interface[0].network_ip
      public_ip    = vm.network_interface[0].access_config[0].nat_ip
    }
  }
}

# ==========================================
# Public IP Addresses
# ==========================================

output "public_ips" {
  description = "Public IP addresses of Kubernetes nodes"

  value = {
    for name, vm in google_compute_instance.nodes :
    name => vm.network_interface[0].access_config[0].nat_ip
  }
}

# ==========================================
# Private IP Addresses
# ==========================================

output "private_ips" {
  description = "Private IP addresses of Kubernetes nodes"

  value = {
    for name, vm in google_compute_instance.nodes :
    name => vm.network_interface[0].network_ip
  }
}
