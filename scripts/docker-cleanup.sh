#!/usr/bin/env bash
# Free disk space that deploys leave behind. Run on the server after a build,
# by remote-deploy.sh and deploy.sh.
#
# Docker keeps every build layer until its own limit, which on this disk is
# about 72 GiB. One full build is about 2.7 GB, so 4 GB keeps the current
# layers (fast rebuilds) and drops the least recently used ones.
#
# Cleanup is optional work: a failure is reported but never fails the deploy.
set -uo pipefail

BUILD_CACHE_LIMIT=4GB

docker image prune -f >/dev/null ||
  echo "warning: could not remove old images" >&2

if pruned="$(docker buildx prune -f --max-used-space "$BUILD_CACHE_LIMIT")"; then
  echo "==> Build cache capped at $BUILD_CACHE_LIMIT, freed: $(tail -n 1 <<<"$pruned")"
else
  echo "warning: could not trim the Docker build cache" >&2
fi

exit 0
