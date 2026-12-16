locals {
  vcn_cidr = "10.0.0.0/24"

  # Official Cloudflare IPv4 ranges (https://www.cloudflare.com/ips-v4)
  # Option 1: HTTPS (443) is open ONLY to Cloudflare Proxy IPs.
  cloudflare_ipv4 = [
    "173.245.48.0/20",
    "103.21.244.0/22",
    "103.22.200.0/22",
    "103.31.4.0/22",
    "141.101.64.0/18",
    "108.162.192.0/18",
    "190.93.240.0/20",
    "188.114.96.0/20",
    "197.234.240.0/22",
    "198.41.128.0/17",
    "162.158.0.0/15",
    "104.16.0.0/13",
    "104.24.0.0/14",
    "172.64.0.0/13",
    "131.0.72.0/22",
  ]
}

resource "oci_core_vcn" "k3s" {
  compartment_id = var.compartment_ocid
  cidr_blocks    = [local.vcn_cidr]
  display_name   = "${var.project_name}-vcn"
  dns_label      = "dashboardvcn"
}

resource "oci_core_internet_gateway" "k3s" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.k3s.id
  display_name   = "${var.project_name}-igw"
  enabled        = true
}

resource "oci_core_route_table" "k3s" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.k3s.id
  display_name   = "${var.project_name}-rt"

  route_rules {
    destination       = "0.0.0.0/0"
    network_entity_id = oci_core_internet_gateway.k3s.id
  }
}

resource "oci_core_security_list" "k3s" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.k3s.id
  display_name   = "${var.project_name}-k3s-sl"

  egress_security_rules {
    protocol    = "all"
    destination = "0.0.0.0/0"
  }

  # Intra-VCN traffic between k3s nodes (API 6443, kubelet 10250, Flannel VXLAN 8472/udp)
  ingress_security_rules {
    protocol = "all"
    source   = local.vcn_cidr
  }

  # SSH
  ingress_security_rules {
    protocol = "6"
    source   = var.allowed_ssh_cidr
    tcp_options {
      min = 22
      max = 22
    }
  }

  # kubectl access from local workstation
  ingress_security_rules {
    protocol = "6"
    source   = var.allowed_ssh_cidr
    tcp_options {
      min = 6443
      max = 6443
    }
  }

  # Option 1: HTTPS (443) open ONLY to Cloudflare Proxy IPv4 ranges.
  # For Option 2 (Let's Encrypt without Cloudflare), allow TCP 80 and 443 from 0.0.0.0/0.
  dynamic "ingress_security_rules" {
    for_each = toset(local.cloudflare_ipv4)
    content {
      protocol = "6"
      source   = ingress_security_rules.value
      tcp_options {
        min = 443
        max = 443
      }
    }
  }
}

resource "oci_core_subnet" "k3s" {
  compartment_id             = var.compartment_ocid
  vcn_id                     = oci_core_vcn.k3s.id
  cidr_block                 = local.vcn_cidr
  display_name               = "${var.project_name}-public-subnet"
  dns_label                  = "public"
  prohibit_public_ip_on_vnic = false
  route_table_id             = oci_core_route_table.k3s.id
  security_list_ids          = [oci_core_security_list.k3s.id]
}

data "oci_core_images" "ubuntu" {
  compartment_id           = var.compartment_ocid
  operating_system         = "Canonical Ubuntu"
  shape                    = var.instance_shape
  sort_by                  = "TIMECREATED"
  sort_order               = "DESC"
}

resource "oci_core_instance" "k3s_server" {
  availability_domain = var.availability_domain
  compartment_id      = var.compartment_ocid
  display_name        = "k3s-server-1"
  shape               = var.instance_shape

  create_vnic_details {
    subnet_id        = oci_core_subnet.k3s.id
    assign_public_ip = true
  }

  source_details {
    source_type = "image"
    source_id   = data.oci_core_images.ubuntu.images[0].id
  }

  metadata = {
    ssh_authorized_keys = file(pathexpand(var.ssh_public_key_path))
  }
}

resource "oci_core_instance" "k3s_agent" {
  availability_domain = var.availability_domain
  compartment_id      = var.compartment_ocid
  display_name        = "k3s-agent-1"
  shape               = var.instance_shape

  create_vnic_details {
    subnet_id        = oci_core_subnet.k3s.id
    assign_public_ip = true
  }

  source_details {
    source_type = "image"
    source_id   = data.oci_core_images.ubuntu.images[0].id
  }

  metadata = {
    ssh_authorized_keys = file(pathexpand(var.ssh_public_key_path))
  }
}

# Automatically generates local (gitignored) Ansible inventory after creating instances
resource "local_file" "ansible_inventory" {
  filename        = "${path.module}/../../ansible/inventory.ini"
  file_permission = "0644"
  content = <<-EOT
    [k3s_server]
    ${oci_core_instance.k3s_server.display_name} ansible_host=${oci_core_instance.k3s_server.public_ip} private_ip=${oci_core_instance.k3s_server.private_ip} ansible_user=ubuntu ansible_ssh_private_key_file=${var.ssh_private_key_path}

    [k3s_agents]
    ${oci_core_instance.k3s_agent.display_name} ansible_host=${oci_core_instance.k3s_agent.public_ip} private_ip=${oci_core_instance.k3s_agent.private_ip} ansible_user=ubuntu ansible_ssh_private_key_file=${var.ssh_private_key_path}

    [all:vars]
    vcn_cidr=${local.vcn_cidr}
    k3s_low_memory=${var.instance_shape == "VM.Standard.E2.1.Micro" ? "true" : "false"}
    cloudflare_only_https=true
  EOT
}
