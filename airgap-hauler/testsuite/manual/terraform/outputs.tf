output "ssh_user" {
  value = "ec2-user"
}

output "connected_public_ip" {
  value = aws_instance.connected.public_ip
}

output "connected_private_ip" {
  value = aws_instance.connected.private_ip
}

output "airgapped_private_ip" {
  value = aws_instance.airgapped.private_ip
}

output "connected_instance_id" {
  value = aws_instance.connected.id
}

output "airgapped_instance_id" {
  value = aws_instance.airgapped.id
}

output "rancher_public_ip" {
  value = try(aws_instance.rancher[0].public_ip, "")
}

output "rancher_private_ip" {
  value = try(aws_instance.rancher[0].private_ip, "")
}

output "rancher_instance_id" {
  value = try(aws_instance.rancher[0].id, "")
}
