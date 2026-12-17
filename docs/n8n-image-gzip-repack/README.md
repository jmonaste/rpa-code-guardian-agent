# n8n image repack with gzip layers

Rebuild the official n8n image so that **every layer is compressed with gzip**, without changing anything else in it.

## Why

From n8n 3.x, some base layers of the official `n8nio/n8n` image are compressed with **zstd**. Some registry vulnerability scanners (for example older NeuVector versions) only read **gzip** layers, so they cannot scan the image.

The usual fix is to push the image again with `podman push --compression-format=gzip --force-compression`. Without a local container engine (no Docker or Podman on the workstation), the image is rebuilt with an **OpenShift binary build** instead.

Building on top of the original image (`FROM n8nio/n8n:<version>` + changes) is **not enough**: the build reuses the original base layers as they are, so they stay in zstd. Here the final stage starts `FROM scratch` and copies the whole filesystem of the original image, so every layer is new and the build pushes it with gzip.

Copying the filesystem drops the image's runtime configuration (`ENV`, `USER`, `WORKDIR`, `ENTRYPOINT`, `EXPOSE`), so the Dockerfile declares it again.

The task runners image (`n8nio/runners`) does not need this step if the scanner already reads it.

## Files

| File | What it is |
|---|---|
| `Dockerfile` | Repack: `FROM scratch` + `COPY --from=original / /` + the original runtime configuration (n8n 3.5.6) |
| `n8n-gzip-bc.yaml` | BuildConfig (Docker strategy, binary input). Output tag `<n8n-version>-gz` |

## Placeholders

Replace them locally before use. Never commit real values.

| Placeholder | Meaning |
|---|---|
| `<registry-host>` | Registry host (Harbor) |
| `<registry-project>` | Registry project that holds the n8n images |
| `<n8n-version>` | n8n version, e.g. `3.5.6` |
| `<push-secret>` | Secret with pull/push credentials for the registry, linked to the build |
| `<auth-file>` | Local registry credentials file used by `oc image info` |
| `<build-folder>` | Local folder that contains only the `Dockerfile` |

## 1. Check the runtime configuration of the original image

The values in the `Dockerfile` were taken from n8n **3.5.6**. Check them again for every new version (PowerShell):

```powershell
$i = oc image info "<registry-host>/<registry-project>/n8nio/n8n:<n8n-version>" --registry-config <auth-file> --filter-by-os linux/amd64 -o json | ConvertFrom-Json
$i.config.config | Select-Object Entrypoint, Cmd, WorkingDir, User, ExposedPorts, Env | ConvertTo-Json -Depth 5
$i.layers | Select-Object mediaType, size
```

- If `Entrypoint`, `Cmd`, `WorkingDir`, `User`, `ExposedPorts` or `Env` differ from the `Dockerfile`, update it.
- The last line shows which layers are `+zstd` (not readable by the scanner) and which are `+gzip`.

## 2. Build

```powershell
oc apply --dry-run=server -f n8n-gzip-bc.yaml
oc apply -f n8n-gzip-bc.yaml
oc start-build n8n-gzip --from-dir="<build-folder>"
```

Follow the logs in the web console. The build copies the whole image (around 1 GB uncompressed) and needs more than 8 GiB of ephemeral storage: with an 8Gi limit the build pod was evicted ("the container could not be located when the pod was terminated"). The BuildConfig uses 10Gi requested / 20Gi limit; check the namespace quota with `oc describe quota` and adjust if needed.

## 3. Check that no zstd layer is left

```powershell
$g = oc image info "<registry-host>/<registry-project>/n8nio/n8n:<n8n-version>-gz" --registry-config <auth-file> --filter-by-os linux/amd64 -o json | ConvertFrom-Json
$g.layers | Select-Object mediaType, size
```

Every line must end in `+gzip`.

## 4. Scan and continue

1. Scan the `-gz` tag in the registry.
2. No critical vulnerabilities: this is the image to deploy (validation first).
3. Critical vulnerabilities: add the patches in this `Dockerfile`, in the `original` stage or in an extra stage **before** `FROM scratch`, so the final image is still built from scratch and stays in gzip.

## Notes

- One single large layer instead of many: no functional impact, only less layer sharing between versions.
- Keep the `Dockerfile` and shell scripts with **LF** line endings.
- When the scanner supports zstd, this step is no longer needed.
