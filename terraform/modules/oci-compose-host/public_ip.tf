# Reserved public IP bound to the primary private IP of the instance's VNIC.
# Unlike an ephemeral IP it survives instance replacement.

data "oci_core_vnic_attachments" "host" {
  count = var.reserve_public_ip ? 1 : 0

  compartment_id = var.compartment_ocid
  instance_id    = oci_core_instance.host.id
}

data "oci_core_private_ips" "host_primary" {
  count = var.reserve_public_ip ? 1 : 0

  vnic_id = data.oci_core_vnic_attachments.host[0].vnic_attachments[0].vnic_id

  filter {
    name   = "is_primary"
    values = ["true"]
  }
}

resource "oci_core_public_ip" "reserved" {
  count = var.reserve_public_ip ? 1 : 0

  compartment_id = var.compartment_ocid
  lifetime       = "RESERVED"
  display_name   = "${var.name_prefix}-public-ip"
  private_ip_id  = data.oci_core_private_ips.host_primary[0].private_ips[0].id
  freeform_tags  = var.freeform_tags
}
