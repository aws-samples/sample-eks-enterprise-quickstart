# Regression guard for the AL2023 nodeadm bootstrap contract.
#
# History: a "Fix nodeadm bootstrap" change once moved NodeConfig into a
# cloud-boothook that hand-wrote nodeconfig.yaml and called `nodeadm init`
# directly. On AL2023 EKS AMIs the shipped nodeadm-config.service parses
# user-data BEFORE cloud-init boothooks run, fails with "no config in chain",
# and that failure hard-blocks nodeadm-run.service (Requires=) — kubelet never
# starts and the node never joins. These tests pin the correct shape so the
# regression can't silently return.
#
# Pure templatefile() rendering — runs in CI with no AWS provider/credentials.

run "self_managed_render" {
  command = plan

  variables {
    node_management = "self_managed"
  }

  # --- The contract: NodeConfig is a standalone node.eks.aws MIME part ---
  assert {
    condition     = output.system_nodeconfig_part_count == 1
    error_message = "system user-data must contain exactly one standalone 'application/node.eks.aws' MIME part (nodeadm-config.service parses it)."
  }
  assert {
    condition     = output.gpu_nodeconfig_part_count == 1
    error_message = "gpu user-data must contain exactly one standalone 'application/node.eks.aws' MIME part."
  }

  # --- The anti-pattern: no manual `nodeadm init` in the boothook ---
  assert {
    condition     = output.system_manual_nodeadm_init_count == 0
    error_message = "system boothook must NOT call `nodeadm init` manually — let nodeadm-config.service consume the MIME part."
  }
  assert {
    condition     = output.gpu_manual_nodeadm_init_count == 0
    error_message = "gpu boothook must NOT call `nodeadm init` manually — let nodeadm-config.service consume the MIME part."
  }

  # --- MIME structure: standard multipart header is present ---
  assert {
    condition     = strcontains(output.system_userdata, "Content-Type: multipart/mixed; boundary=\"==BOUNDARY==\"")
    error_message = "system user-data must be a multipart/mixed MIME document."
  }

  # --- self_managed must embed labels (EKS NG API no longer injects them) ---
  assert {
    condition     = strcontains(output.system_userdata, "--node-labels=workload-type=eks-utils")
    error_message = "self_managed system NodeConfig must carry kubelet --node-labels."
  }
  assert {
    condition     = strcontains(output.gpu_userdata, "--node-labels=workload-type=gpu,gpu-instance-type=p5.48xlarge,purchase-option=od")
    error_message = "self_managed gpu NodeConfig must carry the per-NG kubelet --node-labels."
  }
  assert {
    condition     = strcontains(output.gpu_userdata, "--register-with-taints=nvidia.com/gpu=true:NoSchedule")
    error_message = "self_managed gpu NodeConfig must carry the nvidia.com/gpu taint."
  }

  # --- GPU-specific: SystemdCgroup overlay + reload workaround preserved ---
  assert {
    condition     = strcontains(output.gpu_userdata, "SystemdCgroup = true")
    error_message = "gpu NodeConfig must pin SystemdCgroup=true via containerd.config overlay."
  }
  assert {
    condition     = strcontains(output.gpu_boothook, "systemctl restart containerd")
    error_message = "gpu boothook must keep the containerd reload workaround (loads the SystemdCgroup overlay into the running daemon)."
  }

  # --- local-ssd label was intentionally dropped (runtime-probed, can't be static) ---
  assert {
    condition     = !strcontains(output.gpu_userdata, "local-ssd")
    error_message = "gpu user-data must not reference the runtime-probed local-ssd label (removed when NodeConfig moved to a static MIME part)."
  }

  # --- containerd content-store integrity (blob-not-found regression guard) ---
  # Applied to ALL FOUR provisioning paths (system, gpu, karpenter x86 +
  # graviton). Each assertion pins one element of the fix so the original race
  # (stop||true -> rsync/cp||true -> umount-without-sync -> start) and the
  # node-never-joins regressions (masked-without-reachable-unmask) can't return.

  # 1. mask containerd up front so it never starts on the root volume.
  assert {
    condition     = alltrue([for k, v in output.mask_containerd_count : v >= 1])
    error_message = "every boothook must `systemctl mask containerd` before the LVM migration (prevents the blob-not-found race). Offending paths render mask 0 times."
  }
  # 2. mask must be paired with a happy-path unmask, or kubelet never starts.
  assert {
    condition     = alltrue([for k, v in output.unmask_containerd_count : v >= 1])
    error_message = "every boothook must `systemctl unmask containerd` after migration (otherwise the node never joins)."
  }
  # 3. unmask must be REACHABLE on failure: an EXIT trap unmasks containerd so a
  #    `set -e` abort mid-migration can't leave it permanently masked.
  assert {
    condition     = alltrue([for k, v in output.unmask_trap_count : v >= 1])
    error_message = "every boothook must install `trap '... unmask containerd ...' EXIT` right after masking — otherwise a mid-migration failure under set -e strands containerd masked and the node never joins."
  }
  # 4. wait for the running containerd to exit before touching its data dir
  #    (root cause #1: stopped-without-waiting raced the content-store copy).
  assert {
    condition     = alltrue([for k, v in output.wait_for_exit_count : v >= 1])
    error_message = "every boothook must wait for containerd to exit (`pgrep -x containerd` loop) before migrating its data dir."
  }
  # 5. fail-fast migration form present (positive guard): the mount-swap must be
  #    gated on rsync success (`if rsync ...; then <swap>; else <abandon>`).
  assert {
    condition     = alltrue([for k, v in output.failfast_rsync_count : v >= 1])
    error_message = "every boothook must gate the mount-swap on `if rsync -aHAX ...` so a failed copy is never mounted over /var/lib/containerd."
  }
  # 6. NO swallowed copy errors — neither rsync||true nor cp||true (root cause
  #    #2; cp||true is the pre-fix form and must not silently return).
  assert {
    condition     = alltrue([for k, v in output.swallow_copy_error_count : v == 0])
    error_message = "no boothook may swallow a content-store copy error (`rsync ... || true` or `cp ... || true`) — a partial store must fail-fast."
  }
  # 7. a `sync` must sit BETWEEN the rsync and the umount (root cause #3).
  assert {
    condition     = alltrue([for k, v in output.sync_before_umount_count : v >= 1])
    error_message = "every boothook must `sync` between the rsync and the umount (force blob data onto EBS before the mount swap)."
  }
  # 8. awslabs/amazon-eks-ami#2122 guard: on rsync failure the migration must be
  #    ABANDONED (keep the AMI's root-volume /var/lib/containerd with its
  #    pre-cached localhost/kubernetes/pause), NOT wiped-and-mounted-empty.
  assert {
    condition     = alltrue([for k, v in output.wipe_target_count : v == 0])
    error_message = "no boothook may `rm -rf` the migration target — wiping then mounting an empty LV drops the pre-cached pause image and reproduces amazon-eks-ami#2122 (node never joins). Abandon the migration instead."
  }
  # 9. the failure branch must tear down the half-built LV so a reboot doesn't
  #    remount an empty volume over the intact root-volume content store.
  assert {
    condition     = alltrue([for k, v in output.failure_lvremove_count : v >= 1])
    error_message = "every boothook's rsync-failure branch must `lvremove` the half-built lv_containerd so a reboot doesn't remount an empty LV over /var/lib/containerd."
  }
  # 10. M1: karpenter inline disk selection must distinguish EBS from Instance
  #     Store via the device model, or containerd could land on ephemeral NVMe.
  assert {
    condition     = alltrue([for k, v in output.karpenter_ebs_model_check_count : v >= 1])
    error_message = "karpenter EC2NodeClass boothooks must select the data disk by EBS device model ('Elastic Block Store'), not just 'first non-root disk' — otherwise containerd can be striped onto Instance Store and lose its content store on stop/start."
  }
  # 11. M1: the unsafe 'first non-root disk' lsblk|awk one-liner must not return.
  assert {
    condition     = alltrue([for k, v in output.karpenter_unsafe_lsblk_awk_count : v == 0])
    error_message = "karpenter boothooks must NOT use the unsafe `lsblk | awk '$1!=r {print}'` first-non-root-disk selection (M1) — it can pick an Instance Store disk."
  }
  # 12. M2: the GPU containerd reload must be guarded (it is the only start of
  #     containerd on the GPU happy path, under set -e).
  assert {
    condition     = output.gpu_guarded_restart_count >= 1
    error_message = "gpu boothook must guard `systemctl restart containerd` (use `if ! systemctl restart containerd`) — a bare restart under set -e would abort bringup with containerd stopped (node NotReady)."
  }

  # --- EFA userspace follows the AMI's installer release ---
  # 13. version comes from the AMI's own installer record, so the EFA kmod,
  #     rdma-core and libfabric always come from one release.
  assert {
    condition     = output.gpu_efa_reads_ami_record_count == 1 && strcontains(output.gpu_boothook, "s/^# EFA installer version:")
    error_message = "gpu boothook must read the EFA installer version from the AMI record /opt/amazon/efa_installed_packages (keeps kmod/rdma-core/libfabric on one release)."
  }
  # 14. the pinned variable is only the fallback, and is rendered as such.
  assert {
    condition     = strcontains(output.gpu_boothook, "EFA_FALLBACK_VERSION=\"1.48.0\"")
    error_message = "gpu boothook must render efa_installer_version as EFA_FALLBACK_VERSION (used only when the AMI has no record)."
  }
  # 15. tarball must be GPG-verified against the AWS EFA key fingerprint
  #     (AWS EFA docs) before the installer runs.
  assert {
    condition     = strcontains(output.gpu_boothook, "VALIDSIG .* 4E9091BCBB97A96B26B15E59A05480B1DD2D3CCC$")
    error_message = "gpu boothook must verify the EFA tarball signature against fingerprint 4E9091BCBB97A96B26B15E59A05480B1DD2D3CCC."
  }
  # 15b. ...and the verification must not depend on gpg-agent / gpgv /
  #      --trust-model, none of which exist in AL2023's gnupg2-minimal.
  assert {
    condition     = output.gpu_efa_gpg_dearmor_count == 1 && output.gpu_efa_gpg_keyring_verify_count == 1 && output.gpu_efa_gpg_import_count == 0 && output.gpu_efa_gpg_trust_model_count == 0
    error_message = "gpu boothook must verify the EFA tarball via a dearmored keyring (gpg --dearmor + --no-default-keyring --keyring), never gpg --import / --trust-model (fail on AL2023 gnupg2-minimal: no gpg-agent)."
  }
  # 16. keep the AMI's kmod: exactly one invocation, with --skip-kmod and
  #     never --minimal (which would drop libfabric-aws / openmpi5-aws).
  assert {
    condition     = output.gpu_efa_installer_invocation_count == 1 && output.gpu_efa_installer_skip_kmod_count == 1 && output.gpu_efa_installer_minimal_count == 0
    error_message = "gpu boothook must invoke ./efa_installer.sh exactly once, with --skip-kmod and without --minimal."
  }
  # 18. default containerd_storage (ebs) keeps the boothook migration and does
  #     NOT hand containerd to nodeadm localStorage.
  assert {
    condition     = output.gpu_nodeconfig_local_storage_strategy == "" && output.gpu_mask_containerd_count >= 1 && output.gpu_rsync_migration_count >= 1
    error_message = "containerd_storage=ebs must keep the boothook LVM migration (mask + rsync) and must not set NodeConfig localStorage."
  }
  # 17. the installer's exit code must not be masked by a `| tail` pipe.
  assert {
    condition     = output.gpu_efa_installer_tail_pipe_count == 0
    error_message = "gpu boothook must not pipe efa_installer.sh into tail (the pipeline status would be tail's, hiding installer failures)."
  }
}

run "managed_render" {
  command = plan

  variables {
    node_management = "managed"
  }

  # The MIME part contract holds in managed mode too.
  assert {
    condition     = output.system_nodeconfig_part_count == 1
    error_message = "managed system user-data must still contain exactly one 'application/node.eks.aws' MIME part."
  }
  assert {
    condition     = output.gpu_nodeconfig_part_count == 1
    error_message = "managed gpu user-data must still contain exactly one 'application/node.eks.aws' MIME part."
  }
  assert {
    condition     = output.system_manual_nodeadm_init_count == 0
    error_message = "managed system boothook must NOT call `nodeadm init` manually."
  }
  assert {
    condition     = output.gpu_manual_nodeadm_init_count == 0
    error_message = "managed gpu boothook must NOT call `nodeadm init` manually."
  }

  # In managed mode EKS injects labels/taints via the NodeGroup API — the
  # NodeConfig must NOT duplicate them.
  assert {
    condition     = !strcontains(output.system_userdata, "--node-labels")
    error_message = "managed system NodeConfig must NOT embed kubelet --node-labels (EKS NG API injects them)."
  }
  assert {
    condition     = !strcontains(output.gpu_userdata, "--node-labels")
    error_message = "managed gpu NodeConfig must NOT embed kubelet --node-labels (EKS NG API injects them)."
  }
  assert {
    condition     = !strcontains(output.gpu_userdata, "--register-with-taints")
    error_message = "managed gpu NodeConfig must NOT embed taints (EKS NG API injects nvidia.com/gpu)."
  }

  # SystemdCgroup overlay is mode-independent and must persist in managed mode.
  assert {
    condition     = strcontains(output.gpu_userdata, "SystemdCgroup = true")
    error_message = "gpu NodeConfig must pin SystemdCgroup=true in managed mode too."
  }
}

run "efa_userspace_disabled" {
  command = plan

  variables {
    install_efa_userspace = false
  }

  # install_efa_userspace=false must render no EFA userspace install at all.
  assert {
    condition     = output.gpu_efa_installer_invocation_count == 0 && output.gpu_efa_reads_ami_record_count == 0
    error_message = "install_efa_userspace=false must not render the EFA userspace install block."
  }
  # The rest of bringup is unaffected.
  assert {
    condition     = output.gpu_nodeconfig_part_count == 1 && output.gpu_guarded_restart_count >= 1
    error_message = "disabling EFA userspace must not change the rest of the gpu user-data."
  }
}

run "gpu_containerd_instance_store" {
  command = plan

  variables {
    containerd_storage = "instance_store"
    enable_local_lvm   = false
  }

  # nodeadm localStorage owns containerd: RAID0 in the NodeConfig part, and
  # the boothook must NOT run its own EBS migration (it would mask containerd
  # and wait for a data disk that isn't attached in this mode).
  assert {
    condition     = output.gpu_nodeconfig_local_storage_strategy == "RAID0"
    error_message = "instance_store must set NodeConfig spec.instance.localStorage.strategy = RAID0 (parsed from the node.eks.aws part)."
  }
  assert {
    condition     = output.gpu_mask_containerd_count == 0 && output.gpu_rsync_migration_count == 0
    error_message = "instance_store must not render the boothook EBS migration (mask containerd / rsync)."
  }
  # The rest of bringup is unaffected.
  assert {
    condition     = output.gpu_nodeconfig_part_count == 1 && output.gpu_manual_nodeadm_init_count == 0
    error_message = "instance_store must keep exactly one standalone node.eks.aws part and no manual nodeadm init."
  }
  assert {
    # Issue #27: no boothook containerd/kubelet (re)start on instance_store —
    # nodeadm-run restarts both after the localStorage RAID0 bind mount.
    condition     = output.gpu_guarded_restart_count == 0 && output.gpu_efa_installer_invocation_count == 1
    error_message = "instance_store must NOT (re)start containerd/kubelet in the boothook (issue #27) and must keep the EFA userspace install."
  }
}

# AWS Neuron (Trainium / Inferentia) render: same AL2023 bootstrap contract
# (one standalone NodeConfig part, no manual nodeadm init, guarded containerd
# restart, EFA userspace install) but WITHOUT the NVIDIA containerd runtime
# overlay and the g7 open-kmod fixup.
run "neuron_render" {
  command = plan

  variables {
    node_management    = "self_managed"
    accelerator_vendor = "neuron"
  }

  assert {
    condition     = output.gpu_nodeconfig_part_count == 1
    error_message = "Neuron user-data must contain exactly one standalone 'application/node.eks.aws' MIME part."
  }
  assert {
    condition     = output.gpu_manual_nodeadm_init_count == 0
    error_message = "Neuron boothook must NOT call `nodeadm init` manually."
  }
  assert {
    condition     = !output.gpu_nodeconfig_has_containerd
    error_message = "Neuron NodeConfig must not carry a spec.containerd overlay (it only holds the NVIDIA runtime SystemdCgroup pin)."
  }
  assert {
    condition     = !output.gpu_has_nvidia_runtime_overlay
    error_message = "Neuron user-data must not mention the NVIDIA containerd runtime."
  }
  assert {
    condition     = !output.gpu_has_kmod_fixup
    error_message = "Neuron boothook must not carry the NVIDIA g7 open-kmod fixup."
  }
  assert {
    condition     = strcontains(output.gpu_userdata, "--register-with-taints=aws.amazon.com/neuron=true:NoSchedule")
    error_message = "self_managed Neuron NodeConfig must register the aws.amazon.com/neuron taint."
  }
  assert {
    condition     = strcontains(output.gpu_userdata, "--node-labels=workload-type=neuron,")
    error_message = "self_managed Neuron NodeConfig must label workload-type=neuron."
  }
  assert {
    condition     = output.gpu_guarded_restart_count == 0
    error_message = "Neuron boothook must NOT (re)start containerd/kubelet: nodeadm-run starts them after localStorage (live trn2 regression)."
  }
  assert {
    condition     = output.gpu_efa_installer_invocation_count == 1
    error_message = "Neuron boothook must keep exactly one EFA userspace installer invocation."
  }
}

run "nvidia_render_keeps_overlay" {
  command = plan

  assert {
    condition     = output.gpu_nodeconfig_has_containerd
    error_message = "NVIDIA NodeConfig must keep the spec.containerd runtime overlay."
  }
  assert {
    condition     = output.gpu_has_kmod_fixup
    error_message = "NVIDIA boothook must keep the g7 open-kmod fixup."
  }
}

# --- EFA-GDA host prerequisites (gpu_enable_efa_gda) ---
# Off by default: nothing about PeerMappingOverride may render (the NVIDIA
# golden hashes in tests/gpu_containerd_storage pin the bytes as well).
run "efa_gda_off_by_default" {
  command = plan

  assert {
    condition     = !output.gpu_efa_gda_mentioned && output.gpu_efa_gda_reboot_count == 0
    error_message = "gpu_enable_efa_gda defaults to false and must not render the EFA-GDA snippet (PeerMappingOverride / fallback reboot)."
  }
}

run "efa_gda_enabled" {
  command = plan

  variables {
    enable_efa_gda = true
  }

  assert {
    condition     = output.gpu_efa_gda_conf_write_count == 1 && output.gpu_efa_gda_reboot_count == 1
    error_message = "enable_efa_gda must render exactly one modprobe.d write of NVreg_RegistryDwords and exactly one (guarded) reboot."
  }
  assert {
    condition     = strcontains(output.gpu_boothook, "efa_gda_dwords=\"$${efa_gda_dwords:+$efa_gda_dwords;}PeerMappingOverride=1\"")
    error_message = "PeerMappingOverride=1 must be appended to any existing NVreg_RegistryDwords, not overwrite it."
  }
  assert {
    condition     = strcontains(output.gpu_boothook, "elif [ -e \"$efa_gda_marker\" ]; then")
    error_message = "the fallback reboot must be guarded by a marker on the root volume (never reboot twice)."
  }
  # Ordering: after the g7 fixup (also a one-shot reboot), before any
  # containerd / LVM work and before the EFA userspace install, so the reboot
  # does not interrupt or repeat the rest of bringup.
  assert {
    condition = (
      output.gpu_boothook_offset.efa_gda > output.gpu_boothook_offset.kmod_fixup &&
      output.gpu_boothook_offset.efa_gda < output.gpu_boothook_offset.mask &&
      output.gpu_boothook_offset.efa_gda < output.gpu_boothook_offset.restart &&
      output.gpu_boothook_offset.efa_gda < output.gpu_boothook_offset.efa_userspace
    )
    error_message = "the EFA-GDA snippet must sit after the g7 open-kmod fixup and before containerd masking/restart and the EFA userspace install: ${jsonencode(output.gpu_boothook_offset)}"
  }
  # The boothook MIME part is declared charset="us-ascii".
  assert {
    condition     = output.efa_gda_snippet_non_ascii_count == 0
    error_message = "the EFA-GDA snippet must be ASCII-only (the boothook part is declared charset=\"us-ascii\")."
  }
  # Bootstrap contract unchanged.
  assert {
    condition     = output.gpu_nodeconfig_part_count == 1 && output.gpu_manual_nodeadm_init_count == 0 && output.gpu_guarded_restart_count >= 1
    error_message = "enabling EFA-GDA must not change the rest of the gpu user-data contract."
  }
}

run "efa_gda_enabled_instance_store" {
  command = plan

  variables {
    enable_efa_gda     = true
    containerd_storage = "instance_store"
    enable_local_lvm   = false
  }

  # No boothook LVM migration and (issue #27) no boothook containerd/kubelet
  # restart in this mode: nodeadm-run, which builds the RAID0 and starts both
  # daemons, runs after cloud-final, i.e. after a fallback reboot. The snippet
  # must still precede the EFA userspace install.
  assert {
    condition     = output.gpu_efa_gda_conf_write_count == 1 && output.gpu_boothook_offset.mask == -1 && output.gpu_boothook_offset.restart == -1 && output.gpu_boothook_offset.efa_gda >= 0 && output.gpu_boothook_offset.efa_gda < output.gpu_boothook_offset.efa_userspace
    error_message = "instance_store + enable_efa_gda must render the snippet (no containerd restart, issue #27) before the EFA userspace install: ${jsonencode(output.gpu_boothook_offset)}"
  }
  assert {
    condition     = output.gpu_nodeconfig_local_storage_strategy == "RAID0"
    error_message = "instance_store must keep NodeConfig localStorage RAID0 with EFA-GDA enabled."
  }
}

run "efa_gda_ignored_on_neuron" {
  command = plan

  variables {
    enable_efa_gda     = true
    accelerator_vendor = "neuron"
  }

  assert {
    condition     = !output.gpu_efa_gda_mentioned && output.gpu_efa_gda_reboot_count == 0
    error_message = "Neuron nodegroups must never render the NVIDIA PeerMappingOverride snippet."
  }
}
