#!/bin/sh
set -eu

# Install shimmer into BIN_DIR and create the shim directory.
# Supports local clone execution (./install.sh) and piped remote execution (curl ... | sh).

SHIMMER_HOME="${SHIMMER_HOME:-${XDG_DATA_HOME:-${HOME}/.local/share}/shimmer}"
SHIMMER_HOME="${SHIMMER_HOME%/}"
SHIM_DIR="${SHIMMER_HOME}/shims"

if [ -n "${PREFIX:-}" ]; then
  BIN_DIR="${PREFIX%/}/bin"
elif [ -n "${SHIMMER_BIN_DIR:-}" ]; then
  BIN_DIR="${SHIMMER_BIN_DIR%/}"
elif [ "$(id -u)" -eq 0 ]; then
  BIN_DIR="/usr/local/bin"
else
  BIN_DIR="${HOME}/.local/bin"
fi

# Locate local bin/shimmer if running from a checkout.
SCRIPT_DIR=""
if [ -n "${0:-}" ] && [ -f "$0" ]; then
  SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)"
fi

mkdir -p "${BIN_DIR}" "${SHIM_DIR}"
TARGET="${BIN_DIR}/shimmer"

if [ -n "${SCRIPT_DIR}" ] && [ -f "${SCRIPT_DIR}/bin/shimmer" ]; then
  cp "${SCRIPT_DIR}/bin/shimmer" "${TARGET}"
else
  RAW_URL="${SHIMMER_RAW_URL:-https://raw.githubusercontent.com/jotek7/shimmer/main/bin/shimmer}"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "${RAW_URL}" -o "${TARGET}"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "${TARGET}" "${RAW_URL}"
  else
    printf 'install.sh: curl or wget is required for remote installation.\n' >&2
    exit 1
  fi
fi

chmod 755 "${TARGET}"

if [ ! -x /bin/bash ]; then
  printf 'install.sh: warning: /bin/bash was not found. shimmer requires /bin/bash.\n' >&2
fi

printf 'Installed shimmer to %s\n' "${TARGET}"
printf 'Shim directory: %s\n' "${SHIM_DIR}"

path_contains() {
  case ":${PATH:-}:" in
    *":$1:"*) return 0 ;;
    *) return 1 ;;
  esac
}

if ! path_contains "${BIN_DIR}" || ! path_contains "${SHIM_DIR}"; then
  printf '\nAdd the missing entries to your shell profile (~/.bashrc or ~/.zshrc):\n'
  if ! path_contains "${BIN_DIR}"; then
    printf '  export PATH="%s:${PATH}"\n' "${BIN_DIR}"
  fi
  if ! path_contains "${SHIM_DIR}"; then
    printf '  export PATH="%s:${PATH}"\n' "${SHIM_DIR}"
  fi
fi
