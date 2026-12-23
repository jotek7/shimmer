#!/bin/bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
SHIMMER="${REPO_ROOT}/bin/shimmer"

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  printf 'SKIP: Docker daemon is not accessible; skipping integration test.\n'
  exit 0
fi

# Prefer an already-cached lightweight image so tests work offline too.
BASE_IMAGE=""
for candidate in alpine:3.20 alpine:latest busybox:latest debian:bookworm-slim ubuntu:24.04; do
  if docker image inspect "${candidate}" >/dev/null 2>&1; then
    BASE_IMAGE="${candidate}"
    break
  fi
done

if [[ -z "${BASE_IMAGE}" ]]; then
  if docker pull -q alpine:3.20 >/dev/null 2>&1; then
    BASE_IMAGE="alpine:3.20"
  else
    printf 'SKIP: No local base image available and unable to pull alpine:3.20.\n'
    exit 0
  fi
fi

TMP_DIR="$(mktemp -d)"
export SHIMMER_HOME="${TMP_DIR}/shimmer-home"
PROJ="${TMP_DIR}/demo-proj"
OUTSIDE="${TMP_DIR}/outside"
mkdir -p "${PROJ}/sub" "${OUTSIDE}"

cleanup() {
  local img
  img="$(docker images --format '{{.Repository}}:{{.Tag}}' | grep '^shimmer-demo-proj-' || true)"
  "${SHIMMER}" down --all >/dev/null 2>&1 || true
  if [[ -n "${img}" ]]; then
    docker rmi -f ${img} >/dev/null 2>&1 || true
  fi
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

cat > "${PROJ}/Dockerfile" <<EOF
FROM ${BASE_IMAGE}
RUN printf '#!/bin/sh\necho "IN_CONTAINER:\$(pwd):\$*"\n' > /usr/local/bin/shimmer-probe \
  && chmod +x /usr/local/bin/shimmer-probe \
  && printf '#!/bin/sh\ntouch "\$1"\n' > /usr/local/bin/shimmer-touch \
  && chmod +x /usr/local/bin/shimmer-touch
LABEL shimmer.tools="shimmer-probe shimmer-touch"
EOF

export PATH="${SHIMMER_HOME}/shims:${PATH}"

"${SHIMMER}" up "${PROJ}"

# 1. Tool runs inside container when called in project directory and subdirectory.
out="$(cd "${PROJ}/sub" && shimmer-probe hello world)"
expected="IN_CONTAINER:${PROJ}/sub:hello world"
if [[ "${out}" != "${expected}" ]]; then
  printf 'FAIL: expected "%s", got "%s"\n' "${expected}" "${out}" >&2
  exit 1
fi

# 2. Files created by container tool are owned by the host UID.
(cd "${PROJ}" && shimmer-touch created-by-container.txt)
file_uid="$(stat -c '%u' "${PROJ}/created-by-container.txt" 2>/dev/null || stat -f '%u' "${PROJ}/created-by-container.txt")"
if [[ "${file_uid}" != "$(id -u)" ]]; then
  printf 'FAIL: expected file UID %s, got %s\n' "$(id -u)" "${file_uid}" >&2
  exit 1
fi

# 3. Outside project directory, tool is not found (exit 127).
rc=0
(cd "${OUTSIDE}" && shimmer-probe >/dev/null 2>&1) || rc=$?
if [[ "${rc}" != "127" ]]; then
  printf 'FAIL: expected exit 127 outside project, got %s\n' "${rc}" >&2
  exit 1
fi

# 4. Down removes shims and container.
"${SHIMMER}" down "${PROJ}"
if [[ -e "${SHIMMER_HOME}/shims/shimmer-probe" ]]; then
  printf 'FAIL: shim still exists after down\n' >&2
  exit 1
fi

printf 'PASS: Docker integration test (%s)\n' "${BASE_IMAGE}"
