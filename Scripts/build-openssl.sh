#!/usr/bin/env bash

# SPDX-FileCopyrightText: 2026 Mamontov Design
# SPDX-License-Identifier: GPL-3.0-only

set -euo pipefail

# Builds static OpenSSL libraries into the project's vendored artifacts.
# This keeps the libtorrent rebuild pipeline independent from Homebrew.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

OPENSSL_VERSION="${OPENSSL_VERSION:-3.6.5}"
if [[ ! "${OPENSSL_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Expected a stable OpenSSL version (major.minor.patch)" >&2
  exit 1
fi
if [[ "${OPENSSL_VERSION}" == "3.6.5" ]]; then
  OPENSSL_ARCHIVE_SHA256="a2157c2830efdec3788939b00c9b0638306d3f0bbb76dc4832ee503bb397df98"
else
  : "${OPENSSL_ARCHIVE_SHA256:?Set the published SHA-256 for a custom OpenSSL version}"
fi
if [[ ! "${OPENSSL_ARCHIVE_SHA256}" =~ ^[0-9a-f]{64}$ ]]; then
  echo "Expected a lowercase 64-digit SHA-256" >&2
  exit 1
fi
OPENSSL_ARCHIVE_NAME="openssl-${OPENSSL_VERSION}.tar.gz"
OPENSSL_SOURCE_URL="https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/${OPENSSL_ARCHIVE_NAME}"

SOURCE_ARCHIVE_PATH="${ROOT_DIR}/Vendor/Sources/${OPENSSL_ARCHIVE_NAME}"
SOURCE_ROOT_DIR="${ROOT_DIR}/.build/vendor-src"
SOURCE_DIR="${SOURCE_ROOT_DIR}/openssl-${OPENSSL_VERSION}"
INSTALL_DIR="${ROOT_DIR}/Vendor/Artifacts/openssl/macos-arm64"
STAGE_DIR="${SOURCE_DIR}/.stage"
ARTIFACTS="${STAGE_DIR}/usr/local"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-26.0}"

log() {
  printf '\n[%s] %s\n' "build-openssl" "$1"
}

require_command() {
  local name="$1"
  if ! command -v "${name}" >/dev/null 2>&1; then
    echo "Required command not found: ${name}" >&2
    exit 1
  fi
}

download_sources_if_needed() {
  mkdir -p "${ROOT_DIR}/Vendor/Sources"

  if [[ -f "${SOURCE_ARCHIVE_PATH}" ]]; then
    log "Source archive already exists: ${SOURCE_ARCHIVE_PATH}"
    verify_source_archive "${SOURCE_ARCHIVE_PATH}"
    return
  fi

  log "Downloading OpenSSL ${OPENSSL_VERSION} sources"
  (
    download="$(mktemp "${SOURCE_ARCHIVE_PATH}.XXXXXX")"
    trap 'rm -f "${download}"' EXIT
    curl --fail --location --proto "=https" --proto-redir "=https" --retry 2 "${OPENSSL_SOURCE_URL}" -o "${download}"
    verify_source_archive "${download}"
    mv "${download}" "${SOURCE_ARCHIVE_PATH}"
  )
}

verify_source_archive() {
  local actual_sha256
  actual_sha256="$(shasum -a 256 "$1" | awk '{print $1}')"
  if [[ "${actual_sha256}" != "${OPENSSL_ARCHIVE_SHA256}" ]]; then
    echo "Unexpected OpenSSL source archive SHA-256: ${actual_sha256}" >&2
    exit 1
  fi
}

extract_sources() {
  log "Extracting OpenSSL sources"
  rm -rf "${SOURCE_DIR}"
  mkdir -p "${SOURCE_ROOT_DIR}"
  tar -xzf "${SOURCE_ARCHIVE_PATH}" -C "${SOURCE_ROOT_DIR}"
}

configure_and_build() {
  log "Configuring OpenSSL"

  (
    cd "${SOURCE_DIR}"
    local sdk_root
    sdk_root="$(xcrun --sdk macosx --show-sdk-path)"

    export CC="${CC:-$(xcrun --find clang)}"
    export CXX="${CXX:-$(xcrun --find clang++)}"
    export SDKROOT="${SDKROOT:-${sdk_root}}"
    export CPPFLAGS="${CPPFLAGS:-} -isysroot ${SDKROOT}"
    export CFLAGS="${CFLAGS:-} -arch arm64 -isysroot ${SDKROOT}"
    export CXXFLAGS="${CXXFLAGS:-} -arch arm64 -isysroot ${SDKROOT}"
    export LDFLAGS="${LDFLAGS:-} -arch arm64 -isysroot ${SDKROOT}"

    perl ./Configure \
      darwin64-arm64-cc \
      no-shared \
      no-tests \
      no-module \
      no-apps \
      --prefix=/usr/local \
      --openssldir=/etc/ssl \
      --libdir=lib

    make -j "${OPENSSL_BUILD_JOBS:-2}"
    # Stage under the checkout; never install into the system prefix.
    make install_sw DESTDIR="${STAGE_DIR}"
  )
  # Keep the vendored pkg-config files relocatable.
  for pc in "${ARTIFACTS}"/lib/pkgconfig/*.pc; do
    sed -i '' 's|^prefix=.*$|prefix=${pcfiledir}/../..|; s/[[:blank:]]*$//' "${pc}"
  done
  for cmake in "${ARTIFACTS}"/lib/cmake/OpenSSL/*.cmake; do
    sed -i '' 's/[[:blank:]]*$//' "${cmake}"
  done
}

write_metadata() {
  log "Updating OpenSSL metadata"
  cat > "${ARTIFACTS}/BUILD-METADATA.md" <<EOF
# OpenSSL Build Metadata

Last updated: $(date '+%Y-%m-%d %H:%M:%S %z')

- Version: ${OPENSSL_VERSION}
- Source: ${OPENSSL_SOURCE_URL}
- Source SHA-256: ${OPENSSL_ARCHIVE_SHA256}
- Target: arm64, macOS ${MACOSX_DEPLOYMENT_TARGET}
- Linkage: static
- Artifacts:
  - \`lib/libssl.a\`
  - \`lib/libcrypto.a\`
  - \`include/openssl/\`
EOF
}

install_artifacts() {
  # Leave the last working set intact until the complete build has succeeded.
  for lib in ssl crypto; do
    xcrun lipo -verify_arch arm64 "${ARTIFACTS}/lib/lib${lib}.a"
  done
  grep -Fq "\"${OPENSSL_VERSION}\"" "${ARTIFACTS}/include/openssl/opensslv.h"
  mkdir -p "$(dirname "${INSTALL_DIR}")"
  local previous="${STAGE_DIR}/previous"
  if [[ -d "${INSTALL_DIR}" ]]; then
    mv "${INSTALL_DIR}" "${previous}"
  fi
  if ! mv "${ARTIFACTS}" "${INSTALL_DIR}"; then
    if [[ -d "${previous}" ]]; then mv "${previous}" "${INSTALL_DIR}"; fi
    return 1
  fi
}

main() {
  require_command curl
  require_command perl
  require_command make
  require_command tar
  require_command xcrun
  require_command shasum

  download_sources_if_needed
  extract_sources
  configure_and_build
  write_metadata
  install_artifacts

  log "Done: vendored OpenSSL artifacts are up to date"
}

main "$@"
