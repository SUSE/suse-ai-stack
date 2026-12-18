variable "region" {
  type        = string
  description = "AWS region"
}

variable "availability_zone" {
  type        = string
  description = "Availability zone for both subnets and hosts"
}

variable "name_prefix" {
  type        = string
  description = "Prefix for all resource names (your AWS resource prefix plus a suffix)"
}

variable "owner" {
  type        = string
  description = "Owner tag (your SUSE email address)"
}

variable "key_name" {
  type        = string
  description = "Name of the EC2 key pair to create; must not exist yet"
}

variable "public_key" {
  type        = string
  description = "SSH public key authorised on both hosts"
}

variable "controller_cidr" {
  type        = string
  description = "Public IP (/32) of the machine that runs hauler-lab; the only source allowed to SSH to the connected host"

  validation {
    condition     = can(cidrhost(var.controller_cidr, 0)) && !contains(["0.0.0.0/0", "::/0"], var.controller_cidr)
    error_message = "controller_cidr must be a specific CIDR (normally <your public IP>/32), never 0.0.0.0/0."
  }
}

variable "instance_type" {
  type    = string
  default = "m6i.large"
}

variable "root_volume_gb" {
  type        = number
  default     = 160
  description = "Root volume size. A full bundle (all blueprints, about 28 GB) exists several times: on the connected host as store, haul and archive; on the air-gapped host as archive, unpacked haul, temporary copy while loading, and store."
}

variable "with_rancher" {
  type        = bool
  default     = true
  description = "Create the Rancher host: one RKE2 node with cert-manager and Rancher, the cluster aif-airgap installs into"
}

variable "rancher_instance_type" {
  type        = string
  default     = "m6i.xlarge"
  description = "RKE2 plus Rancher need about 4 vCPU / 16 GB"
}

variable "rancher_volume_gb" {
  type        = number
  default     = 100
  description = "Root volume size of the Rancher host (RKE2, Rancher and the images AIF brings)"
}

variable "rancher_isolated" {
  type        = bool
  default     = false
  description = "false: the Rancher host may reach the internet (needed to install RKE2 and Rancher). true: it may talk inside the VPC only, like the air-gapped host. Set to true as soon as the installation is done."
}
