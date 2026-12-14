locals {
  vpc_cidr = "10.10.0.0/24"

  # Официальные диапазоны IP Cloudflare (https://www.cloudflare.com/ips/)
  # Для Варианта 1 трафик на 443 разрешён только с прокси Cloudflare.
  cloudflare_ips = [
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
    "2400:cb00::/32",
    "2606:4700::/32",
    "2803:f800::/32",
    "2405:b500::/32",
    "2405:8100::/32",
    "2a06:98c0::/29",
    "2c0f:f248::/32",
  ]
}

resource "digitalocean_ssh_key" "default" {
  name       = "${var.project_name}-ssh-key"
  public_key = file(pathexpand(var.ssh_public_key_path))
}

resource "digitalocean_vpc" "k3s" {
  name     = "${var.project_name}-vpc"
  region   = var.region
  ip_range = local.vpc_cidr
}

resource "digitalocean_droplet" "k3s_server" {
  name     = "${var.project_name}-k3s-server-1"
  region   = var.region
  size     = var.droplet_size
  image    = var.droplet_image
  vpc_uuid = digitalocean_vpc.k3s.id
  ssh_keys = [digitalocean_ssh_key.default.fingerprint]
  tags     = [var.project_name, "k3s", "k3s-server"]
}

resource "digitalocean_droplet" "k3s_agent" {
  name     = "${var.project_name}-k3s-agent-1"
  region   = var.region
  size     = var.droplet_size
  image    = var.droplet_image
  vpc_uuid = digitalocean_vpc.k3s.id
  ssh_keys = [digitalocean_ssh_key.default.fingerprint]
  tags     = [var.project_name, "k3s", "k3s-agent"]
}

resource "digitalocean_firewall" "k3s" {
  name = "${var.project_name}-k3s-fw"

  droplet_ids = [
    digitalocean_droplet.k3s_server.id,
    digitalocean_droplet.k3s_agent.id,
  ]

  # SSH для Ansible и администрирования
  inbound_rule {
    protocol         = "tcp"
    port_range       = "22"
    source_addresses = [var.allowed_ssh_cidr]
  }

  # Вариант 1: HTTPS (443) открыт ТОЛЬКО для IP Cloudflare Proxy (прямой доступ к VPS закрыт).
  # Для Варианта 2 (Let's Encrypt без Cloudflare) откройте порты 80 и 443 для ["0.0.0.0/0", "::/0"].
  inbound_rule {
    protocol         = "tcp"
    port_range       = "443"
    source_addresses = local.cloudflare_ips
  }

  # k3s API server (6443), kubelet (10250) и Flannel VXLAN (8472) — внутри VPC
  inbound_rule {
    protocol         = "tcp"
    port_range       = "6443"
    source_addresses = [local.vpc_cidr]
  }

  inbound_rule {
    protocol         = "tcp"
    port_range       = "10250"
    source_addresses = [local.vpc_cidr]
  }

  inbound_rule {
    protocol         = "udp"
    port_range       = "8472"
    source_addresses = [local.vpc_cidr]
  }

  # Внешний доступ к kubectl с вашего MacBook (опционально можно ограничить на allowed_ssh_cidr)
  inbound_rule {
    protocol         = "tcp"
    port_range       = "6443"
    source_addresses = [var.allowed_ssh_cidr]
  }

  outbound_rule {
    protocol              = "tcp"
    port_range            = "1-65535"
    destination_addresses = ["0.0.0.0/0", "::/0"]
  }

  outbound_rule {
    protocol              = "udp"
    port_range            = "1-65535"
    destination_addresses = ["0.0.0.0/0", "::/0"]
  }

  outbound_rule {
    protocol              = "icmp"
    destination_addresses = ["0.0.0.0/0", "::/0"]
  }
}

# Автоматически генерируем inventory для Ansible сразу после создания серверов
resource "local_file" "ansible_inventory" {
  filename        = "${path.module}/../../ansible/inventory.ini"
  file_permission = "0644"
  content = <<-EOT
    [k3s_server]
    ${digitalocean_droplet.k3s_server.name} ansible_host=${digitalocean_droplet.k3s_server.ipv4_address} private_ip=${digitalocean_droplet.k3s_server.ipv4_address_private} ansible_user=root

    [k3s_agents]
    ${digitalocean_droplet.k3s_agent.name} ansible_host=${digitalocean_droplet.k3s_agent.ipv4_address} private_ip=${digitalocean_droplet.k3s_agent.ipv4_address_private} ansible_user=root
  EOT
}
