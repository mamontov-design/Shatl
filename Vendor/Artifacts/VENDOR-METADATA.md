# Vendored Artifacts

The static libraries are vendored for `arm64` and `x86_64`. Paths below use
`<arch>` for the target architecture. Both sets of archives target macOS 15.0.

## libtorrent

- Version: 2.0.14
- Source: https://github.com/arvidn/libtorrent/releases/download/v2.0.14/libtorrent-rasterbar-2.0.14.tar.gz
- Source SHA-256: 1b0b21b9755b5fbec23ca9ba2d2d10434ecb6711c39f37f5fc9d5aa25cf369c9
- Linkage: static
- Artifact: `Vendor/Artifacts/libtorrent/macos-<arch>/lib/libtorrent-rasterbar.a`

## OpenSSL

- Version: 3.6.1
- Source: vendored static build produced by `Scripts/build-openssl.sh`
- Artifact root: `Vendor/Artifacts/openssl/macos-<arch>`
- Artifacts:
  - `Vendor/Artifacts/openssl/macos-<arch>/lib/libssl.a`
  - `Vendor/Artifacts/openssl/macos-<arch>/lib/libcrypto.a`
  - `Vendor/Artifacts/openssl/macos-arm64/include/openssl/` (also installed locally when rebuilding for Intel)

## Notes

Normal application builds and vendored artifact rebuilds do not depend on Homebrew paths.
Rebuilds use vendored OpenSSL artifacts and a local CMake/Ninja toolchain.
