output "public_ip" {
  description = "Public IPv4 address of the host (reserved, or ephemeral when reserve_public_ip is false)."
  value       = var.reserve_public_ip ? oci_core_public_ip.reserved[0].ip_address : oci_core_instance.host.public_ip
}

output "instance_id" {
  description = "OCID of the compute instance."
  value       = oci_core_instance.host.id
}

output "nsg_id" {
  description = "OCID of the host NSG (CI adds and removes temporary SSH rules here)."
  value       = oci_core_network_security_group.host.id
}

output "compartment_id" {
  description = "OCID of the compartment holding the resources."
  value       = var.compartment_ocid
}

output "subnet_id" {
  description = "OCID of the public subnet."
  value       = oci_core_subnet.public.id
}

output "vcn_id" {
  description = "OCID of the VCN."
  value       = oci_core_vcn.this.id
}

output "data_volume_id" {
  description = "OCID of the persistent /data block volume."
  value       = oci_core_volume.data.id
}

output "availability_domain" {
  description = "Availability domain the host and its data volume live in."
  value       = local.availability_domain
}

output "image_id" {
  description = "Image the instance was planned with (ignored after creation)."
  value       = local.image_id
}
