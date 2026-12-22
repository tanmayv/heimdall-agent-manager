#!/bin/sh
# Spike helper: build+push an image with podman through wrangler, then deploy the
# Worker pinned to the pushed registry tag. Wrangler 4.176.1 + podman: the first
# deploy pushes the image but fails IMAGE_REGISTRY_DOESNT_CONTAIN_IMAGE because
# podman's local digest differs from the pushed manifest digest.
# usage: deploy-image.sh <image-dir relative to worker/>
set -eu
cd "$(dirname "$0")/worker"
podman machine start >/dev/null 2>&1 || true
cp wrangler.jsonc /tmp/c0-wrangler.bak
sed -i '' -E "s#\"image\": \"[^\"]+\"#\"image\": \"$1/Dockerfile\"#" wrangler.jsonc
WRANGLER_DOCKER_BIN="$HOME/c0-bin/docker-podman" npx wrangler deploy > /tmp/c0-deploy1.log 2>&1 || true
TAG=$(grep -o 'pushing: registry.cloudflare.com/[^ ]*' /tmp/c0-deploy1.log | tail -1 | sed 's/pushing: //')
if [ -z "$TAG" ]; then cp /tmp/c0-wrangler.bak wrangler.jsonc; tail -20 /tmp/c0-deploy1.log; exit 1; fi
sed -i '' -E "s#\"image\": \"[^\"]+\"#\"image\": \"$TAG\"#" wrangler.jsonc
npx wrangler deploy 2>&1 | tail -4
echo "IMAGE=$TAG"
