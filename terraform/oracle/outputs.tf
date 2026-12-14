output "k3s_server_public_ip" {
  description = "Public IPv4 of k3s server node"
  value       = oci_core_instance.k3s_server.public_ip
}

output "k3s_server_private_ip" {
  description = "Private VCN IPv4 of k3s server node"
  value       = oci_core_instance.k3s_server.private_ip
}

output "k3s_agent_public_ip" {
  description = "Public IPv4 of k3s agent node"
  value       = oci_core_instance.k3s_agent.public_ip
}

output "k3s_agent_private_ip" {
  description = "Private VCN IPv4 of k3s agent node"
  value       = oci_core_instance.k3s_agent.private_ip
}

output "next_step" {
  description = "Command to install k3s on the created Oracle nodes via Ansible"
  value       = "cd ../../ansible && ansible-playbook -i inventory.ini site.yml"
}
