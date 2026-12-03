terraform {
  required_version = ">= 1.5.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
  }
}

provider "google" {
  credentials = file("${path.module}/credentials/adc.json")

  project = var.project_id
  region  = var.region
  zone    = var.zone
}

# Read-only connection test
data "google_compute_zones" "available" {
  region = var.region
}

output "available_zones" {
  description = "Available GCP zones in the selected region"
  value       = data.google_compute_zones.available.names
}