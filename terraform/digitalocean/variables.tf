variable "do_token" {
  description = "DigitalOcean API token"
  type        = string
  sensitive   = true
}

variable "region" {
  description = "DigitalOcean region (e.g. fra1, ams3, lon1)"
  type        = string
  default     = "fra1"
}

variable "ssh_public_key_path" {
  description = "Path to local SSH public key uploaded to DigitalOcean"
  type        = string
  default     = "~/.ssh/id_ed25519.pub"
}

variable "droplet_size" {
  description = "Droplet size slug for k3s nodes (2 GB RAM recommended for k3s + apps)"
  type        = string
  default     = "s-1vcpu-2gb"
}

variable "droplet_image" {
  description = "Base OS image for droplets"
  type        = string
  default     = "ubuntu-24-04-x64"
}

variable "project_name" {
  description = "Resource name prefix"
  type        = string
  default     = "dashboard"
}

variable "allowed_ssh_cidr" {
  description = "CIDR allowed to connect to SSH (port 22). Restrict to your IP/32 in production."
  type        = string
  default     = "0.0.0.0/0"
}
