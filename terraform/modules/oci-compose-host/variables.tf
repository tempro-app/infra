variable "compartment_ocid" {
  description = "OCID of the compartment that receives every resource of this module."
  type        = string
}

variable "name_prefix" {
  description = "Prefix of display names and DNS labels (lowercase letters and digits only)."
  type        = string
  default     = "tempro"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{0,11}$", var.name_prefix))
    error_message = "name_prefix must be 1-12 lowercase letters or digits and start with a letter (it is used as a DNS label)."
  }
}

variable "freeform_tags" {
  description = "Free-form tags added to every taggable resource."
  type        = map(string)
  default     = {}
}

# ---- Network -----------------------------------------------------------------

variable "vcn_cidr" {
  description = "CIDR of the VCN."
  type        = string
  default     = "10.20.0.0/16"
}

variable "subnet_cidr" {
  description = "CIDR of the public subnet (must be inside vcn_cidr)."
  type        = string
  default     = "10.20.1.0/24"
}

variable "admin_ssh_cidrs" {
  description = <<-EOT
    CIDRs allowed to reach SSH (22/tcp) permanently. Empty by default: CI opens
    a temporary /32 rule per run on the NSG instead. 0.0.0.0/0 is rejected.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for cidr in var.admin_ssh_cidrs : can(cidrhost(cidr, 0))])
    error_message = "Every admin_ssh_cidrs entry must be a valid IPv4 CIDR."
  }

  validation {
    condition     = alltrue([for cidr in var.admin_ssh_cidrs : !can(regex("/0$", cidr))])
    error_message = "admin_ssh_cidrs must not open SSH to the whole internet."
  }
}

variable "reserve_public_ip" {
  description = <<-EOT
    Attach a reserved public IP (survives instance replacement, so DNS and the
    pinned SSH host stay valid). When false the VNIC gets an ephemeral IP that
    changes whenever the instance is replaced.
  EOT
  type        = bool
  default     = true
}

# ---- Compute -----------------------------------------------------------------

variable "availability_domain_index" {
  description = <<-EOT
    Index (0-2) of the availability domain. A1 capacity is often exhausted:
    on "Out of host capacity" retry later or try another index.
  EOT
  type        = number
  default     = 0

  validation {
    condition     = contains([0, 1, 2], var.availability_domain_index)
    error_message = "availability_domain_index must be 0, 1 or 2."
  }
}

variable "ocpus" {
  description = "OCPUs of the VM.Standard.A1.Flex instance (Always Free allows 2 in total)."
  type        = number
  default     = 2

  validation {
    condition     = var.ocpus >= 1 && var.ocpus <= 2 && floor(var.ocpus) == var.ocpus
    error_message = "ocpus must be a whole number between 1 and 2 (Always Free A1 limit)."
  }
}

variable "memory_in_gbs" {
  description = "Memory of the instance in GB (Always Free allows 12 GB in total)."
  type        = number
  default     = 12

  validation {
    condition     = var.memory_in_gbs >= 1 && var.memory_in_gbs <= 12
    error_message = "memory_in_gbs must be between 1 and 12 (Always Free A1 limit)."
  }
}

variable "image_ocid" {
  description = "Pin a specific image OCID. Empty: newest Canonical Ubuntu 24.04 aarch64 image."
  type        = string
  default     = ""
}

variable "boot_volume_size_in_gbs" {
  description = "Boot volume size in GB (OCI minimum 50)."
  type        = number
  default     = 50

  validation {
    condition     = var.boot_volume_size_in_gbs >= 50 && floor(var.boot_volume_size_in_gbs) == var.boot_volume_size_in_gbs
    error_message = "boot_volume_size_in_gbs must be a whole number >= 50."
  }
}

variable "data_volume_size_in_gbs" {
  description = <<-EOT
    Size in GB of the block volume mounted at /data (PostgreSQL, backups, TLS
    state). Boot plus data must stay within the 200 GB Always Free storage.
  EOT
  type        = number
  default     = 100

  validation {
    condition     = var.data_volume_size_in_gbs >= 50 && floor(var.data_volume_size_in_gbs) == var.data_volume_size_in_gbs
    error_message = "data_volume_size_in_gbs must be a whole number >= 50 (OCI minimum)."
  }

  validation {
    condition     = var.boot_volume_size_in_gbs + var.data_volume_size_in_gbs <= 200
    error_message = "boot_volume_size_in_gbs + data_volume_size_in_gbs must not exceed 200 GB (Always Free block storage)."
  }
}

# ---- Access ------------------------------------------------------------------

variable "deploy_ssh_public_keys" {
  description = "Public keys of the `deploy` user that CI uses. It has no sudo, but it is in the docker group, which is root-equivalent on the host: treat these keys as root keys."
  type        = list(string)

  validation {
    condition     = length(var.deploy_ssh_public_keys) > 0
    error_message = "At least one deploy SSH public key is required."
  }
}

variable "admin_ssh_public_keys" {
  description = "Public keys of the default `ubuntu` admin user (sudo). May be empty."
  type        = list(string)
  default     = []
}
