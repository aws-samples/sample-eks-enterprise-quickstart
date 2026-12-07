#!/usr/bin/env bash
# safe-destroy.sh — tear down the EKS stack in the right order.
#
# Why this exists
# ---------------
# providers.tf wires `kubernetes` and `helm` providers to the cluster's
# endpoint via `aws eks get-token` exec auth. During `terraform destroy`
# Terraform deletes resources in reverse-dependency order, BUT the
# provider config itself is not part of the dependency graph: if the
# cluster is torn down (or kubelet fails) before all helm releases /
# K8s resources are removed, those resources fail to delete because
# their provider can no longer authenticate, and state gets stuck with
# orphans.
#
# This script forces the right order:
#   1. helm uninstall karpenter-pools, then delete any remaining Karpenter
#      NodePools / EC2NodeClasses and wait until they and their NodeClaims
#      are gone — while the Karpenter controller (and its ServiceAccount /
#      Pod Identity) is still running to clear the
#      karpenter.k8s.aws/termination finalizers
#   2. helm uninstall karpenter, then every other release we manage
#      (reverse install order)
#   3. kubectl delete the ServiceAccounts we manage — each only after its
#      release is confirmed gone
#      (Pod Identity associations are removed by Terraform, but SAs
#       lingering with stale annotations confuse re-applies)
#   4. terraform destroy the rest
#
# If helm or kubectl cannot reach the cluster (region unresolved,
# `aws eks update-kubeconfig` fails, or the API does not answer), the whole
# cleanup is skipped (with the error shown): a partial cleanup that deletes
# controller SAs while their releases still run is worse than none.
# Skipping it while state still holds helm_release / kubernetes_* resources
# would hand the teardown order back to `terraform destroy`, which can remove
# the Karpenter controller before its NodePools / EC2NodeClasses (finalizer
# deadlock, orphaned GPU instances). So in that case the script STOPS before
# `terraform destroy` (exit 3) unless --force is given.
#
# Region
# ------
# The region is the stack's own var.aws_region (required in tfvars, used by
# the aws provider and by the helm/kubernetes exec auth in providers.tf),
# read from state. First non-empty value wins:
#   1. `terraform output -raw aws_region`
#   2. the `--region` in `terraform output -raw kubeconfig_command`
#      (states last applied before the aws_region output existed)
#   3. $AWS_REGION
# There is no hard-coded default and `aws configure get region` is not
# consulted. If $AWS_REGION is set but differs from the state's region, the
# state's region is used (with a warning). If no region can be resolved, the
# cleanup is skipped (see above).
#
# Usage:
#   ./scripts/safe-destroy.sh [--auto-approve] [--var-file PATH] [--force]
#
#   --auto-approve   pass -auto-approve to terraform destroy
#   --var-file PATH  pass -var-file=PATH to terraform destroy
#   --force          run terraform destroy even though the helm/kubectl
#                    cleanup was skipped while state still holds
#                    helm_release / kubernetes_* resources. Use only when the
#                    cluster API is really gone (and Karpenter-launched
#                    instances have been checked by hand)
#
# Env:
#   AWS_PROFILE   — passed through to aws/helm/kubectl
#   AWS_REGION    — fallback region only (see "Region")
#   CLUSTER_NAME  — auto-detected from terraform output if unset
#
# Exit codes:
#   0 — clean teardown
#   1 — terraform destroy failed (manual intervention required), or bad args
#   2 — pre-destroy cleanup failed but destroy continued and succeeded
#   3 — cleanup skipped (cluster unreachable) while state still holds
#       helm_release / kubernetes_* resources; nothing was destroyed
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="$(dirname "${SCRIPT_DIR}")"

AUTO_APPROVE=""
VAR_FILE=""
FORCE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --auto-approve) AUTO_APPROVE="-auto-approve"; shift ;;
    --var-file)     VAR_FILE="-var-file=$2"; shift 2 ;;
    --force)        FORCE=1; shift ;;
    -h|--help)
      # Print the leading comment block (minus the shebang).
      awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
      exit 0
      ;;
    *) echo "unknown arg: $1" >&2; exit 1 ;;
  esac
done

cd "${TF_DIR}" || exit 1

CLEANUP_FAILED=0
cleanup_error() {
  echo "    ERROR: $*" >&2
  CLEANUP_FAILED=1
}

# Set when the whole helm/kubectl cleanup did not run (cluster unreachable);
# gates terraform destroy below.
CLEANUP_SKIPPED=0
skip_cleanup() {
  cleanup_error "$*"
  CLEANUP_SKIPPED=1
}

# k8s_state_resources: prints the managed helm_release / kubernetes_*
# addresses in state (data sources excluded; module prefixes stripped only
# for matching). Non-zero if state cannot be read.
k8s_state_resources() {
  local list
  list="$(terraform state list)" || return 1
  printf '%s\n' "${list}" | awk '
    { a = $0; while (sub(/^module\.[^.]+\./, "", a) > 0) {} }
    a ~ /^(helm_release|kubernetes_[a-z0-9_]+)\./ { print $0 }'
}

# resolve_region: sets REGION / REGION_SRC (see "Region" in the header).
resolve_region() {
  REGION="$(terraform output -raw aws_region 2>/dev/null || true)"
  REGION_SRC="terraform output aws_region"
  if [ -z "${REGION}" ]; then
    REGION="$(terraform output -raw kubeconfig_command 2>/dev/null \
      | sed -nE 's/.*--region[ =]([a-z0-9-]+).*/\1/p' || true)"
    REGION_SRC="terraform output kubeconfig_command"
  fi
  if [ -z "${REGION}" ]; then
    REGION="${AWS_REGION:-}"
    REGION_SRC="AWS_REGION"
  fi
  if [ -n "${REGION}" ] && [ "${REGION_SRC}" != "AWS_REGION" ] \
     && [ -n "${AWS_REGION:-}" ] && [ "${AWS_REGION}" != "${REGION}" ]; then
    echo "WARN: AWS_REGION=${AWS_REGION} differs from the stack's region ${REGION} (${REGION_SRC}); using ${REGION}."
  fi
}

NS="kube-system"
# Release names that were present and failed to uninstall (space-delimited;
# bash 3.2-compatible, no associative arrays).
FAILED_RELEASES=" "

# helm_release_present <namespace> <release>: 0 = present, 1 = absent.
# Uses the listing captured by helm_refresh_list (errors there are fatal for
# the cleanup, so "absent" really means absent, never "helm errored").
HELM_LIST_KS=""
helm_refresh_list() {
  # --all: also match releases stuck in pending-* / uninstalling / failed.
  HELM_LIST_KS="$("${HELM[@]}" list -n "${NS}" --all --short)"
}
helm_release_present() {
  printf '%s\n' "${HELM_LIST_KS}" | grep -qx "$1"
}

# helm_uninstall <release> <timeout>
helm_uninstall() {
  local release="$1" timeout="$2"
  if helm_release_present "${release}"; then
    echo "  - uninstalling ${release}"
    if ! "${HELM[@]}" uninstall "${release}" -n "${NS}" --wait --timeout "${timeout}"; then
      cleanup_error "helm uninstall ${release} failed"
      FAILED_RELEASES="${FAILED_RELEASES}${release} "
      return 1
    fi
  else
    echo "  - ${release}: not installed, skip"
  fi
  return 0
}

release_failed() {
  case "${FAILED_RELEASES}" in *" $1 "*) return 0 ;; esac
  return 1
}

# kdelete <description> <kubectl delete args...>: --ignore-not-found makes
# "absent" a success, so any non-zero exit is a real error — shown, not
# swallowed.
kdelete() {
  local what="$1"; shift
  if ! "${KUBECTL[@]}" delete "$@" --ignore-not-found; then
    cleanup_error "failed to delete ${what}"
    return 1
  fi
}

# karpenter_crs_remaining: prints remaining Karpenter CRs (empty = none).
# Returns non-zero if the API could not be queried.
karpenter_crs_remaining() {
  local kinds="" crd
  for crd in nodepools.karpenter.sh nodeclaims.karpenter.sh ec2nodeclasses.karpenter.k8s.aws; do
    local found
    found="$("${KUBECTL[@]}" get crd "${crd}" --ignore-not-found -o name)" || return 1
    [ -n "${found}" ] && kinds="${kinds:+${kinds},}${crd}"
  done
  [ -z "${kinds}" ] && return 0
  "${KUBECTL[@]}" get "${kinds}" -o name
}

# Resolve cluster name.
CLUSTER_NAME="${CLUSTER_NAME:-$(terraform output -raw cluster_name 2>/dev/null || true)}"
REGION=""
REGION_SRC=""
if [ -n "${CLUSTER_NAME}" ]; then
  resolve_region
fi
if [ -z "${CLUSTER_NAME}" ]; then
  echo "WARN: cannot resolve cluster_name from terraform output; skipping helm/kubectl cleanup."
  echo "      Run 'terraform destroy' directly if the state is already broken."
  CLEANUP_SKIPPED=1
elif [ -z "${REGION}" ]; then
  skip_cleanup "cannot resolve the region: no aws_region / kubeconfig_command terraform output and AWS_REGION is unset; skipping helm/kubectl cleanup."
  echo "      Set AWS_REGION to the cluster's region (var.aws_region in your tfvars) and re-run." >&2
else
  echo "==> Resolving kubeconfig for ${CLUSTER_NAME} in ${REGION} (from ${REGION_SRC})..."
  if aws eks update-kubeconfig --name "${CLUSTER_NAME}" --region "${REGION}" --alias "${CLUSTER_NAME}" >/dev/null; then
    # kubectl takes --context, helm takes --kube-context. helm rejects
    # --context ("unknown flag"), which used to be swallowed by 2>/dev/null
    # and made every release look "not installed".
    KUBECTL=(kubectl --context="${CLUSTER_NAME}")
    HELM=(helm --kube-context="${CLUSTER_NAME}")

    echo "==> Checking helm / kubectl access..."
    if ! "${KUBECTL[@]}" get namespace "${NS}" -o name >/dev/null; then
      skip_cleanup "kubectl cannot reach the cluster (context ${CLUSTER_NAME}); skipping helm/kubectl cleanup"
    elif ! helm_refresh_list; then
      skip_cleanup "helm cannot list releases in ${NS} (context ${CLUSTER_NAME}); skipping helm/kubectl cleanup"
    else
      echo "==> Karpenter: NodePools / EC2NodeClasses first, controller last..."
      # karpenter-pools (bedag/raw) renders the NodePools / EC2NodeClasses.
      # Their finalizers are cleared by the Karpenter controller, which needs
      # its ServiceAccount (Pod Identity) to terminate instances — so the
      # controller and SA must outlive every Karpenter CR.
      helm_uninstall karpenter-pools 10m
      # Stray CRs (kubectl-applied, or left by a failed uninstall). Deleting
      # a NodePool deletes its NodeClaims (= instances); an EC2NodeClass
      # waits on the termination finalizer until its NodeClaims are gone.
      KARPENTER_CLEAN=1
      if ! remaining="$(karpenter_crs_remaining)"; then
        cleanup_error "cannot list Karpenter custom resources"
        KARPENTER_CLEAN=0
      elif [ -n "${remaining}" ]; then
        echo "  - deleting remaining Karpenter custom resources:"
        printf '%s\n' "${remaining}" | sed 's/^/      /'
        "${KUBECTL[@]}" delete nodepools.karpenter.sh --all --ignore-not-found --timeout=5m \
          || cleanup_error "failed to delete Karpenter NodePools"
        "${KUBECTL[@]}" delete ec2nodeclasses.karpenter.k8s.aws --all --ignore-not-found --timeout=10m \
          || cleanup_error "failed to delete Karpenter EC2NodeClasses"
        if ! remaining="$(karpenter_crs_remaining)"; then
          cleanup_error "cannot list Karpenter custom resources"
          KARPENTER_CLEAN=0
        elif [ -n "${remaining}" ]; then
          cleanup_error "Karpenter custom resources still present:"
          printf '%s\n' "${remaining}" | sed 's/^/      /' >&2
          KARPENTER_CLEAN=0
        fi
      fi
      if [ "${KARPENTER_CLEAN}" -eq 1 ] && release_failed karpenter-pools; then
        # The CRs are gone, so a release left in "uninstalling" can now be
        # removed without waiting on finalizers.
        helm_refresh_list || cleanup_error "helm list failed"
        if helm_release_present karpenter-pools; then
          echo "  - retrying uninstall of karpenter-pools (its resources are gone)"
          if "${HELM[@]}" uninstall karpenter-pools -n "${NS}" --timeout 2m; then
            FAILED_RELEASES="${FAILED_RELEASES// karpenter-pools / }"
          else
            cleanup_error "helm uninstall karpenter-pools failed again"
          fi
        fi
      fi
      if [ "${KARPENTER_CLEAN}" -eq 1 ] && ! release_failed karpenter-pools; then
        helm_uninstall karpenter 5m
      else
        cleanup_error "keeping the karpenter release and sa/karpenter: Karpenter CRs are not fully gone, and the controller is needed to clear their finalizers. Fix them, then re-run this script."
        FAILED_RELEASES="${FAILED_RELEASES}karpenter "
      fi

      echo "==> Helm uninstall (reverse install order)..."
      # Other releases are independent but share the same cluster.
      # Added 2026-05-22: dcgm-exporter, node-problem-detector (standard mode);
      # gpu-operator lives in its own namespace and is handled below.
      # Added with Neuron support: neuron-helm-chart (modules/eks-neuron-stack,
      # install_neuron_stack = true) — installed after the core addons, so it
      # goes before aws-load-balancer-controller / cluster-autoscaler.
      # neuron-monitor-servicemonitor (bedag/raw, install_neuron_monitor +
      # neuron_monitor_service_monitor) goes first: it depends on the Neuron
      # stack's Service.
      # Not here: aws-fsx-csi-driver (and the EBS / EFS / S3 CSI drivers) are
      # EKS managed addons (aws_eks_addon), not helm releases; terraform
      # destroy deletes the addon together with its fsx-csi-controller-sa.
      for release in nvidia-device-plugin dcgm-exporter node-problem-detector neuron-monitor-servicemonitor neuron-helm-chart aws-load-balancer-controller cluster-autoscaler; do
        helm_uninstall "${release}" 5m
      done

      # Operator-mode artifacts: helm release lives in its own ns/gpu-operator,
      # and the namespace itself must be removed for a clean state.
      if ! gpu_op="$("${HELM[@]}" list -n gpu-operator --all --short)"; then
        cleanup_error "helm cannot list releases in gpu-operator"
      elif printf '%s\n' "${gpu_op}" | grep -qx "gpu-operator"; then
        echo "  - uninstalling gpu-operator (ns=gpu-operator)"
        "${HELM[@]}" uninstall gpu-operator -n gpu-operator --wait --timeout 10m \
          || cleanup_error "helm uninstall gpu-operator failed"
      fi
      kdelete "ns/gpu-operator" namespace gpu-operator --timeout=120s

      # Standalone health-check resources (kubectl-managed in bash path,
      # terraform-managed in tf path — but safe-destroy runs before the
      # helm/k8s API is torn down, so pre-clean either way).
      kdelete "ds/gpu-health-check" daemonset gpu-health-check -n "${NS}" --timeout=60s
      kdelete "clusterrolebinding/gpu-health-check" clusterrolebinding gpu-health-check --timeout=30s
      kdelete "clusterrole/gpu-health-check" clusterrole gpu-health-check --timeout=30s
      kdelete "sa/gpu-health-check" serviceaccount gpu-health-check -n "${NS}" --timeout=30s

      # Neuron-node EFA device plugin (kubernetes_daemon_set_v1 in
      # modules/eks-neuron-stack; separate from the GPU EFA DaemonSet).
      kdelete "ds/aws-efa-k8s-device-plugin-neuron" daemonset aws-efa-k8s-device-plugin-neuron -n "${NS}" --timeout=60s

      # neuron-monitor (install_neuron_monitor; kubernetes_* resources in
      # modules/eks-neuron-stack). RBAC objects exist only with
      # neuron_monitor_pod_attribution; --ignore-not-found covers both cases.
      kdelete "ds/neuron-monitor" daemonset neuron-monitor -n "${NS}" --timeout=60s
      kdelete "svc/neuron-monitor" service neuron-monitor -n "${NS}" --timeout=30s
      kdelete "clusterrolebinding/neuron-monitor" clusterrolebinding neuron-monitor --timeout=30s
      kdelete "clusterrole/neuron-monitor" clusterrole neuron-monitor --timeout=30s
      kdelete "sa/neuron-monitor" serviceaccount neuron-monitor -n "${NS}" --timeout=30s

      echo "==> Deleting ServiceAccounts that Terraform won't clean by itself..."
      # <sa>:<owning release>. An SA is deleted only once its release is
      # gone: a controller that loses its SA loses its AWS credentials and
      # can no longer clear the finalizers it owns. Helm releases only:
      # managed-addon SAs (e.g. fsx-csi-controller-sa) belong to the addon,
      # which is still running here, and go away with terraform destroy.
      for pair in karpenter:karpenter cluster-autoscaler:cluster-autoscaler \
                  aws-load-balancer-controller:aws-load-balancer-controller; do
        sa="${pair%%:*}"; release="${pair#*:}"
        if release_failed "${release}"; then
          echo "  - sa/${sa}: kept (release ${release} is still installed)"
          continue
        fi
        kdelete "sa/${sa}" serviceaccount "${sa}" -n "${NS}" --timeout=30s
      done
    fi
  else
    skip_cleanup "aws eks update-kubeconfig --name ${CLUSTER_NAME} --region ${REGION} failed (region from ${REGION_SRC}); skipping helm/kubectl cleanup."
  fi
fi

# Gate: without the cleanup above, terraform destroy decides the teardown
# order of the helm releases / K8s objects still in state — and can remove
# the Karpenter controller (or its SA / Pod Identity) before the NodePools /
# EC2NodeClasses whose finalizers it must clear. Stop unless --force.
if [ "${CLEANUP_SKIPPED}" -eq 1 ]; then
  if k8s_left="$(k8s_state_resources)"; then
    k8s_hdr="state still holds K8s-API resources:"
  else
    k8s_hdr="terraform state list failed, so it is unknown which K8s-API resources are left."
    k8s_left="(unknown)"
  fi
  if [ -n "${k8s_left}" ]; then
    echo "" >&2
    echo "==> The helm/kubectl cleanup did not run, and ${k8s_hdr}" >&2
    printf '%s\n' "${k8s_left}" | sed 's/^/      /' >&2
    if [ "${FORCE}" -eq 1 ]; then
      echo "    --force given: continuing to terraform destroy anyway." >&2
    else
      echo "    Not running terraform destroy (it could deadlock on Karpenter finalizers" >&2
      echo "    and leave Karpenter-launched instances running). Fix the cluster access" >&2
      echo "    and re-run this script, e.g.:" >&2
      if [ -z "${CLUSTER_NAME}" ]; then
        echo "      - cluster name: export CLUSTER_NAME=<cluster_name> (terraform output had none)" >&2
      elif [ "${REGION_SRC}" = "AWS_REGION" ] || [ -z "${REGION}" ]; then
        echo "      - region: export AWS_REGION=<var.aws_region from your tfvars>" >&2
      else
        echo "      - region ${REGION} came from state (${REGION_SRC}); check that it is the cluster's" >&2
      fi
      echo "      - run from a host that can reach the private API endpoint (bastion)" >&2
      echo "      - check credentials: aws sts get-caller-identity" >&2
      echo "    If the cluster API is really gone, check for leftover Karpenter" >&2
      echo "    instances (tag karpenter.sh/nodepool), then re-run with --force." >&2
      exit 3
    fi
  fi
fi

echo ""
echo "==> Running terraform destroy..."
terraform destroy ${AUTO_APPROVE:+"${AUTO_APPROVE}"} ${VAR_FILE:+"${VAR_FILE}"} -input=false
RC=$?

if [ $RC -ne 0 ]; then
  echo ""
  echo "==> terraform destroy failed (rc=$RC). Common follow-ups:"
  echo "    1. Check stuck resources: terraform state list | grep -E 'helm_release|kubernetes_'"
  echo "    2. Force-remove from state if K8s API is dead:"
  echo "         terraform state rm <addr>"
  echo "    3. Re-run this script."
  exit 1
fi

if [ "${CLEANUP_FAILED}" -ne 0 ]; then
  echo ""
  echo "==> terraform destroy succeeded, but the pre-destroy cleanup reported errors (see ERROR lines above)."
  exit 2
fi

echo ""
echo "==> Clean teardown complete."
echo "    Don't forget the bootstrap-vpc/ stack:"
echo "      cd bootstrap-vpc && terraform destroy"
