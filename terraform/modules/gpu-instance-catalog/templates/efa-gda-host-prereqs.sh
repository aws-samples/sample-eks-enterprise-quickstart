# ============================================================
# EFA-GDA host prerequisites (gpu_enable_efa_gda = true; NVIDIA only)
# ============================================================
# EFA-GDA is GPU-initiated RDMA over EFA: NCCL_GIN_TYPE=5 for the NCCL device
# API (GIN), used e.g. by DeepEP v2. The GPU rings the EFA doorbells itself, so
# the EFA MMIO pages must be mapped into the GPU's address space. The NVIDIA
# driver only allows that peer mapping when it is loaded with
# NVreg_RegistryDwords="PeerMappingOverride=1"; without it EFA-GDA cannot be
# used (NCCL_GIN_TYPE=2, the CPU-proxy GIN, does not need it). Host side,
# EFA-GDA needs:
#   - efa kmod >= 3.3.0     EKS AL2023 NVIDIA AMI >= v20260827 (checked below)
#   - gdrdrv                loaded by the AMI's nvidia-setup.service (checked below)
#   - PeerMappingOverride=1 set here
# libfabric / aws-ofi-nccl / NCCL come from the workload image, not the host.
#
# The option only takes effect when the nvidia module is loaded. On the EKS
# AL2023 NVIDIA AMI, nvidia-setup.service modprobes it from the root filesystem
# in parallel with cloud-init; on a new instance's first boot it is normally
# still preparing the driver (copy + depmod) when this boothook runs, so
# writing the option here and waiting for that unit is enough: no reboot
# (observed on g6e.xlarge / v20261119: unit done 24 s after the option was
# written, option active). Only if the driver was already loaded without it
# does the node reboot ONCE (marker on the root volume). Every later boot
# (reboot, stop/start) finds the option active and does nothing.
# nodeadm-run.service is ordered After=cloud-final.service, so a reboot happens
# before the node sets up local storage or joins the cluster.
#
# A NVreg_RegistryDwords value set by another modprobe.d file (none on the EKS
# AMI today) is kept: PeerMappingOverride=1 is appended, not overwritten.
# Never aborts bringup: problems are only logged as WARN. Keep ASCII-only.
# EFA_GDA_ROOT / EFA_GDA_WAIT_SEC are test hooks (efa-gda-host-prereqs_test.sh);
# both are unset on real nodes.
echo "=== EFA-GDA host prerequisites ==="
efa_gda_root="${EFA_GDA_ROOT:-}"
efa_gda_conf="$efa_gda_root/etc/modprobe.d/zz-efa-gda-peermapping.conf"
efa_gda_marker="$efa_gda_root/var/lib/efa-gda-peermapping-rebooted"
efa_gda_params="$efa_gda_root/proc/driver/nvidia/params"

# 1. PeerMappingOverride=1 merged into any NVreg_RegistryDwords set elsewhere
#    (the last value found wins, as with modprobe; our own file is skipped so
#    re-running on every boot is idempotent).
efa_gda_existing=""
for efa_gda_f in "$efa_gda_root"/etc/modprobe.d/*.conf "$efa_gda_root"/run/modprobe.d/*.conf "$efa_gda_root"/usr/lib/modprobe.d/*.conf; do
  if [ ! -f "$efa_gda_f" ] || [ "$efa_gda_f" = "$efa_gda_conf" ]; then
    continue
  fi
  efa_gda_v=$(sed -n 's/^[[:space:]]*options[[:space:]][[:space:]]*nvidia[[:space:]].*NVreg_RegistryDwords="\{0,1\}\([^" ]*\).*/\1/p' "$efa_gda_f" | tail -n 1)
  if [ -n "$efa_gda_v" ]; then
    efa_gda_existing="$efa_gda_v"
  fi
done
efa_gda_dwords=$(printf '%s' "$efa_gda_existing" | tr ';' '\n' | grep -v -e '^PeerMappingOverride=' -e '^$' | paste -sd ';' - || true)
efa_gda_dwords="${efa_gda_dwords:+$efa_gda_dwords;}PeerMappingOverride=1"
mkdir -p "$(dirname "$efa_gda_conf")"
printf 'options nvidia NVreg_RegistryDwords="%s"\n' "$efa_gda_dwords" > "$efa_gda_conf"
echo "wrote $efa_gda_conf: $(cat "$efa_gda_conf")"

# 2. Let the AMI finish loading the driver (nvidia + gdrdrv) before judging.
#    nvidia-setup.service is not ordered after cloud-init, so waiting here
#    cannot deadlock. AMIs without that unit are not waited for.
if systemctl cat nvidia-setup.service >/dev/null 2>&1; then
  efa_gda_wait="${EFA_GDA_WAIT_SEC:-180}"
  efa_gda_i=0
  while [ "$efa_gda_i" -lt "$efa_gda_wait" ]; do
    efa_gda_state=$(systemctl is-active nvidia-setup.service 2>/dev/null || true)
    if [ "$efa_gda_state" = "active" ] || [ "$efa_gda_state" = "failed" ]; then
      break
    fi
    sleep 2
    efa_gda_i=$((efa_gda_i + 2))
  done
  echo "nvidia-setup.service: $(systemctl is-active nvidia-setup.service 2>/dev/null || true) after $efa_gda_i s"
fi

# 3. Reboot at most once if the running driver was loaded without the option.
if grep -q 'PeerMappingOverride=1' "$efa_gda_params" 2>/dev/null; then
  echo "PeerMappingOverride=1 is active"
elif [ ! -e "$efa_gda_params" ]; then
  echo "nvidia module not loaded yet; PeerMappingOverride=1 applies when it loads"
elif [ -e "$efa_gda_marker" ]; then
  echo "WARN: PeerMappingOverride=1 still not active after the one-time reboot; check $efa_gda_conf and the other modprobe.d files"
else
  echo "nvidia module was loaded without PeerMappingOverride=1; rebooting once to reload it"
  # Only an initramfs that carries the nvidia module needs rebuilding (the EKS
  # AMI loads it from the root filesystem, so this is normally skipped).
  if lsinitrd 2>/dev/null | grep -q '/nvidia\.ko'; then
    dracut -f || echo "WARN: dracut -f failed"
  fi
  mkdir -p "$(dirname "$efa_gda_marker")"
  touch "$efa_gda_marker"
  sync
  systemctl --no-block reboot
  exit 0
fi

# 4. Report the rest of the host side (log only).
efa_gda_kmod=$(cat "$efa_gda_root/sys/module/efa/version" 2>/dev/null || echo unknown)
efa_gda_kmod_num=$(printf '%s' "$efa_gda_kmod" | sed -n 's/^\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')
echo "efa kmod      : $efa_gda_kmod (EFA-GDA needs >= 3.3.0)"
if [ -z "$efa_gda_kmod_num" ]; then
  echo "WARN: efa kmod version unknown; EFA-GDA needs >= 3.3.0"
elif [ "$(printf '%s\n%s\n' 3.3.0 "$efa_gda_kmod_num" | sort -V | head -n 1)" != "3.3.0" ]; then
  echo "WARN: efa kmod $efa_gda_kmod_num < 3.3.0: NCCL_GIN_TYPE=5 (EFA-GDA) will not work; use an EKS AL2023 NVIDIA AMI >= v20260827"
fi
if [ -e "$efa_gda_root/sys/module/gdrdrv" ]; then
  echo "gdrdrv        : $(cat "$efa_gda_root/sys/module/gdrdrv/version" 2>/dev/null || echo loaded)"
else
  echo "WARN: gdrdrv is not loaded; EFA-GDA needs GDRCopy (gdrdrv)"
fi
echo "nvidia params : $(grep RegistryDwords "$efa_gda_params" 2>/dev/null | head -n 1 || true)"
