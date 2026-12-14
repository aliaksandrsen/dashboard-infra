variable "oci_config_profile" {
  description = "Profile name in ~/.oci/config (set up via `oci setup config`)"
  type        = string
  default     = "DEFAULT"
}

variable "compartment_ocid" {
  description = "OCI Compartment OCID (or Tenancy OCID for root compartment)"
  type        = string
  sensitive   = true
}

variable "region" {
  description = "OCI Home Region (e.g. eu-frankfurt-1, eu-stockholm-1)"
  type        = string
  default     = "eu-frankfurt-1"
}

variable "availability_domain" {
  description = "Availability Domain name (e.g. from `oci iam availability-domain list`)"
  type        = string
}

variable "ssh_public_key_path" {
  description = "Path to local SSH public key injected into Oracle instances"
  type        = string
  default     = "~/.ssh/id_ecdsa.pub"
}

variable "ssh_private_key_path" {
  description = "Path to local SSH private key written into generated Ansible inventory"
  type        = string
  default     = "~/.ssh/id_ecdsa"
}

variable "instance_shape" {
  description = "OCI Always Free shape: VM.Standard.E2.1.Micro (1GB x86) or VM.Standard.A1.Flex (ARM)"
  type        = string
  default     = "VM.Standard.E2.1.Micro"
}

variable "project_name" {
  description = "Resource name prefix"
  type        = string
  default     = "dashboard"
}

variable "allowed_ssh_cidr" {
  description = "CIDR allowed to access SSH (22) and Kubernetes API (6443). Restrict to your IP/32 in production."
  type        = string
  default     = "0.0.0.0/0"
}
