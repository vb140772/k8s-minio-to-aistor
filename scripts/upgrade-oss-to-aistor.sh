#!/usr/bin/env bash
# Copyright (C), MinIO, Inc.
# Licensed under the MinIO Software License.
# Use of this software is governed by your Enterprise Agreement with MinIO,
# or, if you do not have one, by the terms permitting a single non-production,
# internal evaluation instance only.
# See the LICENSE file for details.
#
# Automates the OSS → AIStor upgrade flow described in docs/UPGRADE_OSS_TO_AISTOR.md
# for non-operator OSS MinIO deployments.
#
# Behavior (high level):
# - Discovers the four OSS PVCs backing the MinIO StatefulSet in a namespace.
# - Ensures all backing PVs have reclaimPolicy=Retain (patches them if needed).
# - Deletes the OSS StatefulSet / services / secret.
# - Deletes the old OSS PVCs.
# - Clears claimRef on the retained PVs.
# - Creates new PVCs with AIStor naming, binding them to the existing PVs.
# - Installs or upgrades the AIStor operator (optional, if not already installed).
# - Installs or upgrades the AIStor ObjectStore Helm release and waits for readiness.
#
# Usage (from repo root, defaults to local repro topology):
#   ./scripts/upgrade-oss-to-aistor.sh \
#     --namespace minio-aks-dev \
#     --name myminio \
#     --pool pool-0 \
#     --values configs/objectstore-values.yaml \
#     --license-file license.yaml
#
# Flags:
#   --namespace/-n      Namespace of the OSS MinIO and target ObjectStore (default: minio-aks-dev)
#   --name              ObjectStore name (default: myminio)
#   --pool              Pool name (default: pool-0)
#   --values            Path to ObjectStore values file (default: configs/objectstore-values.yaml)
#   --license-file      Path to AIStor license file for operator install (default: license.yaml)
#   --dry-run           Print what would be done, but do not change the cluster
#   --yes               Do not prompt for confirmations
#   --help              Show usage
#
# All kubectl/helm command output is appended to a timestamped log file; the
# script prints only step checkboxes and completion status to the terminal.

set -euo pipefail

NS="minio-aks-dev"
OBJ_NAME="myminio"
POOL="pool-0"
VALUES_FILE="configs/objectstore-values.yaml"
LICENSE_FILE="license.yaml"
DRY_RUN=0
ASSUME_YES=0
LOGFILE=""

usage() {
  cat <<EOF
Usage: $0 [flags]

Flags:
  -n, --namespace NAMESPACE   Namespace with OSS MinIO and target ObjectStore (default: ${NS})
      --name NAME            ObjectStore name (default: ${OBJ_NAME})
      --pool POOL            Pool name (default: ${POOL})
      --values FILE          ObjectStore values file (default: ${VALUES_FILE})
      --license-file FILE    AIStor license file for operator install (default: ${LICENSE_FILE})
      --dry-run              Print planned actions without applying changes
      --yes                  Assume yes to confirmations (non-interactive)
      --help                 Show this help
EOF
}

# ANSI colors (only when stderr is a TTY). Set in main().
c_reset=""
c_header=""
c_step=""
c_ok=""
c_fail=""
c_dim=""

# Print step in progress (checkbox empty); no newline so step_ok can overwrite the same line
step_start() {
  printf '%s  [ ] %s%s' "${c_step}" "$*" "${c_reset}" >&2
}

# Overwrite current line with step completed (checkbox filled)
step_ok() {
  printf $'\r\033[K%s  [x] %s%s\n' "${c_ok}" "$*" "${c_reset}" >&2
}

# Overwrite current line with step failed, then exit
step_fail() {
  printf $'\r\033[K%s  [ ] %s FAILED%s\n' "${c_fail}" "$*" "${c_reset}" >&2
  if [ -n "${LOGFILE:-}" ]; then
    printf 'STEP FAILED: %s\n' "$*" >> "$LOGFILE"
  fi
  exit 1
}

# Log a line to the log file only (for debugging in log)
log() {
  if [ -n "${LOGFILE:-}" ]; then
    printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOGFILE"
  fi
}

die() {
  printf '%sERROR: %s%s\n' "${c_fail}" "$*" "${c_reset}" >&2
  if [ -n "${LOGFILE:-}" ]; then
    printf 'ERROR: %s\n' "$*" >> "$LOGFILE"
  fi
  exit 1
}

require_bin() {
  local bin="$1"
  if ! command -v "$bin" >/dev/null 2>&1; then
    die "Required command '$bin' not found in PATH"
  fi
}

confirm() {
  local msg="$1"
  if [ "$ASSUME_YES" -eq 1 ]; then
    return 0
  fi
  printf '\n%s [y/N]: ' "$msg" >&2
  read -r ans
  case "$ans" in
    y|Y|yes|YES) return 0 ;;
    *) die "Aborted by user." ;;
  esac
}

# Run command; stdout and stderr go to LOGFILE only. Respects DRY_RUN.
run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'DRY-RUN: %s\n' "$*" >> "$LOGFILE"
    return 0
  fi
  eval "$@" >> "$LOGFILE" 2>&1
}

# Run command and capture stdout; full output also appended to LOGFILE.
# Temporarily disables set -e so that failed commands (e.g. kubectl with no resources) still populate the variable.
run_capture() {
  local -n _run_capture_ref=$1
  shift
  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'DRY-RUN: %s\n' "$*" >> "$LOGFILE"
    return 0
  fi
  local tmp
  set +e
  tmp=$(eval "$@" 2>&1 | tee -a "$LOGFILE")
  local ret=$?
  set -e
  _run_capture_ref=$tmp
  return $ret
}

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -n|--namespace)
        NS="$2"; shift 2 ;;
      --name)
        OBJ_NAME="$2"; shift 2 ;;
      --pool)
        POOL="$2"; shift 2 ;;
      --values)
        VALUES_FILE="$2"; shift 2 ;;
      --license-file)
        LICENSE_FILE="$2"; shift 2 ;;
      --dry-run)
        DRY_RUN=1; shift ;;
      --yes)
        ASSUME_YES=1; shift ;;
      --help)
        usage; exit 0 ;;
      *)
        die "Unknown argument: $1" ;;
    esac
  done
}

discover_pvs() {
  step_start "Discovering OSS PVCs and backing PVs in namespace ${NS}"
  local pvc_json
  run_capture pvc_json "kubectl get pvc -n \"${NS}\" -l app.kubernetes.io/name=minio -o json" || true
  pvc_json="${pvc_json:-}"

  mapfile -t PVC_NAMES < <(printf '%s\n' "${pvc_json}" | jq -r '.items[].metadata.name' 2>/dev/null || true)
  mapfile -t PV_NAMES < <(printf '%s\n' "${pvc_json}" | jq -r '.items[].spec.volumeName' 2>/dev/null || true)

  if [ "${#PVC_NAMES[@]}" -ne 4 ] || [ "${#PV_NAMES[@]}" -ne 4 ]; then
    log "Found PVCs: ${PVC_NAMES[*]:-none}"
    step_fail "Discovering OSS PVCs (expected 4, got ${#PVC_NAMES[@]} PVCs and ${#PV_NAMES[@]} PVs)"
  fi

  OSS_PVC_NAMES=("${PVC_NAMES[@]}")
  OSS_PV_NAMES=("${PV_NAMES[@]}")

  local i
  for i in "${!OSS_PVC_NAMES[@]}"; do
    log "  ${OSS_PVC_NAMES[$i]} -> ${OSS_PV_NAMES[$i]}"
  done
  step_ok "Discovering OSS PVCs and backing PVs in namespace ${NS}"
}

ensure_pvs_retain() {
  step_start "Ensuring PV reclaimPolicy is Retain for all backing PVs"
  local pv policy
  for pv in "${OSS_PV_NAMES[@]}"; do
    run_capture policy "kubectl get pv \"${pv}\" -o jsonpath='{.spec.persistentVolumeReclaimPolicy}'" || true
    policy="${policy:-}"
    log "  PV ${pv} current reclaimPolicy=${policy}"
    if [ "${policy}" != "Retain" ]; then
      confirm "Patch PV ${pv} reclaimPolicy from ${policy} to Retain?"
      run "kubectl patch pv \"${pv}\" -p '{\"spec\":{\"persistentVolumeReclaimPolicy\":\"Retain\"}}'"
    fi
  done

  for pv in "${OSS_PV_NAMES[@]}"; do
    run_capture policy "kubectl get pv \"${pv}\" -o jsonpath='{.spec.persistentVolumeReclaimPolicy}'" || true
    policy="${policy:-}"
    if [ "${policy}" != "Retain" ]; then
      step_fail "Ensuring PV reclaimPolicy (PV ${pv} is ${policy})"
    fi
  done
  step_ok "Ensuring PV reclaimPolicy is Retain for all backing PVs"
}

teardown_oss_workload() {
  step_start "Tearing down OSS MinIO workload in namespace ${NS}"
  confirm "Delete OSS StatefulSet 'minio', services, and secret in ${NS}?"
  run "kubectl delete statefulset minio -n \"${NS}\" --ignore-not-found"
  run "kubectl delete svc minio minio-svc minio-console-node-port -n \"${NS}\" --ignore-not-found"
  run "kubectl delete secret minio -n \"${NS}\" --ignore-not-found"
  step_ok "Tearing down OSS MinIO workload in namespace ${NS}"
}

delete_oss_pvcs() {
  step_start "Deleting old OSS PVCs in namespace ${NS}"
  local pvc
  for pvc in "${OSS_PVC_NAMES[@]}"; do
    run "kubectl delete pvc \"${pvc}\" -n \"${NS}\" --ignore-not-found"
  done
  step_ok "Deleting old OSS PVCs in namespace ${NS}"
}

clear_pv_claimrefs() {
  step_start "Clearing claimRef on retained PVs so they become Available"
  local pv
  for pv in "${OSS_PV_NAMES[@]}"; do
    run "kubectl patch pv \"${pv}\" --type=json -p '[{\"op\":\"remove\",\"path\":\"/spec/claimRef\"}]' || true"
  done
  step_ok "Clearing claimRef on retained PVs"
}

create_aistor_pvcs() {
  step_start "Creating new PVCs with AIStor naming bound to existing PVs"
  local pvc_names=(
    "data0-${OBJ_NAME}-${POOL}-0"
    "data0-${OBJ_NAME}-${POOL}-1"
    "data1-${OBJ_NAME}-${POOL}-0"
    "data1-${OBJ_NAME}-${POOL}-1"
  )

  local i pv pvc cap sc
  for i in "${!OSS_PV_NAMES[@]}"; do
    pv="${OSS_PV_NAMES[$i]}"
    pvc="${pvc_names[$i]}"
    run_capture cap "kubectl get pv \"${pv}\" -o jsonpath='{.spec.capacity.storage}'" || true
    run_capture sc "kubectl get pv \"${pv}\" -o jsonpath='{.spec.storageClassName}'" || true
    cap="${cap:-}"
    sc="${sc:-}"
    log "  Creating PVC ${pvc} -> PV ${pv} (cap=${cap}, sc=${sc})"
    if [ "$DRY_RUN" -eq 1 ]; then
      log "DRY-RUN: create PVC ${pvc} in ${NS} bound to PV ${pv}"
      continue
    fi
    run "cat <<EOF | kubectl create -f -
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${pvc}
  namespace: ${NS}
spec:
  accessModes:
  - ReadWriteOnce
  storageClassName: ${sc}
  resources:
    requests:
      storage: ${cap}
  volumeName: ${pv}
EOF"
  done

  run "kubectl get pvc -n \"${NS}\" -o wide"
  local pattern
  pattern="$(IFS='|'; echo "${OSS_PV_NAMES[*]}")"
  run "kubectl get pv | grep -E \"${pattern}\" || true"
  step_ok "Creating new PVCs with AIStor naming bound to existing PVs"
}

ensure_operator_installed() {
  step_start "Checking/installing AIStor operator in namespace aistor"
  if helm status aistor -n aistor >> "$LOGFILE" 2>&1; then
    log "AIStor operator Helm release 'aistor' already installed"
    step_ok "Checking/installing AIStor operator in namespace aistor"
    return 0
  fi

  confirm "Install AIStor operator Helm release 'aistor' in namespace 'aistor'?"
  require_bin helm

  if [ ! -f "${LICENSE_FILE}" ]; then
    step_fail "Checking/installing AIStor operator (license file ${LICENSE_FILE} not found)"
  fi

  run "helm repo add minio https://helm.min.io || helm repo add minio https://helm.min.io"
  run "helm repo update"
  run "helm install --create-namespace -n aistor aistor minio/aistor-operator -f \"${LICENSE_FILE}\" --take-ownership"
  run "kubectl get pods -n aistor"
  step_ok "Checking/installing AIStor operator in namespace aistor"
}

install_or_upgrade_objectstore() {
  step_start "Installing or upgrading AIStor ObjectStore release '${OBJ_NAME}' in namespace ${NS}"
  if [ ! -f "${VALUES_FILE}" ]; then
    step_fail "Installing ObjectStore (values file ${VALUES_FILE} not found)"
  fi

  require_bin helm

  local cmd
  cmd="helm upgrade --install ${OBJ_NAME} minio/aistor-objectstore -n \"${NS}\" --create-namespace -f \"${VALUES_FILE}\""
  confirm "Run: ${cmd} ?"
  run "${cmd}"
  run "kubectl wait -n \"${NS}\" --for=condition=ready pod -l aistor.min.io/pool.name=\"${POOL}\" --timeout=300s || true"
  run "kubectl get objectstore -n \"${NS}\" \"${OBJ_NAME}\" || true"
  step_ok "Installing or upgrading AIStor ObjectStore release '${OBJ_NAME}' in namespace ${NS}"
}

final_status() {
  step_start "Writing final status to log"
  run "kubectl get objectstore -n \"${NS}\""
  run "kubectl get pods -n \"${NS}\""
  run "kubectl get pvc -n \"${NS}\""
  log "Upgrade sequence complete. Verify data with mc and re-point clients as needed."
  step_ok "Writing final status to log"
}

main() {
  parse_args "$@"
  require_bin kubectl
  require_bin jq

  if [ -t 2 ]; then
    c_reset=$'\033[0m'
    c_header=$'\033[1;36m'
    c_step=$'\033[33m'
    c_ok=$'\033[32m'
    c_fail=$'\033[31m'
    c_dim=$'\033[2m'
  else
    c_reset="" c_header="" c_step="" c_ok="" c_fail="" c_dim=""
  fi

  SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
  REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
  case "$VALUES_FILE" in
    configs/objectstore-values.yaml) VALUES_FILE="${REPO_ROOT}/configs/objectstore-values.yaml" ;;
  esac
  LOGFILE="${SCRIPT_DIR}/upgrade-oss-to-aistor-$(date +%Y%m%d-%H%M%S).log"
  {
    printf 'OSS → AIStor upgrade started at %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'namespace=%s objectStore=%s pool=%s\n' "$NS" "$OBJ_NAME" "$POOL"
  } >> "$LOGFILE"

  printf '%sLog file: %s%s\n' "${c_dim}" "$LOGFILE" "${c_reset}" >&2
  printf '%sOSS → AIStor upgrade (namespace=%s, objectStore=%s)%s\n' "${c_header}" "$NS" "$OBJ_NAME" "${c_reset}" >&2

  discover_pvs
  ensure_pvs_retain
  teardown_oss_workload
  delete_oss_pvcs
  clear_pv_claimrefs
  create_aistor_pvcs
  ensure_operator_installed
  install_or_upgrade_objectstore
  final_status

  printf '%sDone. Verify data with mc and re-point clients. Full output in %s%s\n' "${c_dim}" "$LOGFILE" "${c_reset}" >&2
}

main "$@"

