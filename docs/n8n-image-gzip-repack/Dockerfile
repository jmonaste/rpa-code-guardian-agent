# n8n image converted to gzip layers (no other change).
# Built with an OpenShift binary build. Used with n8n-gzip-bc.yaml. See README.md.
#
# Why: the n8n 3.x image ships some base layers compressed with zstd, and the
# registry's vulnerability scanner currently reads only gzip layers. A local
# container engine (podman push --compression-format=gzip --force-compression)
# is not available on the workstation, so the image is rebuilt instead.
#
# How: the final stage starts FROM scratch and copies the whole filesystem of the
# original image, so every layer is new and the build pushes it with gzip.
# Building on top of the original image would not be enough: its base layers
# would be reused as they are (zstd).
#
# The runtime configuration of the original image is lost when copying the
# filesystem, so it is declared again below. It was taken with:
#   oc image info <image> --filter-by-os linux/amd64 -o json  (config.config)
# Check it again for every new n8n version and update this file if it changed.
#
# Build context (the folder passed to "oc start-build --from-dir"): only this
# Dockerfile.
#
# Placeholders: <registry-host>, <registry-project>, <n8n-version>

FROM <registry-host>/<registry-project>/n8nio/n8n:<n8n-version> AS original

FROM scratch
COPY --from=original / /
ENV NODE_VERSION=26.13.1-r0 \
    NPM_CONFIG_UPDATE_NOTIFIER=false \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    NODE_PATH=/usr/local/lib/node_modules \
    NODE_ENV=production \
    N8N_RELEASE_TYPE=stable \
    SHELL=/bin/sh \
    MAGICK_CODER_STABILITY=PRIMARY
LABEL org.opencontainers.image.title=n8n \
      org.opencontainers.image.version=<n8n-version> \
      org.opencontainers.image.source=https://github.com/n8n-io/n8n \
      hardening.patch="gz: original n8n image repackaged with gzip layers, no other change"
# WorkingDir: confirm with  $i.config.config.WorkingDir  and adjust if different
WORKDIR /home/node
USER node
EXPOSE 5678/tcp
ENTRYPOINT ["tini", "--", "/docker-entrypoint.sh"]
