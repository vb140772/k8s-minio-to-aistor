# k8s-minio-to-aistor

Deploy OSS MinIO and upgrade to AIStor (retain PVs, new PVCs, then install ObjectStore).

## Layout

- **scripts/** — Executables
  - `deploy-oss.sh` — Full cleanup of `minio-aks-dev`, deploy OSS MinIO via kustomize, create test bucket
  - `upgrade-oss-to-aistor.sh` — Retain PVs, delete OSS workload/PVCs, create AIStor PVCs, install operator + ObjectStore
  - `mc-alias.sh` — Set mc alias for API (NodePort 30900)
- **configs/** — Kubernetes and Helm config
  - `kustomization.yaml` — OSS MinIO kustomize root (namespace, secret, statefulset, services)
  - `objectstore-values.yaml` — Helm values for AIStor ObjectStore (2×2, NodePort 30900/30950)
  - `namespace.yaml`, `secret.yaml`, `statefulset.yaml`, `service*.yaml`, `serviceaccount.yaml` — OSS manifests
  - `debug-mount-pod.yaml` — Pod that mounts all four data PVCs for inspection
  - `pvc-aistor-bindings.yaml` — Example AIStor PVC bindings (replace volumeName with your PVs)
- **docs/** — Upgrade guide and any extra notes

## Quick start

From repo root:

```bash
# 1. Deploy OSS MinIO (cleanup + apply + test bucket)
./scripts/deploy-oss.sh

# 2. Upgrade to AIStor (Retain PVs, new PVCs, install ObjectStore)
./scripts/upgrade-oss-to-aistor.sh --yes \
  --namespace minio-aks-dev \
  --name myminio \
  --pool pool-0 \
  --values configs/objectstore-values.yaml

# 3. Mc alias (from host)
./scripts/mc-alias.sh localhost
mc ls myminio
```

For the full procedure (discovery, values, operator install, Retain + PVC steps), see [docs/UPGRADE_OSS_TO_AISTOR.md](docs/UPGRADE_OSS_TO_AISTOR.md).
