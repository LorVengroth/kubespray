
# ==========================================
# Existing Default VPC
# ==========================================

data "google_compute_network" "default" {
  name = "default"
}

# ==========================================
# Existing Default Subnet
# ==========================================

data "google_compute_subnetwork" "default" {
  name   = "default"
  region = var.region
}

# ==========================================
# Control Node Public IP
# ==========================================

variable "control_node_ip" {
  description = "Public IPv4 address of the control node"
  type        = string
}

# ==========================================
# Firewall - SSH from Control Node
# ==========================================

resource "google_compute_firewall" "kubespray_ssh" {
  name    = "kubespray-allow-ssh"
  network = data.google_compute_network.default.name

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }

  source_ranges = ["${var.control_node_ip}/32"]
  target_tags   = ["kubespray-node"]
}

# ==========================================
# Firewall - Internal Node Communication
# ==========================================

resource "google_compute_firewall" "kubespray_internal" {
  name    = "kubespray-allow-internal"
  network = data.google_compute_network.default.name

  allow {
    protocol = "tcp"
  }

  allow {
    protocol = "udp"
  }

  allow {
    protocol = "icmp"
  }

  allow {
    protocol = "4"
  }

  source_tags = ["kubespray-node"]
  target_tags = ["kubespray-node"]
}

# ==========================================
# Create Kubernetes Virtual Machines
# ==========================================

resource "google_compute_instance" "nodes" {
  for_each = var.nodes

  name         = each.key
  machine_type = each.value
  zone         = var.zone

  tags = ["kubespray-node"]

  boot_disk {
    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
      size  = 20
      type  = "pd-standard"
    }
  }

  network_interface {
    subnetwork = data.google_compute_subnetwork.default.id

    access_config {}
  }

  metadata = {
    ssh-keys = "ubuntu:${trimspace(file(pathexpand("~/.ssh/lorvengroth_gcpkey.pub")))}"

    block-project-ssh-keys = "TRUE"
    enable-oslogin        = "FALSE"
  }

  allow_stopping_for_update = true
}
