#!/usr/bin/env bash
# Offline regression test for efa-gda-host-prereqs.sh (no AWS access, no GPU).
#
#   bash terraform/modules/gpu-instance-catalog/templates/efa-gda-host-prereqs_test.sh
#
# The snippet runs against a fake root (EFA_GDA_ROOT) holding modprobe.d,
# /proc/driver/nvidia/params and /sys/module/*, with stub systemctl /
# lsinitrd / dracut / sleep on PATH that record what they were asked to do.
# Covers: RegistryDwords merge, the reboot-at-most-once decision, waiting for
# nvidia-setup.service, the initramfs rebuild gate, and the kmod / gdrdrv
# report.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SNIPPET="$HERE/efa-gda-host-prereqs.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"

# systemctl stub:
#   cat nvidia-setup.service -> succeeds only if $STUB_HAS_SETUP_UNIT=1
#   is-active                -> pops the next state from $STUB_STATES (file)
#   --no-block reboot        -> recorded in $STUB_LOG
cat > "$WORK/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  cat) [ "${STUB_HAS_SETUP_UNIT:-0}" = 1 ] ;;
  is-active)
    s=$(head -n 1 "$STUB_STATES" 2>/dev/null || true)
    [ -n "$s" ] || s=active
    [ "$(wc -l < "$STUB_STATES" 2>/dev/null || echo 0)" -gt 1 ] && sed -i.bak 1d "$STUB_STATES"
    echo "$s"; [ "$s" = active ] ;;
  --no-block) echo "systemctl $*" >> "$STUB_LOG" ;;
  *) exit 0 ;;
esac
STUB
cat > "$WORK/bin/lsinitrd" <<'STUB'
#!/usr/bin/env bash
[ "${STUB_INITRD_HAS_NVIDIA:-0}" = 1 ] && echo "usr/lib/modules/6.12/extra/nvidia.ko.xz"
exit 0
STUB
cat > "$WORK/bin/dracut" <<'STUB'
#!/usr/bin/env bash
echo "dracut $*" >> "$STUB_LOG"
STUB
cat > "$WORK/bin/sleep" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$WORK/bin/"*

fail=0
ok() { echo "ok   - $1"; }
bad() { echo "FAIL - $1"; echo "       $2"; fail=1; }

# new_root <name>: fresh fake root; prints its path
new_root() {
  local r="$WORK/$1"
  mkdir -p "$r/etc/modprobe.d" "$r/proc/driver/nvidia" "$r/sys/module/efa" "$r/sys/module/gdrdrv"
  echo "3.3.1g" > "$r/sys/module/efa/version"
  echo "2.5" > "$r/sys/module/gdrdrv/version"
  echo "$r"
}
# run_snippet <root> [VAR=value ...]: runs the snippet like the boothook does
# (set -e), output in $r/out, stub calls in $r/log
run_snippet() {
  local r="$1"; shift
  : > "$r/log"
  env PATH="$WORK/bin:$PATH" EFA_GDA_ROOT="$r" EFA_GDA_WAIT_SEC=20 \
    STUB_LOG="$r/log" STUB_STATES="$r/states" "$@" \
    bash -e "$SNIPPET" > "$r/out" 2>&1 || { echo "snippet exited non-zero"; cat "$r/out"; return 1; }
}
conf_of() { cat "$1/etc/modprobe.d/zz-efa-gda-peermapping.conf"; }
want_conf() { # desc root expected-dwords
  local got; got=$(conf_of "$2")
  if [ "$got" = "options nvidia NVreg_RegistryDwords=\"$3\"" ]; then ok "$1"; else bad "$1" "got: $got"; fi
}
has() { if grep -q -- "$3" "$2"; then ok "$1"; else bad "$1" "'$3' not in $2: $(cat "$2")"; fi; }
hasnt() { if grep -q -- "$3" "$2"; then bad "$1" "'$3' unexpectedly in $2"; else ok "$1"; fi; }

# 1. driver loaded without the option, no marker -> write conf, reboot once
r=$(new_root loaded_no_pm)
echo 'RegistryDwords: ""' > "$r/proc/driver/nvidia/params"
run_snippet "$r"
want_conf "fresh node: conf holds only PeerMappingOverride=1" "$r" "PeerMappingOverride=1"
has  "fresh node: reboot requested" "$r/log" "systemctl --no-block reboot"
if [ -e "$r/var/lib/efa-gda-peermapping-rebooted" ]; then ok "fresh node: reboot marker written"; else bad "fresh node: reboot marker written" "missing"; fi
hasnt "fresh node: initramfs without nvidia is not rebuilt" "$r/log" "dracut"
hasnt "fresh node: report skipped before reboot" "$r/out" "efa kmod"

# 2. same, but the initramfs carries nvidia.ko -> dracut -f before the reboot
r=$(new_root initrd_nvidia)
echo 'RegistryDwords: ""' > "$r/proc/driver/nvidia/params"
run_snippet "$r" STUB_INITRD_HAS_NVIDIA=1
has "initramfs with nvidia.ko: dracut -f" "$r/log" "dracut -f"
has "initramfs with nvidia.ko: reboot requested" "$r/log" "reboot"

# 3. marker present but still not active -> WARN, never a second reboot
r=$(new_root loop_guard)
echo 'RegistryDwords: ""' > "$r/proc/driver/nvidia/params"
mkdir -p "$r/var/lib" && touch "$r/var/lib/efa-gda-peermapping-rebooted"
run_snippet "$r"
hasnt "after one reboot: no second reboot" "$r/log" "reboot"
has   "after one reboot: WARN" "$r/out" "WARN: PeerMappingOverride=1 still not active"

# 4. option active (every boot after the first) -> no reboot, report printed
r=$(new_root active)
echo 'RegistryDwords: "PeerMappingOverride=1"' > "$r/proc/driver/nvidia/params"
run_snippet "$r"
hasnt "active: no reboot" "$r/log" "reboot"
has   "active: reported" "$r/out" "PeerMappingOverride=1 is active"
has   "active: efa kmod reported" "$r/out" "efa kmod      : 3.3.1g"
hasnt "active: efa 3.3.1g raises no kmod WARN" "$r/out" "WARN: efa kmod"
has   "active: gdrdrv reported" "$r/out" "gdrdrv        : 2.5"

# 5. driver not loaded yet (no params) -> conf only, no reboot
r=$(new_root not_loaded)
run_snippet "$r"
hasnt "not loaded: no reboot" "$r/log" "reboot"
has   "not loaded: says it applies on load" "$r/out" "applies when it loads"

# 6. merge with another file's RegistryDwords; an explicit =0 is replaced
r=$(new_root merge)
echo 'options nvidia NVreg_RegistryDwords="RMFoo=0x1;PeerMappingOverride=0;RMBar=2" NVreg_EnableGpuFirmware=0' > "$r/etc/modprobe.d/40-site.conf"
echo 'RegistryDwords: "PeerMappingOverride=1"' > "$r/proc/driver/nvidia/params"
run_snippet "$r"
want_conf "merge: other dwords kept, PeerMappingOverride forced to 1" "$r" "RMFoo=0x1;RMBar=2;PeerMappingOverride=1"
run_snippet "$r"
want_conf "merge: idempotent on the next boot (own file not re-merged)" "$r" "RMFoo=0x1;RMBar=2;PeerMappingOverride=1"

# 7. unquoted value in /usr/lib/modprobe.d is picked up too
r=$(new_root unquoted)
mkdir -p "$r/usr/lib/modprobe.d"
echo 'options nvidia NVreg_RegistryDwords=RMBaz=3' > "$r/usr/lib/modprobe.d/nvidia.conf"
echo 'RegistryDwords: "RMBaz=3;PeerMappingOverride=1"' > "$r/proc/driver/nvidia/params"
run_snippet "$r"
want_conf "unquoted value in /usr/lib/modprobe.d merged" "$r" "RMBaz=3;PeerMappingOverride=1"

# 8. waits for nvidia-setup.service before judging (activating -> active)
r=$(new_root wait_setup)
echo 'RegistryDwords: "PeerMappingOverride=1"' > "$r/proc/driver/nvidia/params"
printf 'inactive\nactivating\nactive\n' > "$r/states"
run_snippet "$r" STUB_HAS_SETUP_UNIT=1
has "waits for nvidia-setup.service to become active" "$r/out" "nvidia-setup.service: active after 4 s"

# 9. wait is bounded when nvidia-setup.service never finishes
r=$(new_root wait_bounded)
printf 'inactive\n' > "$r/states"
run_snippet "$r" STUB_HAS_SETUP_UNIT=1
has "wait is bounded by EFA_GDA_WAIT_SEC" "$r/out" "after 20 s"

# 10. old efa kmod / missing gdrdrv -> WARN only, exit 0
r=$(new_root old_kmod)
echo "3.1.0g" > "$r/sys/module/efa/version"
rm -rf "$r/sys/module/gdrdrv"
echo 'RegistryDwords: "PeerMappingOverride=1"' > "$r/proc/driver/nvidia/params"
run_snippet "$r"
has "efa 3.1.0g: kmod WARN" "$r/out" "WARN: efa kmod 3.1.0 < 3.3.0"
has "no gdrdrv: WARN" "$r/out" "WARN: gdrdrv is not loaded"

# 11. the boothook part is declared charset="us-ascii": keep the snippet ASCII
if LC_ALL=C grep -q '[^[:print:][:space:]]' "$SNIPPET"; then
  bad "snippet is ASCII-only" "$(LC_ALL=C grep -n '[^[:print:][:space:]]' "$SNIPPET" | head -3)"
else
  ok "snippet is ASCII-only"
fi

if [ "$fail" -ne 0 ]; then echo "FAILED"; exit 1; fi
echo "all passed"
