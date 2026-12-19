data "oci_identity_availability_domains" "this" {
  compartment_id = var.compartment_ocid
}

# Newest platform image of Canonical Ubuntu 24.04 for the A1 shape (aarch64).
# The display name filter drops the "Minimal" and GPU variants.
data "oci_core_images" "ubuntu" {
  compartment_id           = var.compartment_ocid
  operating_system         = "Canonical Ubuntu"
  operating_system_version = "24.04"
  shape                    = local.shape
  state                    = "AVAILABLE"
  sort_by                  = "TIMECREATED"
  sort_order               = "DESC"

  filter {
    name   = "display_name"
    values = ["^Canonical-Ubuntu-24\\.04-aarch64-[0-9.-]+$"]
    regex  = true
  }
}

locals {
  shape               = "VM.Standard.A1.Flex"
  availability_domain = data.oci_identity_availability_domains.this.availability_domains[var.availability_domain_index].name
  image_id            = var.image_ocid != "" ? var.image_ocid : data.oci_core_images.ubuntu.images[0].id

  user_data = templatefile("${path.module}/cloud-init.yaml.tftpl", {
    deploy_ssh_public_keys = var.deploy_ssh_public_keys
    data_volume_label      = "tempro-data"
  })
}

resource "oci_core_instance" "host" {
  compartment_id      = var.compartment_ocid
  availability_domain = local.availability_domain
  display_name        = "${var.name_prefix}-host"
  shape               = local.shape
  freeform_tags       = var.freeform_tags

  shape_config {
    ocpus         = var.ocpus
    memory_in_gbs = var.memory_in_gbs
  }

  source_details {
    source_type             = "image"
    source_id               = local.image_id
    boot_volume_size_in_gbs = var.boot_volume_size_in_gbs
  }

  create_vnic_details {
    subnet_id        = oci_core_subnet.public.id
    nsg_ids          = [oci_core_network_security_group.host.id]
    assign_public_ip = var.reserve_public_ip ? "false" : "true"
    hostname_label   = var.name_prefix
    display_name     = "${var.name_prefix}-vnic"
  }

  metadata = merge(
    { user_data = base64encode(local.user_data) },
    length(var.admin_ssh_public_keys) > 0 ? { ssh_authorized_keys = join("\n", var.admin_ssh_public_keys) } : {},
  )

  instance_options {
    are_legacy_imds_endpoints_disabled = true
  }

  agent_config {
    is_monitoring_disabled = false
    is_management_disabled = false
  }

  lifecycle {
    # A newer image or an edited cloud-init must not replace a running host.
    # Replace it on purpose with `terraform apply -replace=...`.
    ignore_changes = [
      source_details[0].source_id,
      metadata["user_data"],
    ]

    precondition {
      condition     = var.availability_domain_index < length(data.oci_identity_availability_domains.this.availability_domains)
      error_message = "availability_domain_index is larger than the number of availability domains in this region."
    }
  }
}
