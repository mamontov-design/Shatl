#!/usr/bin/env bash

# SPDX-License-Identifier: GPL-3.0-only

export ARCH="${ARCH:-$(uname -m)}"
case "${ARCH}" in
  arm64|x86_64) ;;
  *) echo "Unsupported macOS architecture: ${ARCH}" >&2; exit 1 ;;
esac
export MACOSX_DEPLOYMENT_TARGET=15.0

# Both architectures share this cache. Publish only a complete download.
download_source_archive() {
  local url="$1" path="$2" archive
  mkdir -p "$(dirname "${path}")"
  if [[ -f "${path}" ]]; then
    return
  fi

  archive="$(mktemp "${path}.XXXXXX")"
  if ! curl --fail --location --retry 2 --retry-all-errors "${url}" -o "${archive}"; then
    rm -f "${archive}"
    return 1
  fi
  mv -f "${archive}" "${path}"
}
