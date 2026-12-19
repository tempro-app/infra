# Plan-only tests of the network exposure of the oci-compose-host module.
# The mocked provider generates computed values during plan
# (override_during = plan), so outputs can be asserted without an apply.

mock_provider "oci" {
  override_during = plan

  mock_data "oci_identity_availability_domains" {
    defaults = {
      availability_domains = [
        { id = "ad-1", name = "Uocm:UK-LONDON-1-AD-1", compartment_id = "ocid1.tenancy.oc1..test" },
        { id = "ad-2", name = "Uocm:UK-LONDON-1-AD-2", compartment_id = "ocid1.tenancy.oc1..test" },
        { id = "ad-3", name = "Uocm:UK-LONDON-1-AD-3", compartment_id = "ocid1.tenancy.oc1..test" },
      ]
    }
  }

  mock_data "oci_core_images" {
    defaults = {
      images = [
        { id = "ocid1.image.oc1.uk-london-1.newest", display_name = "Canonical-Ubuntu-24.04-aarch64-2026.11.30-0" },
        { id = "ocid1.image.oc1.uk-london-1.older", display_name = "Canonical-Ubuntu-24.04-aarch64-2026.10.31-0" },
      ]
    }
  }
  mock_resource "oci_core_instance" {
    defaults = { id = "ocid1.instance.oc1.test", public_ip = "" }
  }

  mock_resource "oci_core_network_security_group" {
    defaults = { id = "ocid1.networksecuritygroup.oc1.test" }
  }

  mock_resource "oci_core_subnet" {
    defaults = { id = "ocid1.subnet.oc1.test" }
  }

  mock_resource "oci_core_volume" {
    defaults = { id = "ocid1.volume.oc1.test" }
  }

  mock_resource "oci_core_public_ip" {
    defaults = { id = "ocid1.publicip.oc1.test", ip_address = "203.0.113.10" }
  }

  mock_data "oci_core_vnic_attachments" {
    defaults = { vnic_attachments = [{ vnic_id = "ocid1.vnic.oc1.test" }] }
  }

  mock_data "oci_core_private_ips" {
    defaults = { private_ips = [{ id = "ocid1.privateip.oc1.test", is_primary = true }] }
  }
}

variables {
  compartment_ocid       = "ocid1.compartment.oc1..test"
  deploy_ssh_public_keys = ["ssh-ed25519 AAAATESTDEPLOY deploy@test"]
}

run "web_is_public_but_ssh_is_closed_by_default" {
  command = plan

  assert {
    condition     = length(oci_core_network_security_group_security_rule.ssh) == 0
    error_message = "SSH must not be reachable unless admin_ssh_cidrs is set."
  }

  assert {
    condition = alltrue([
      for rule in oci_core_default_security_list.this.ingress_security_rules : rule.protocol == "1"
    ])
    error_message = "The subnet security list must only allow ICMP; NSG rules open the rest."
  }

  assert {
    condition = (
      oci_core_network_security_group_security_rule.web["tcp-80"].source == "0.0.0.0/0" &&
      oci_core_network_security_group_security_rule.web["tcp-443"].source == "0.0.0.0/0" &&
      oci_core_network_security_group_security_rule.web["udp-443"].source == "0.0.0.0/0"
    )
    error_message = "HTTP, HTTPS and HTTP/3 must be open to the internet."
  }

  assert {
    condition     = oci_core_network_security_group_security_rule.pmtu.icmp_options[0].type == 3 && oci_core_network_security_group_security_rule.pmtu.icmp_options[0].code == 4
    error_message = "ICMP type 3 code 4 must be allowed for path MTU discovery."
  }

  assert {
    condition     = oci_core_instance.host.create_vnic_details[0].assign_public_ip == "false"
    error_message = "With a reserved IP the VNIC must not get an ephemeral public IP."
  }

  assert {
    condition     = oci_core_public_ip.reserved[0].lifetime == "RESERVED"
    error_message = "The public IP must be reserved so it survives instance replacement."
  }
}

run "ssh_only_from_admin_cidrs" {
  command = plan

  variables {
    admin_ssh_cidrs = ["192.0.2.10/32", "198.51.100.0/24"]
  }

  assert {
    condition     = length(oci_core_network_security_group_security_rule.ssh) == 2
    error_message = "One SSH rule per admin CIDR is expected."
  }

  assert {
    condition     = oci_core_network_security_group_security_rule.ssh["192.0.2.10/32"].source == "192.0.2.10/32"
    error_message = "SSH rules must use the admin CIDRs as source."
  }
}

run "ephemeral_public_ip_when_not_reserved" {
  command = plan

  variables {
    reserve_public_ip = false
  }

  assert {
    condition     = length(oci_core_public_ip.reserved) == 0
    error_message = "No reserved IP must be created when reserve_public_ip is false."
  }

  assert {
    condition     = oci_core_instance.host.create_vnic_details[0].assign_public_ip == "true"
    error_message = "Without a reserved IP the VNIC needs an ephemeral public IP."
  }
}

run "outputs_are_wired" {
  command = plan

  assert {
    condition     = output.public_ip == "203.0.113.10"
    error_message = "public_ip must be the reserved IP."
  }

  assert {
    condition     = output.instance_id == "ocid1.instance.oc1.test"
    error_message = "instance_id must be the host instance."
  }

  assert {
    condition     = output.nsg_id == "ocid1.networksecuritygroup.oc1.test"
    error_message = "nsg_id must be the host NSG (the deploy workflow adds temporary SSH rules to it)."
  }

  assert {
    condition     = output.subnet_id == "ocid1.subnet.oc1.test" && output.compartment_id == var.compartment_ocid
    error_message = "subnet_id and compartment_id must be wired."
  }

  assert {
    condition     = output.data_volume_id == "ocid1.volume.oc1.test"
    error_message = "data_volume_id must be the data volume."
  }
}

run "no_admin_keys_means_no_metadata_keys" {
  command = plan

  assert {
    condition     = !contains(keys(oci_core_instance.host.metadata), "ssh_authorized_keys")
    error_message = "Without admin keys the instance metadata must not carry an empty key list."
  }
}
