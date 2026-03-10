# k8s-minio-to-aistor

Deploy OSS MinIO and upgrade to AIStor (reuse PVs via Retain + new PVCs).

- **scripts/** — `deploy-oss.sh`, `upgrade-oss-to-aistor.sh`, `mc-alias.sh`
- **configs/** — OSS kustomize manifests and AIStor Helm values
- **docs/** — [README](docs/README.md) with layout and quick start

```bash
./scripts/deploy-oss.sh
./scripts/upgrade-oss-to-aistor.sh --yes -n minio-aks-dev --values configs/objectstore-values.yaml
```
