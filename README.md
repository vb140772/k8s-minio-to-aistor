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

## Running on Azure (AKS)

The scripts work on Azure Managed Kubernetes. Configs default to `storageClassName: hostpath` (for Kind/k3s). On AKS you must use an AKS storage class.

**1. Set storage class for AKS**

In `configs/statefulset.yaml`, set both `volumeClaimTemplates[].spec.storageClassName` to an AKS storage class, e.g. `managed-csi` (Azure Disk):

```yaml
storageClassName: managed-csi
```

If you use `configs/objectstore-values.yaml` for the upgrade, set the same `storageClassName` under the pool (e.g. `objectStore.pools[0].storageClassName: managed-csi`). If you use `configs/pvc-aistor-bindings.yaml`, set `storageClassName` there as well.

**2. Deploy OSS MinIO on AKS**

Ensure `kubectl` is targeting your AKS cluster, then from repo root:

```bash
./scripts/deploy-oss.sh
```

**3. Upgrade to AIStor on AKS**

Same as quick start; use the same namespace/name/pool/values that match your OSS deployment:

```bash
./scripts/upgrade-oss-to-aistor.sh --yes \
  --namespace minio-aks-dev \
  --name myminio \
  --pool pool-0 \
  --values configs/objectstore-values.yaml
```

For discovery, Retain + PVC steps, and verification, see [docs/UPGRADE_OSS_TO_AISTOR.md](docs/UPGRADE_OSS_TO_AISTOR.md).
