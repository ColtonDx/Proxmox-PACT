################################################################################
# Universal Proxmox VM Customization Template
#
# This Packer template can build images for multiple distributions by passing
# the 'distro' variable. Supported distros:
#   - debian12, debian13
#   - ubuntu2204, ubuntu2404, ubuntu2604, ubuntu2610
#   - fedora44, fedora45
#
# Usage:
#   packer build -var "distro=debian12" -var-file=vars.json universal.pkr.hcl
#
################################################################################

packer {
  required_plugins {
    proxmox = {
      version = ">= 1.2.4"
      source  = "github.com/hashicorp/proxmox"
    }
    ansible = {
      # The old "< 1.1.4" ceiling existed because 1.1.4 stopped attaching binaries to
      # GitHub Releases, which the pinned Packer 1.11.2 still fetched from. Packer 1.16
      # resolves plugins from the HashiCorp release site, so the ceiling is no longer
      # needed - and lifting it picks up the x/crypto and x/net security bumps in 1.1.5+.
      version = ">= 1.1.6"
      source  = "github.com/hashicorp/ansible"
    }
  }
}

# Variable Definitions
variable "proxmox_api_url" {
  type        = string
  description = "URL of the Proxmox API"
}

variable "proxmox_api_token_id" {
  type        = string
  description = "Proxmox API token ID"
}

variable "proxmox_api_token_secret" {
  type        = string
  sensitive   = true
  description = "Proxmox API token secret"
}

variable "proxmox_insecure_skip_tls_verify" {
  type        = bool
  default     = true
  description = "Skip TLS verification of the Proxmox API certificate. Defaults to true because Proxmox ships a self-signed certificate; set to false once the API has a trusted certificate (build.sh --packer-verify-tls)."
}

variable "vm_tags" {
  type        = string
  default     = "pact"
  description = "Tags (semicolon-separated) put on the VM Packer creates. build.sh passes the PACT ownership tags so an interrupted run's leftovers can be recognised."
}

variable "proxmox_target_node" {
  type        = string
  sensitive   = true
  description = "Proxmox target node name"
}

variable "proxmox_storage" {
  type        = string
  description = "Proxmox storage pool name"
}

variable "vmid" {
  type        = string
  description = "VM ID for the build"
}

variable "clone_vm_id" {
  type        = number
  description = "VMID of the base template to clone (the distro's base VMID: VMID_BASE + offset). Cloned by ID because Proxmox template names are not unique."
}

variable "distro" {
  type        = string
  description = "Distribution to build (debian12, debian13, ubuntu2204, ubuntu2404, ubuntu2604, ubuntu2610, fedora44, fedora45)"
}

variable "ansible_playbook" {
  type        = string
  default     = "./Ansible/Playbooks/image_customizations.yml"
  description = "Path to Ansible playbook for template customization"
}

variable "ansible_varfile" {
  type        = string
  default     = "./Ansible/Variables/vars.yml"
  description = "Path to Ansible variables file for playbook"
}

# Locals for distro-specific configuration
locals {
  distro_config = {
    debian12 = {
      vm_name = "PACT-Debian-12"
    }
    debian13 = {
      vm_name = "PACT-Debian-13"
    }
    ubuntu2204 = {
      vm_name = "PACT-Ubuntu-2204"
    }
    ubuntu2404 = {
      vm_name = "PACT-Ubuntu-2404"
    }
    ubuntu2604 = {
      vm_name = "PACT-Ubuntu-2604"
    }
    ubuntu2610 = {
      vm_name = "PACT-Ubuntu-2610"
    }
    fedora44 = {
      vm_name = "PACT-Fedora-44"
    }
    fedora45 = {
      vm_name = "PACT-Fedora-45"
    }
  }

  config     = local.distro_config[var.distro]
  build_time = timestamp()
}

# Resource Definition for the VM Template
source "proxmox-clone" "vm" {
  # Proxmox Connection Settings
  proxmox_url              = "${var.proxmox_api_url}"
  username                 = "${var.proxmox_api_token_id}"
  token                    = "${var.proxmox_api_token_secret}"
  insecure_skip_tls_verify = var.proxmox_insecure_skip_tls_verify

  # VM General Settings
  node                 = "${var.proxmox_target_node}"
  vm_id                = "${var.vmid}"
  vm_name              = local.config.vm_name
  template_description = "An Image Customized by Packer. Distribution: ${var.distro}. Build Date: ${local.build_time}"
  clone_vm_id          = var.clone_vm_id
  tags                 = var.vm_tags
  ssh_username         = "root"
  qemu_agent           = true

  # VM Hard Disk Settings
  scsi_controller = "virtio-scsi-pci"

  # VM CPU/MEM Settings
  cores    = "1"
  cpu_type = "host"
  memory   = "1024"

  # VM Network Settings
  network_adapters {
    model    = "virtio"
    bridge   = "vmbr0"
    firewall = "false"
  }

  ipconfig {
    ip = "dhcp"
  }

  # VM Cloud-Init Settings
  cloud_init              = true
  cloud_init_storage_pool = var.proxmox_storage
}

# Build Definition to create the VM Template
build {
  name    = "Clone VM"
  sources = ["proxmox-clone.vm"]

  # Wait for Cloud-Init to finish
  provisioner "shell" {
    inline = [
      "while [ ! -f /var/lib/cloud/instance/boot-finished ]; do echo 'Waiting for cloud-init...'; sleep 1; done"
    ]
  }

  # Run Ansible playbook for customization (handles updates and configuration)
  provisioner "ansible" {
    playbook_file   = var.ansible_playbook
    use_proxy       = false
    extra_arguments = ["-e", "@${var.ansible_varfile}", "-e", "distro=${var.distro}"]
  }

  # Generalize the Image
  provisioner "shell" {
    inline = [
      "sudo rm -f /etc/ssh/ssh_host_*",
      "sudo truncate -s 0 /etc/machine-id",
      "if command -v apt-get &> /dev/null; then sudo apt-get -y autoremove --purge && sudo apt-get clean; fi",
      "if command -v dnf &> /dev/null; then sudo dnf autoremove -y && sudo dnf clean all; fi",
      "sudo cloud-init clean",
      "sudo rm -f /etc/cloud/cloud.cfg.d/subiquity-disable-cloudinit-networking.cfg",
      "sudo rm -f /etc/NetworkManager/system-connections/*",
      "sudo sync",
      "sudo rm -rf /var/log/* /home/*/.bash_history"
    ]
  }
}
