# Plan-only tests of the compute and storage of the oci-compose-host module.
#
# They run with a mocked OCI provider, so they need no cloud credentials and
# create nothing. Plan-only runs also avoid the cleanup destroy, which the
# data volume's prevent_destroy would (correctly) refuse.

mock_provider "oci" {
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
}

variables {
  compartment_ocid       = "ocid1.compartment.oc1..test"
  deploy_ssh_public_keys = ["ssh-ed25519 AAAATESTDEPLOY deploy@test"]
  admin_ssh_public_keys  = ["ssh-ed25519 AAAATESTADMIN admin@test"]
}

run "defaults_plan_within_always_free" {
  command = plan

  assert {
    condition     = oci_core_instance.host.shape == "VM.Standard.A1.Flex"
    error_message = "The host must use the Always Free Ampere A1 shape."
  }

  assert {
    condition     = oci_core_instance.host.shape_config[0].ocpus == 2 && oci_core_instance.host.shape_config[0].memory_in_gbs == 12
    error_message = "Defaults must be the whole Always Free A1 allowance: 2 OCPUs, 12 GB."
  }

  assert {
    condition     = oci_core_instance.host.source_details[0].boot_volume_size_in_gbs == "50"
    error_message = "The boot volume must default to 50 GB."
  }

  assert {
    condition     = oci_core_volume.data.size_in_gbs == "100"
    error_message = "The data volume must default to 100 GB."
  }

  assert {
    condition     = oci_core_instance.host.source_details[0].source_id == "ocid1.image.oc1.uk-london-1.newest"
    error_message = "The newest matching Ubuntu image must be selected."
  }

  assert {
    condition     = oci_core_instance.host.availability_domain == "Uocm:UK-LONDON-1-AD-1"
    error_message = "availability_domain_index 0 must select the first AD."
  }

  assert {
    condition     = oci_core_volume.data.availability_domain == oci_core_instance.host.availability_domain
    error_message = "The data volume must live in the instance's AD to be attachable."
  }

  assert {
    condition     = oci_core_volume_attachment.data.attachment_type == "paravirtualized"
    error_message = "The data volume must be attached paravirtualized (no iSCSI setup)."
  }
}

run "availability_domain_is_selectable" {
  command = plan

  variables {
    availability_domain_index = 2
  }

  assert {
    condition     = oci_core_instance.host.availability_domain == "Uocm:UK-LONDON-1-AD-3"
    error_message = "availability_domain_index must pick the matching AD."
  }
}

run "explicit_image_overrides_lookup" {
  command = plan

  variables {
    image_ocid = "ocid1.image.oc1.uk-london-1.pinned"
  }

  assert {
    condition     = oci_core_instance.host.source_details[0].source_id == "ocid1.image.oc1.uk-london-1.pinned"
    error_message = "image_ocid must override the image lookup."
  }
}

run "cloud_init_hardens_the_host_and_keeps_data" {
  command = plan

  assert {
    condition     = can(yamldecode(base64decode(oci_core_instance.host.metadata["user_data"])))
    error_message = "The rendered cloud-init must be valid YAML."
  }

  assert {
    condition = alltrue([
      for needle in [
        "ssh-ed25519 AAAATESTDEPLOY deploy@test", # deploy key rendered
        "PasswordAuthentication no",              # no password logins
        "docker-compose-plugin",                  # compose v2 from Docker's repo
        "blkid -p \"$disk\"",                     # low-level probe of the volume
        "2) mkfs.ext4",                           # format only on "no signature"
        "refusing to format",                     # any other blkid error aborts
        "RequiresMountsFor=/data",                # docker waits for /data
        "nofail",                                 # a missing volume never blocks boot
        "\"max-size\": \"10m\"",                  # bounded container logs
      ] : strcontains(base64decode(oci_core_instance.host.metadata["user_data"]), needle)
    ])
    error_message = "cloud-init must install the deploy key, harden SSH, install compose, protect /data and rotate logs."
  }

  assert {
    condition     = oci_core_instance.host.metadata["ssh_authorized_keys"] == "ssh-ed25519 AAAATESTADMIN admin@test"
    error_message = "Admin keys must go to the default user through instance metadata."
  }
}
