# Input validations that keep the module inside the OCI Always Free limits.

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
}

run "rejects_more_than_two_ocpus" {
  command = plan
  variables {
    ocpus = 3
  }
  expect_failures = [var.ocpus]
}

run "rejects_zero_ocpus" {
  command = plan
  variables {
    ocpus = 0
  }
  expect_failures = [var.ocpus]
}

run "rejects_more_than_12_gb_memory" {
  command = plan
  variables {
    memory_in_gbs = 13
  }
  expect_failures = [var.memory_in_gbs]
}

run "rejects_boot_volume_below_50_gb" {
  command = plan
  variables {
    boot_volume_size_in_gbs = 47
  }
  expect_failures = [var.boot_volume_size_in_gbs]
}

run "rejects_data_volume_below_50_gb" {
  command = plan
  variables {
    data_volume_size_in_gbs = 49
  }
  expect_failures = [var.data_volume_size_in_gbs]
}

run "rejects_more_than_200_gb_of_block_storage" {
  command = plan
  variables {
    boot_volume_size_in_gbs = 100
    data_volume_size_in_gbs = 101
  }
  expect_failures = [var.data_volume_size_in_gbs]
}

run "rejects_public_ssh" {
  command = plan
  variables {
    admin_ssh_cidrs = ["0.0.0.0/0"]
  }
  expect_failures = [var.admin_ssh_cidrs]
}

run "rejects_invalid_cidr" {
  command = plan
  variables {
    admin_ssh_cidrs = ["not-a-cidr"]
  }
  expect_failures = [var.admin_ssh_cidrs]
}

run "rejects_out_of_range_availability_domain" {
  command = plan
  variables {
    availability_domain_index = 3
  }
  expect_failures = [var.availability_domain_index]
}

run "requires_a_deploy_key" {
  command = plan
  variables {
    deploy_ssh_public_keys = []
  }
  expect_failures = [var.deploy_ssh_public_keys]
}
