#!/bin/bash

# 🦔 Install the pinned age release (post-quantum file encryption), after checking its SHA-256
# Usage: bash install-age.sh [--prefix DIR] [--arch amd64|arm64|arm] [--download-only DIR] [--force]
#
# Used by install.sh and by the CI. Also works alone on a Linux machine that restores backups.
# Debian 13 ships age 1.2.1, too old for post-quantum keys: this one goes to /usr/local/bin and
# leaves the packages of the system alone.

set -euo pipefail

AGE_VERSION="1.4.0"
# To bump: download the archives and their .proof files, check the Sigsum proofs as explained in
# https://github.com/FiloSottile/age/blob/main/SIGSUM.md, then replace these three checksums.
age_sha256() {
    case "$1" in
        amd64) echo "63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd" ;;
        arm64) echo "2d6f8a8c3eb30f365103993601a71fce71e57eeccf6a4c43c42192f899eab436" ;;
        arm)   echo "691d0d9800eaea8842a3e532c1d35e1cebe1f63c604255887dc8d54c06dafbd5" ;;
        *) return 1 ;;
    esac
}

fail() { echo "💥 [ERROR] $*" >&2; exit 1; }
info() { echo "🦔 [INFO] $*"; }

PREFIX="/usr/local/bin"
ARCH=""
DOWNLOAD_ONLY=""
FORCE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --prefix) PREFIX="${2:?--prefix needs a directory}"; shift 2 ;;
        --arch) ARCH="${2:?--arch needs a value}"; shift 2 ;;
        --download-only) DOWNLOAD_ONLY="${2:?--download-only needs a directory}"; shift 2 ;;
        --force) FORCE=1; shift ;;
        *) fail "Usage: $0 [--prefix DIR] [--arch amd64|arm64|arm] [--download-only DIR] [--force]" ;;
    esac
done

[[ "$(uname -s)" == "Linux" ]] || fail "Linux only. On another system, see https://github.com/FiloSottile/age#installation"

if [[ -z "$ARCH" ]]; then
    case "$(uname -m)" in
        x86_64|amd64) ARCH="amd64" ;;
        aarch64|arm64) ARCH="arm64" ;;
        armv6l|armv7l|armv8l) ARCH="arm" ;;
        *) ARCH="$(uname -m)" ;;
    esac
fi
expected=$(age_sha256 "$ARCH") || fail "No pinned age binary for the architecture '$ARCH' (amd64, arm64 and arm only)"

if [[ -z "$DOWNLOAD_ONLY" && -z "$FORCE" ]] \
    && [[ "$("$PREFIX/age" --version 2>/dev/null)" == "v$AGE_VERSION" && "$("$PREFIX/age-keygen" --version 2>/dev/null)" == "v$AGE_VERSION" ]]; then
    info "age $AGE_VERSION already installed in $PREFIX"
    exit 0
fi

command -v curl >/dev/null 2>&1 || fail "curl is required to download age"
work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT

archive="age-v$AGE_VERSION-linux-$ARCH.tar.gz"
info "Downloading $archive..."
curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 --max-time 600 -o "$work_dir/$archive" \
    "https://github.com/FiloSottile/age/releases/download/v$AGE_VERSION/$archive" || fail "Download failed: $archive"

actual=$(sha256sum < "$work_dir/$archive") || fail "Cannot compute the checksum of $archive"
actual="${actual%% *}"
if [[ "$actual" != "$expected" ]]; then
    fail "Checksum mismatch for $archive: expected $expected, got ${actual:-nothing}. Nothing was installed."
fi
info "SHA-256 checked: $actual"

if [[ -n "$DOWNLOAD_ONLY" ]]; then
    mkdir -p "$DOWNLOAD_ONLY"
    cp "$work_dir/$archive" "$DOWNLOAD_ONLY/"
    info "Saved to $DOWNLOAD_ONLY/$archive"
    exit 0
fi

tar -xzf "$work_dir/$archive" -C "$work_dir" age/age age/age-keygen || fail "Unexpected content in $archive"
mkdir -p "$PREFIX"
trap 'rm -rf "$work_dir" "$PREFIX/.age.new" "$PREFIX/.age-keygen.new"' EXIT
for bin in age age-keygen; do
    install -m 755 "$work_dir/age/$bin" "$PREFIX/.$bin.new" || fail "Cannot write to $PREFIX (run with sudo?)"
    # Run from its destination (the temp dir may be mounted noexec) but before replacing anything
    [[ "$("$PREFIX/.$bin.new" --version 2>/dev/null)" == "v$AGE_VERSION" ]] \
        || fail "$bin does not run on this machine (binary for $ARCH, machine $(uname -m), or $PREFIX mounted noexec). Nothing was installed."
done
for bin in age age-keygen; do
    # Rename: a backup running right now keeps its binary
    mv -f "$PREFIX/.$bin.new" "$PREFIX/$bin" || fail "Cannot write to $PREFIX (run with sudo?)"
done
info "✅ age $AGE_VERSION installed in $PREFIX"

found=$(command -v age || true)
if [[ -n "$found" && "$found" != "$PREFIX/age" ]]; then
    echo "⚠️  [WARN] '$found' comes first in your PATH, before $PREFIX/age" >&2
fi
