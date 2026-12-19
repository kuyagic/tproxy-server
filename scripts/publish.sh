#!/usr/bin/env bash
# Build and push the tproxy-server image to Docker Hub.
#
#   ./scripts/publish.sh                     # build + push docker.io/kuyagic/tg-web-tproxy:latest
#   TAG=v1.2.3 ./scripts/publish.sh          # publish a version tag instead of :latest
#   CONTAINER_RUNTIME=docker ./scripts/publish.sh   # use docker instead of podman
#
# Requires `podman login docker.io` (or `docker login`) once beforehand.
set -euo pipefail

IMAGE="${IMAGE:-docker.io/kuyagic/tg-web-tproxy}"
TAG="${TAG:-latest}"
RUNTIME="${CONTAINER_RUNTIME:-}"
PLATFORM="${PLATFORM:-linux/amd64}"

cd "$(dirname "$0")/.."

if [[ -z "$RUNTIME" ]]; then
  if command -v podman >/dev/null 2>&1; then
    RUNTIME=podman
  elif command -v docker >/dev/null 2>&1; then
    RUNTIME=docker
  else
    echo "error: neither podman nor docker found in PATH" >&2
    exit 1
  fi
fi

# --format docker keeps HEALTHCHECK in the image (podman defaults to OCI,
# which drops HEALTHCHECK).
echo "building ${IMAGE}:${TAG} with ${RUNTIME} (${PLATFORM})"
"$RUNTIME" build --platform "$PLATFORM" --format docker -t "${IMAGE}:${TAG}" .

echo "pushing ${IMAGE}:${TAG}"
"$RUNTIME" push "${IMAGE}:${TAG}"

echo "published ${IMAGE}:${TAG}"
