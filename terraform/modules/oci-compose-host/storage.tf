# Persistent data (PostgreSQL, pre-deploy dumps, Caddy certificates and the
# deploy state) lives on its own block volume, so the instance can be
# replaced without losing it. cloud-init only formats it when it has no
# filesystem yet.
resource "oci_core_volume" "data" {
  compartment_id      = var.compartment_ocid
  availability_domain = local.availability_domain
  display_name        = "${var.name_prefix}-data"
  size_in_gbs         = var.data_volume_size_in_gbs
  freeform_tags       = var.freeform_tags

  lifecycle {
    prevent_destroy = true
  }
}

resource "oci_core_volume_attachment" "data" {
  attachment_type = "paravirtualized"
  instance_id     = oci_core_instance.host.id
  volume_id       = oci_core_volume.data.id
  display_name    = "${var.name_prefix}-data-attachment"
  # Consistent device path where the image supports it; cloud-init falls back
  # to the only non-boot disk otherwise.
  device = "/dev/oracleoci/oraclevdb"
}
