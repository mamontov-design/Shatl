# Vendored Artifacts

Last updated: 2026-12-02 13:52:52 +0700

## libtorrent

- Version: 2.1.3
- Source: https://github.com/arvidn/libtorrent/releases/download/v2.1.3/libtorrent-rasterbar-2.1.3.tar.gz
- Source SHA-256: de05681acc564651211b4351af7d633a7a225587f0604611d657729dec299ae6
- Linkage: static
- C++ standard: 20
- WebTorrent: disabled
- Artifact: `Vendor/Artifacts/libtorrent/macos-arm64/lib/libtorrent-rasterbar.a`

## OpenSSL

- Version: 3.6.1
- Source: vendored static build produced by `Scripts/build-openssl.sh`
- Artifact root: `Vendor/Artifacts/openssl/macos-arm64`
- Artifacts:
  - `Vendor/Artifacts/openssl/macos-arm64/lib/libssl.a`
  - `Vendor/Artifacts/openssl/macos-arm64/lib/libcrypto.a`
  - `Vendor/Artifacts/openssl/macos-arm64/include/openssl/`

## Notes

Normal application builds and vendored artifact rebuilds do not depend on Homebrew paths.
Rebuilds use vendored OpenSSL artifacts and a local CMake/Ninja toolchain.
