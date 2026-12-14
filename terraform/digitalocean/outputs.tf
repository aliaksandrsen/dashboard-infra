output "k3s_server_public_ip" {
  description = "Public IPv4 of k3s server node"
  value       = digitalocean_droplet.k3s_server.ipv4_address
}

output "k3s_server_private_ip" {
  description = "Private VPC IPv4 of k3s server node"
  value       = digitalocean_droplet.k3s_server.ipv4_address_private
}

output "k3s_agent_public_ip" {
  description = "Public IPv4 of k3s agent node"
  value       = digitalocean_droplet.k3s_agent.ipv4_address
}

output "k3s_agent_private_ip" {
  description = "Private VPC IPv4 of k3s agent node"
  value       = digitalocean_droplet.k3s_agent.ipv4_address_private
}

output "next_step" {
  description = "Command to install k3s on the created nodes via Ansible"
  value       = "cd ../../ansible && ansible-playbook -i inventory.ini site.yml"
}
