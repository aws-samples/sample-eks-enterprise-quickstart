variable "cluster_name" { type = string }
variable "cluster_endpoint" { type = string }
variable "cluster_ca" { type = string }
variable "cluster_security_group_id" { type = string }
variable "service_ipv4_cidr" { type = string }
variable "vpc_id" { type = string }
variable "region" { type = string }
variable "k8s_version" { type = string }

variable "gpu_ami_release_version" {
  type        = string
  description = <<EOT
EKS-optimized AL2023 NVIDIA AMI release tag, e.g. "v20260512". Empty = use
SSM 'recommended' (latest). Pin a specific version to keep the GPU runtime
stack reproducible: AMI ships with a specific containerd, nodeadm,
nvidia-driver, nvidia-container-toolkit, kernel module bundle, and a wrong
combination produces silent regressions (workload pod driver-injection failure
on v20260509-v20260512 with containerd 2.2.3 + toolkit 1.19; cgroupsPath
crash on the same window before nodeadm #2705 landed). Verified working
combinations should be recorded in docs/AMI_VERSIONS.md.

Ignored for NVIDIA nodegroups when gpu_custom_ami_id is set.

Applies to NVIDIA nodegroups; trn*/inf* nodegroups use
neuron_ami_release_version / neuron_custom_ami_id, but INHERIT this value
when neuron_ami_release_version is null (the default) and
neuron_custom_ami_id is empty — even when gpu_custom_ami_id is set. Set
neuron_ami_release_version ("" = SSM recommended, or a tag) to decouple;
otherwise a tag not published for the Neuron AMI fails the plan
(ParameterNotFound).
EOT
  default     = ""
}

variable "gpu_custom_ami_id" {
  type        = string
  description = <<EOT
Override the SSM-resolved AWS EKS-NVIDIA AMI with a fully-specified AMI ID.
Use this when the operator maintains a custom AMI baked from the EKS-NVIDIA
base — typical reasons: pre-installed corporate CA certificates, internal
monitoring agents, preloaded container images for faster cold start,
compliance audit trails. Empty (default) falls back to the SSM-resolved
AWS AMI selected by gpu_ami_release_version.

The custom AMI MUST derive from amazon-eks-node-al2023-*-nvidia-* and
preserve the EKS bootstrap chain (nodeadm + kubelet + nvidia-driver +
nvidia-container-toolkit jit-cdi config in /etc/containerd/config.toml).
Building from plain AL2023 is unsupported — see docs/AMI_VERSIONS.md for
the tightly-coupled-stack rationale.

g7 note: AWS's supported path for g7 is a custom AMI built with NVIDIA
driver 595 (the default AMI is still 580, whose nvidia-open allowlist has
no 0x2C3A). Build per awslabs/amazon-eks-ami doc/usage/g7-ami.md and pass
the resulting AMI here. 595 is incompatible with P3 / P3dn / G6f, so such
an AMI must not be shared with those instance types — give them their own
nodegroup on the default AMI. Without a 595 AMI the node userdata applies
an allowlist fixup so g7 still comes up on 580 (works empirically, not
AWS-supported); see templates/userdata.sh.tpl.

When set, gpu_ami_release_version is ignored for NVIDIA nodegroups only
(trn*/inf* nodegroups still inherit it via neuron_ami_release_version =
null).

gpu_custom_ami_id itself never applies to trn*/inf* nodegroups; they use
neuron_custom_ami_id.
EOT
  default     = ""

  validation {
    condition     = var.gpu_custom_ami_id == "" || can(regex("^ami-[0-9a-f]+$", var.gpu_custom_ami_id))
    error_message = "gpu_custom_ami_id must be empty or a valid AMI ID matching ^ami-[0-9a-f]+$."
  }
}

# -------------------------------------------------------------------
# AWS Neuron (Trainium / Inferentia) AMI selection. Only consulted for
# gpu_nodegroups entries whose gpu_type is classified as Neuron by
# modules/gpu-instance-catalog (trn* / inf*). The EKS AL2023 Neuron AMI is
# published for x86_64 only:
#   /aws/service/eks/optimized-ami/<k8s>/amazon-linux-2023/x86_64/neuron/recommended/image_id
#   /aws/service/eks/optimized-ami/<k8s>/amazon-linux-2023/x86_64/neuron/amazon-eks-node-al2023-x86_64-neuron-<k8s>-v<YYYYMMDD>/image_id
# -------------------------------------------------------------------
variable "neuron_ami_release_version" {
  type        = string
  default     = null
  nullable    = true
  description = "EKS AL2023 Neuron AMI release tag (vYYYYMMDD) for trn*/inf* nodegroups. null (default) = inherit gpu_ami_release_version (NVIDIA and Neuron AMIs share release tags); \"\" = SSM recommended; ignored when neuron_custom_ami_id is set. x86_64 only."

  validation {
    condition     = var.neuron_ami_release_version == null || can(regex("^(v[0-9]{8})?$", var.neuron_ami_release_version))
    error_message = "neuron_ami_release_version must be null, \"\" (recommended) or a release tag like \"v20261031\"."
  }
}

variable "neuron_custom_ami_id" {
  type        = string
  default     = ""
  description = "Override the SSM-resolved EKS AL2023 Neuron AMI with a fully-specified AMI ID. MUST derive from amazon-eks-node-al2023-x86_64-neuron-* (aws-neuronx-dkms + EFA minimal + nodeadm). Applies to trn*/inf* nodegroups only. When set, neuron_ami_release_version is ignored."

  validation {
    condition     = var.neuron_custom_ami_id == "" || can(regex("^ami-[0-9a-f]+$", var.neuron_custom_ami_id))
    error_message = "neuron_custom_ami_id must be empty or a valid AMI ID matching ^ami-[0-9a-f]+$."
  }
}

variable "private_subnet_ids" {
  type = list(string)
}

# gpu_type accepts NVIDIA (p*/g*) or AWS Neuron (trn*/inf*) instance types; the
# accelerator vendor is detected from the name (modules/gpu-instance-catalog
# neuron_instance_type_regex) and drives the per-nodegroup AMI, labels
# (workload-type=gpu|neuron), taint (nvidia.com/gpu | aws.amazon.com/neuron)
# and Cluster Autoscaler resource hints. NVIDIA and Neuron entries may coexist.
variable "gpu_nodegroups" {
  type = list(object({
    gpu_type                = string
    purchase_option         = string
    suffix                  = optional(string, "")
    subnet_ids              = optional(list(string))
    capacity_reservation_id = optional(string)
    placement_group         = optional(string, "none")
    desired_capacity        = optional(number, 0)
    min_size                = optional(number, 0)
    max_size                = optional(number, 8)
    containerd_storage      = optional(string) # ebs | instance_store; null = var.containerd_storage
  }))
  default = []

  validation {
    condition = alltrue([
      for ng in var.gpu_nodegroups :
      contains(["ebs", "instance_store"], ng.containerd_storage != null ? ng.containerd_storage : "ebs")
    ])
    error_message = "gpu_nodegroups[].containerd_storage must be \"ebs\" or \"instance_store\" (or omitted to use the module default)."
  }

  # nodeadm localStorage RAID0 claims EVERY Instance Store NVMe disk, so it
  # cannot coexist with the local-LVM scratch volume (which stripes the same
  # disks). Module-wide because enable_local_lvm is module-wide.
  validation {
    condition = !var.enable_local_lvm || alltrue([
      for ng in var.gpu_nodegroups :
      (ng.containerd_storage != null ? ng.containerd_storage : var.containerd_storage) == "ebs"
    ])
    error_message = "containerd_storage = \"instance_store\" (nodeadm localStorage RAID0 over all Instance Store NVMe disks) is mutually exclusive with enable_local_lvm / gpu_enable_local_lvm (the scratch LVM stripes the same disks). Set gpu_enable_local_lvm = false; with instance_store, emptyDir volumes already land on the NVMe RAID, or use hostPath under /mnt/k8s-disks/0/."
  }

  # Module is conditionally instantiated by root via `count = install_gpu_nodegroups ? 1 : 0`.
  # If the module exists we require at least one nodegroup — empty list is meaningless.
  validation {
    condition     = length(var.gpu_nodegroups) >= 1
    error_message = "gpu_nodegroups must contain at least one entry when install_gpu_nodegroups=true."
  }

  validation {
    condition = alltrue([
      for ng in var.gpu_nodegroups :
      contains(["od", "spot", "odcr", "cb"], ng.purchase_option)
    ])
    error_message = "Each gpu_nodegroups[].purchase_option must be one of: od, spot, odcr, cb."
  }

  validation {
    # Reject both "field omitted" (optional default → null) and "field
    # set to null" for ODCR/CB. NOTE: coalesce() can't be used here —
    # Terraform's coalesce rejects BOTH null AND "", which would throw
    # on every spot/od entry (legitimately has no CR id). Explicit
    # null-check is the only correct form.
    condition = alltrue([
      for ng in var.gpu_nodegroups :
      ng.purchase_option != "odcr" && ng.purchase_option != "cb" || (ng.capacity_reservation_id != null && ng.capacity_reservation_id != "")
    ])
    error_message = "purchase_option=odcr|cb requires capacity_reservation_id."
  }

  validation {
    condition = alltrue([
      for ng in var.gpu_nodegroups :
      contains(["none", "cluster"], ng.placement_group)
    ])
    error_message = "placement_group must be 'none' or 'cluster'."
  }
}

variable "root_volume_size" {
  type    = number
  default = 50
}

variable "data_volume_size" {
  type    = number
  default = 100
}

variable "install_efa_userspace" {
  type    = bool
  default = true
}

variable "enable_efa_gda" {
  type        = bool
  default     = false
  description = "Prepare NVIDIA GPU nodes for EFA-GDA (GPU-initiated RDMA over EFA: NCCL_GIN_TYPE=5, e.g. DeepEP v2): the boothook loads the nvidia driver with NVreg_RegistryDwords=\"PeerMappingOverride=1\" (at most one extra reboot on the first boot of a new instance, normally none) and logs the efa kmod (needs >= 3.3.0, i.e. AMI >= v20260827) and gdrdrv state. Neuron nodegroups ignore it. See the root variable gpu_enable_efa_gda."
}

variable "efa_installer_version" {
  type        = string
  description = "FALLBACK aws-efa-installer version for node userdata, e.g. \"1.48.0\". The EKS GPU AMI ships only kernel-side EFA (kmod + rdma-core, installed by efa_installer.sh --minimal at AMI build time); userspace (libfabric-aws + openmpi5-aws) is fetched from https://efa-installer.amazonaws.com at first boot. Userdata reads the AMI's installer version from /opt/amazon/efa_installed_packages and installs the userspace from that SAME release, so kmod/rdma-core/libfabric never drift; this value is used only when the AMI carries no such record (e.g. a custom AMI). Empty = use \"latest\" (not recommended for production)."
  default     = "1.48.0"

  validation {
    condition     = can(regex("^(latest|[0-9]+\\.[0-9]+\\.[0-9]+)?$", var.efa_installer_version))
    error_message = "efa_installer_version must be empty, \"latest\", or an X.Y.Z version such as \"1.48.0\"."
  }
}

variable "enable_local_lvm" {
  type    = bool
  default = true
}

variable "local_lvm_vg_name" {
  type    = string
  default = "vg_local"
}

variable "local_lvm_lv_name" {
  type    = string
  default = "lv_scratch"
}

variable "local_lvm_mount" {
  type    = string
  default = "/data"
}

variable "local_lvm_fs" {
  type    = string
  default = "xfs"
}

variable "local_lvm_stripe_kb" {
  type    = number
  default = 256
}

variable "ec2_key_name" {
  type    = string
  default = ""
}

# Note: helm/kubernetes resources for the K8s GPU stack
# (nvidia-device-plugin, EFA device plugin, dcgm-exporter, etc.) live in
# the eks-gpu-stack module. This module is now AWS-only (IAM/SG/LT/NG).

variable "node_management" {
  type        = string
  default     = "managed"
  description = <<-EOT
    GPU node group provisioning mode (applies to ALL entries in
    gpu_nodegroups — per-entry overrides are not supported).

      - "managed" (default): EKS Managed Node Group (aws_eks_node_group).
        EKS owns the underlying ASG, including self-healing (terminates +
        replaces unhealthy instances → instance IDs change), AZ rebalancing,
        and rolling updates. CA discovery tags are applied to the EKS-owned
        ASGs via aws_autoscaling_group_tag.

      - "self_managed": Customer-owned ASGs (aws_autoscaling_group, one per
        gpu_nodegroups entry) with all ASG-driven self-healing disabled
        (suspended_processes = [ReplaceUnhealthy, AZRebalance], no
        instance_refresh, lifecycle ignore_changes on desired_capacity).
        Instance IDs are stable until you explicitly retire them via:
            aws autoscaling terminate-instance-in-auto-scaling-group \
              --instance-id <id> --should-decrement-desired-capacity
        You take ownership of K8s version upgrades (cordon → drain →
        terminate → CA brings up replacement). cluster-autoscaler is
        required for elastic scaling — set var.install_cluster_autoscaler
        true (this stack installs ours) or deploy your own.

    Cross-module convention: when this is "self_managed", set
    var.node_management on eks-system-nodegroup to the same value. Mixing
    modes inside one cluster is not supported by this stack.

    See docs/SELF_MANAGED_NG.md for the full design + operational runbook.
  EOT

  validation {
    condition     = contains(["managed", "self_managed"], var.node_management)
    error_message = "node_management must be 'managed' or 'self_managed'."
  }
}

variable "asg_suspended_processes" {
  type        = list(string)
  default     = ["ReplaceUnhealthy", "AZRebalance"]
  description = <<-EOT
    ASG processes to suspend when node_management = "self_managed".
    Default disables ALL ASG-driven self-healing:
      - ReplaceUnhealthy: prevents ASG from terminating + replacing
        health-check-failed instances (which would change instance ID).
      - AZRebalance: prevents ASG from terminating instances in
        over-populated AZs.

    NOT suspended (validation rejects suspending these):
      - Launch: needed by Cluster Autoscaler to scale up.
      - Terminate: needed by 'terminate-instance-in-auto-scaling-group
        --instance-id ...' for targeted retirement.
      - HealthCheck: kept enabled so unhealthy instances are still flagged
        (visibility), they're just not auto-replaced.

    Ignored when node_management = "managed".
  EOT

  validation {
    condition     = !contains(var.asg_suspended_processes, "Launch")
    error_message = "Suspending 'Launch' breaks scale-up (Cluster Autoscaler can't add capacity). Remove from list."
  }

  validation {
    condition     = !contains(var.asg_suspended_processes, "Terminate")
    error_message = "Suspending 'Terminate' breaks targeted retirement (terminate-instance-in-auto-scaling-group fails). Remove from list."
  }
}

variable "extra_asg_tags" {
  type        = map(string)
  default     = {}
  description = "Extra tags applied to every self-managed GPU ASG (e.g. cost-allocation tags Owner / CostCenter / Environment). Ignored when node_management = \"managed\" — for managed NGs, attach tags via aws_eks_node_group.tags upstream."
}

variable "containerd_storage" {
  type        = string
  default     = "ebs"
  description = "Default /var/lib/containerd backing store for nodegroups that don't set gpu_nodegroups[].containerd_storage: \"ebs\" (dedicated gp3 data volume + LVM, migrated by the boothook) or \"instance_store\" (nodeadm localStorage RAID0 over all Instance Store NVMe disks; no data EBS volume; ephemeral). See the root variable gpu_containerd_storage."

  validation {
    condition     = contains(["ebs", "instance_store"], var.containerd_storage)
    error_message = "containerd_storage must be \"ebs\" or \"instance_store\"."
  }
}
