#!/usr/bin/env bash
# Copyright (C), MinIO, Inc.
# Licensed under the MinIO Software License.
# Use of this software is governed by your Enterprise Agreement with MinIO,
# or, if you do not have one, by the terms permitting a single non-production,
# internal evaluation instance only.
# See the LICENSE file for details.
#
# Deploys OSS MinIO repro: full cleanup of minio-aks-dev (including PV/PVC),
# then apply kustomize, wait for pods, create a test bucket and file.
# Usage: from repo root, ./scripts/deploy-oss.sh
set -euo pipefail

NS=minio-aks-dev
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KUSTOMIZE_DIR="${REPO_ROOT}/configs"

cleanup() {
  echo "Cleaning up namespace $NS (including PV/PVC)..."
  helm uninstall myminio -n "$NS" 2>/dev/null || true
  PVS=""
  if kubectl get namespace "$NS" &>/dev/null; then
    PVS=$(kubectl get pvc -n "$NS" -o jsonpath='{.items[*].spec.volumeName}' 2>/dev/null || true)
  fi
  kubectl delete namespace "$NS" --wait=false 2>/dev/null || true
  for i in 1 2 3 4 5 6 7 8 9 10; do
    if ! kubectl get namespace "$NS" &>/dev/null; then
      break
    fi
    sleep 2
  done
  if kubectl get namespace "$NS" &>/dev/null; then
    kubectl delete namespace "$NS" --force --grace-period=0 2>/dev/null || true
    sleep 3
  fi
  for pv in $PVS; do
    [[ -z "$pv" ]] && continue
    kubectl delete pv "$pv" --wait=false 2>/dev/null || true
  done
  RELEASED=$(kubectl get pv -o jsonpath='{range .items[?(@.status.phase=="Released")]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
  for pv in $RELEASED; do
    [[ -z "$pv" ]] && continue
    kubectl delete pv "$pv" --wait=false 2>/dev/null || true
  done
  echo "Cleanup done."
}

deploy() {
  echo "Deploying OSS MinIO..."
  kubectl apply -k "$KUSTOMIZE_DIR"
}

wait_for_pods() {
  echo "Waiting for MinIO pods to be ready..."
  kubectl wait -n "$NS" --for=condition=ready pod -l app.kubernetes.io/name=minio --timeout=120s
  echo "Pods ready."
}

create_test_bucket_and_file() {
  echo "Waiting for MinIO to accept connections..."
  sleep 15
  echo "Creating test bucket and file..."
  kubectl run mc-setup --rm -i --restart=Never --image=minio/mc:latest -n "$NS" --overrides='
{
  "spec": {
    "containers": [{
      "name": "mc",
      "image": "minio/mc:latest",
      "command": ["sh", "-c", "mc alias set myminio http://minio.'"$NS"'.svc.cluster.local:9000 minioadmin minioadmin && mc mb myminio/test-bucket --ignore-existing && echo test-data > /tmp/test-file.txt && mc cp /tmp/test-file.txt myminio/test-bucket/ && mc ls myminio/test-bucket/"]
    }]
  }
}' 2>/dev/null
  echo "Test bucket test-bucket and file test-file.txt created."
}

main() {
  cd "$REPO_ROOT"
  cleanup
  deploy
  wait_for_pods
  create_test_bucket_and_file
  echo "Done. API NodePort 30900, Console NodePort 30950. mc alias: ./scripts/mc-alias.sh [host]"
}

main "$@"
