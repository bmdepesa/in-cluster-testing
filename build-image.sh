#!/usr/bin/env bash
# Build the runner image. Run from the workspace folder (the one containing tests/ and in-cluster-testing/).
# Nothing under tests/ is modified; it is only the Docker build context.
set -euo pipefail
IMAGE="${1:?usage: build-image.sh <registry/repo:tag> [--push]}"
python3 in-cluster-testing/scripts/generate_manifest.py . in-cluster-testing >/dev/null
docker buildx build -f in-cluster-testing/image/Dockerfile \
  --build-context runner=in-cluster-testing/image -t "$IMAGE" ${2:+"$2"} tests/
