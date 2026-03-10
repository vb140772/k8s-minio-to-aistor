# Upgrading Customer OSS MinIO to AIStor Operator/Helm

This guide describes how to upgrade an existing OSS MinIO deployment (Community Helm chart or raw/Kustomize manifests, **without** the OSS Operator Tenant CRD) to AIStor using the AIStor Operator and Helm charts. For migrations from OSS Operator (Tenant CRD), see [MIGRATION.md](https://github.com/miniohq/aistor-operator/blob/main/docs/MIGRATION.md) and [K8S_INSTALLATION_AND_MIGRATION.md](https://github.com/miniohq/aistor-operator/blob/main/docs/K8S_INSTALLATION_AND_MIGRATION.md).

## Prerequisites

- **Kubernetes:** cluster-admin or equivalent permissions.
- **Helm:** v3.17 or later (for `--take-ownership`).
- **AIStor license:** valid license from [Subnet](https://subnet.min.io).
- **Discovery:** run the [discovery script](https://github.com/miniohq/aistor-operator/blob/main/scripts/collect-oss-minio-discovery.sh) on the customer cluster and keep the archive for reference.

## Overview

This guide uses a single path: **reuse the existing PVs** by setting reclaim policy to Retain, deleting the old PVCs, clearing the PV `claimRef`, creating new PVCs with AIStor naming bound to those PVs, then installing the AIStor ObjectStore. Data remains on the same volumes; no separate data copy is required.

| Step | Action |
|------|--------|
| 1 | Run discovery and back up the current deployment |
| 2 | Create `objectstore-values.yaml` from discovery; plan PV→new-PVC mapping |
| 3 | Install AIStor Operator (Helm) |
| 4 | Retain PVs, remove old OSS workload and old PVCs, clear PV `claimRef`, create new PVCs with AIStor names |
| 5 | Install AIStor ObjectStore (Helm) |
| 6 | Verify and re-point clients (e.g. mc alias, ingress, DNS) |

**Important:** OSS deployments that do **not** use the Tenant CRD cannot use the automated migration tool. You must create `objectstore-values.yaml` manually from the discovery output.

---

## Step 1: Discovery and backup

On the **customer cluster** (or from a machine with kubeconfig):

```bash
# From the aistor-operator repo root (clone miniohq/aistor-operator if needed)
./scripts/collect-oss-minio-discovery.sh <namespace>

# Optional: backup existing resources before any changes
kubectl get all,pvc,secrets -n <namespace> -o yaml > backup-<namespace>.yaml
```

Use the discovery archive and `SUMMARY.txt` to confirm deployment type (no Tenant CRD) and to fill in pool layout, storage class, credentials, and data paths for Step 2.

---

## Step 2: Create objectstore-values.yaml

From the discovery output (e.g. `namespaces/<ns>/statefulsets.yaml`, `pvc.yaml`, `secrets`) build a values file for the [minio/aistor-objectstore](https://helm.min.io) chart.

**Minimum structure:**

```yaml
objectStore:
  name: <objectstore-name>   # e.g. myminio
  pools:
    - servers: <N>            # from StatefulSet replicas / pool layout
      name: pool-0
      volumesPerServer: <M>   # from volumeClaimTemplates count
      size: <size>           # e.g. 5Gi, 55Gi (from PVC spec)
      storageClassName: <sc> # from PVC spec
      # storageNamePrefix: ''  # optional; only changes prefix (e.g. data), not full PVC name pattern
  mountPath: /export          # AIStor default; match only if reusing paths
  subPath: ""                # empty for root under mountPath
secrets:
  accessKey: <root-user>     # from existing secret
  secretKey: <root-password>
```

**Notes:**

- Omit `storageNamePrefix` or use the chart default.
- See [K8S_INSTALLATION_AND_MIGRATION.md](https://github.com/miniohq/aistor-operator/blob/main/docs/K8S_INSTALLATION_AND_MIGRATION.md) for `subPath` and `storageNamePrefix` details.

**Why we delete and recreate PVCs (cannot keep OSS names via Helm/values):**  
The AIStor operator and Kubernetes StatefulSets generate PVC names in a fixed pattern: `{storageNamePrefix}{volumeIndex}-{objectStoreName}-{poolName}-{podOrdinal}` (e.g. `data0-myminio-pool-0-0`). The chart only lets you set `storageNamePrefix` (e.g. `data`); the rest is derived from the ObjectStore name, pool name, and replica ordinal. OSS deployments use a different pattern (e.g. one template name like `export-0-minio-aks-dev-minio`, giving `export-0-minio-aks-dev-minio-0`). There is no values or chart option to adopt existing OSS PVC names; the only supported path is Retain PVs, delete old PVCs, clear PV `claimRef`, and create new PVCs with AIStor-expected names that bind to the same PVs.

The detailed procedure to reuse existing PVs (Retain, delete old PVCs, clear claimRef, create new PVCs) is in Step 4.

---

## Step 3: Install AIStor Operator

On the same cluster:

```bash
helm repo add minio https://helm.min.io
helm repo update

# Create license file (do not commit)
echo 'license: "YOUR-AISTOR-LICENSE"' > license.yaml

helm install --create-namespace -n aistor aistor \
  minio/aistor-operator -f license.yaml
```

**Helm 3.17+:** add `--take-ownership` to the install command so Helm takes ownership of the `policybindings.sts.min.io` CRD. **Helm &lt; 3.17:** omit `--take-ownership` and run this once before install (only if the CRD already exists, e.g. from a previous MinIO operator):

```bash
kubectl patch crd policybindings.sts.min.io --type='merge' \
  -p '{"metadata":{"annotations":{"meta.helm.sh/release-name":"aistor","meta.helm.sh/release-namespace":"aistor"}}}'
```

Then run the `helm install` command above without `--take-ownership`.

Verify:

```bash
kubectl get pods -n aistor
```

All operator pods should become Running.

---

## Step 4: Remove old OSS workload and run Retain + new PVC procedure

No separate data migration step is required; data remains on the same PVs when you reuse them via new PVCs.

Execute in this order:

1. Set each PV's reclaim policy to **Retain** (bash snippet below).
2. Remove the old OSS workload (do **not** delete the namespace yet):

   ```bash
   kubectl delete statefulset minio -n <namespace>   # or deployment, etc.
   kubectl delete svc minio minio-svc minio-console-node-port -n <namespace>
   kubectl delete secret minio -n <namespace>
   ```

3. Delete the old PVCs (bash snippet below). PVs remain in **Released** state.
4. Remove `claimRef` from each PV so it becomes **Available** (bash snippet below).
5. Create new PVCs with AIStor names and `volumeName` set to the corresponding PV (see below).
6. Proceed to Step 5 to install the ObjectStore.

**Reuse existing PVs by Retain + new PVCs:** Keep data on the same underlying volumes as follows:

- Setting each PV's reclaim policy to **Retain** (run this so the PVs keep data after you delete the PVCs):

  ```bash
  NS=minio-aks-dev   # set to your OSS MinIO namespace
  for pv in $(kubectl get pvc -n "$NS" -o jsonpath='{.items[*].spec.volumeName}'); do
    kubectl patch pv "$pv" -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
  done
  ```
- Deleting the old PVCs (the PVs remain in **Released** state with data intact):

  ```bash
  NS=minio-aks-dev   # set to your OSS MinIO namespace
  kubectl get pvc -n "$NS" -o name | sed 's|persistentvolumeclaim/||' | xargs -I {} kubectl delete pvc {} -n "$NS"
  ```

- Removing the `claimRef` from each PV so it becomes **Available** (run after deleting the old PVCs; patches all Released PVs—if you have Released PVs from other namespaces, patch only the PVs you set to Retain):

  ```bash
  for pv in $(kubectl get pv -o jsonpath='{range .items[?(@.status.phase=="Released")]}{.metadata.name}{"\n"}{end}'); do
    kubectl patch pv "$pv" --type=json -p '[{"op": "remove", "path": "/spec/claimRef"}]'
  done
  ```

- Creating **new** PVCs with the exact names the AIStor StatefulSet will use (e.g. `data0-myminio-pool-0-0`, `data0-myminio-pool-0-1`, `data1-myminio-pool-0-0`, `data1-myminio-pool-0-1` for 2 servers × 2 volumes), with the same capacity, `accessModes`, and `storageClassName` as the PVs, and **volumeName** set to the corresponding PV. Map old volumes to new names by position (e.g. first server first volume → `data0-myminio-pool-0-0`). Set `PVS` to your four PV names in order (server0-vol0, server0-vol1, server1-vol0, server1-vol1), then run:

  ```bash
  NS=minio-aks-dev   # set to your OSS MinIO namespace
  NAME=myminio      # objectStore name from objectstore-values.yaml
  POOL=pool-0       # pool name from objectstore-values.yaml
  # PV names in order: server0-vol0, server0-vol1, server1-vol0, server1-vol1
  PVS=(pv1 pv2 pv3 pv4)
  # Pattern: data<server>-<name>-<pool>-<vol> (POOL=pool-0 gives data0-myminio-pool-0-0, etc.)
  PVC_NAMES=("data0-${NAME}-${POOL}-0" "data0-${NAME}-${POOL}-1" "data1-${NAME}-${POOL}-0" "data1-${NAME}-${POOL}-1")
  for i in 0 1 2 3; do
    pv=${PVS[$i]}
    pvc=${PVC_NAMES[$i]}
    cap=$(kubectl get pv "$pv" -o jsonpath='{.spec.capacity.storage}')
    sc=$(kubectl get pv "$pv" -o jsonpath='{.spec.storageClassName}')
    cat <<EOF | kubectl create -f -
  apiVersion: v1
  kind: PersistentVolumeClaim
  metadata:
    name: $pvc
    namespace: $NS
  spec:
    accessModes:
    - ReadWriteOnce
    storageClassName: $sc
    resources:
      requests:
        storage: $cap
    volumeName: $pv
  EOF
  done
  ```

- Installing the AIStor ObjectStore; the StatefulSet will adopt these existing PVCs.

**Caveats:**

- AIStor mounts multiple volumes per server as `/export0`, `/export1` (no hyphen); OSS often used `/export-0`, `/export-1`. The data on each volume is at the volume root, so the same physical volume mounted at `/export0` should show the same data.
- Test in a non-production environment first.
- If the StorageClass uses `reclaimPolicy: Delete`, patch the PVs **before** deleting the PVCs.

---

## Step 5: Install AIStor ObjectStore

```bash
helm install <release-name> minio/aistor-objectstore \
  -n <namespace> \
  --create-namespace \
  -f objectstore-values.yaml \
  --take-ownership
```

Example:

```bash
helm install myminio minio/aistor-objectstore \
  -n minio-aks-dev \
  --create-namespace \
  -f objectstore-values.yaml \
  --take-ownership
```

Verify:

```bash
kubectl get objectstore -n <namespace>
kubectl get pods -n <namespace>
kubectl get pvc -n <namespace>
```

Wait until the ObjectStore status is Initialized and pods are Ready.

---

## Step 6: Verify and re-point clients

- **Health:** `curl http://<svc>:9000/minio/health/live` and `.../ready`.
- **Console:** use the ObjectStore console service (or NodePort/Ingress if you add them).
- **mc:** update alias to the new service/NodePort and run e.g. `mc ls myminio`.
- **Apps:** point S3 endpoint and credentials to the new ObjectStore (same credentials if you used the same accessKey/secretKey in `objectstore-values.yaml`).

---

## Test on local deployment

You can validate this procedure using the OSS MinIO repro in this repo (`configs/` and `scripts/`) and then upgrading to AIStor.

**Assumptions:** kubeconfig points at a cluster with a default StorageClass (e.g. `hostpath`), Helm 3.17+, and a valid AIStor license. Create `license.yaml` in the repo root with `license: "YOUR-LICENSE"` before running the operator install step.

### 1. Deploy OSS MinIO (repro)

```bash
./scripts/deploy-oss.sh
# or manually:
kubectl apply -k configs/
kubectl wait -n minio-aks-dev --for=condition=ready pod -l app.kubernetes.io/name=minio --timeout=120s
./scripts/mc-alias.sh
mc ls myminio
```

### 2. Create objectstore-values for local test

Use the provided values file or create one with the same topology (2 servers, 2 volumes per server, 5Gi, default StorageClass):

```bash
# Use repo config as-is
cp configs/objectstore-values.yaml /tmp/objectstore-values.yaml
# Or create minimal (adjust storageClassName for your cluster, e.g. local-path on k3s)
cat > /tmp/objectstore-values.yaml <<'EOF'
objectStore:
  name: myminio
  pools:
    - servers: 2
      name: pool-0
      volumesPerServer: 2
      size: 5Gi
      storageClassName: hostpath
  mountPath: /export
  subPath: ""
secrets:
  accessKey: minioadmin
  secretKey: minioadmin
EOF
```

### 3. Install AIStor Operator

```bash
helm repo add minio https://helm.min.io
helm repo update
helm install --create-namespace --take-ownership -n aistor aistor \
  minio/aistor-operator -f license.yaml
kubectl get pods -n aistor -w
```

Wait until all aistor pods are Running.

### 4. Run Retain + new PVC procedure (reuse existing volumes)

Use the automated script (recommended):

```bash
./scripts/upgrade-oss-to-aistor.sh --yes -n minio-aks-dev --name myminio --pool pool-0 --values configs/objectstore-values.yaml
```

Or run the steps manually from Step 4 with `NS=minio-aks-dev`. For the new PVC template, see [configs/pvc-aistor-bindings.yaml](../configs/pvc-aistor-bindings.yaml) (replace `volumeName` with your cluster’s PV names).

### 5. Install AIStor ObjectStore

If not already done by the script:

```bash
helm install myminio minio/aistor-objectstore \
  -n minio-aks-dev \
  --create-namespace \
  -f configs/objectstore-values.yaml
```

### 6. Expose and verify (NodePort optional)

If you need NodePort for API/console (e.g. to match the repro), the provided `configs/objectstore-values.yaml` already sets NodePort 30900/30950. Or use port-forward:

```bash
kubectl get svc -n minio-aks-dev
kubectl port-forward -n minio-aks-dev svc/myminio 30900:9000 30950:9001
```

In another terminal:

```bash
./scripts/mc-alias.sh localhost
mc ls myminio
mc admin info myminio
```

### 7. Cleanup (optional)

```bash
helm uninstall myminio -n minio-aks-dev
helm uninstall aistor -n aistor
kubectl delete pvc -n minio-aks-dev --all
kubectl delete namespace minio-aks-dev aistor
```

This sequence confirms that the upgrade path (deploy OSS → install operator → Retain PVs, remove OSS workload, delete old PVCs, clear claimRef, create new PVCs → install ObjectStore → verify) works before using it on a customer deployment.
