#!/usr/bin/env bash
# One-line release installer for viplix3/vix (no git clone required).
#
# Usage:
#   curl -fsSL https://github.com/viplix3/vix/releases/latest/download/bootstrap.sh | bash
#   curl -fsSL https://github.com/viplix3/vix/releases/latest/download/bootstrap.sh | bash -s -- --no-plugins
#   VIX_VERSION=v0.1.0 curl -fsSL https://github.com/viplix3/vix/releases/latest/download/bootstrap.sh | bash
set -euo pipefail

REPO="${VIX_REPO:-viplix3/vix}"
INSTALL_DIR="${VIX_HOME:-$HOME/.local/share/vix}"
VERSION="${VIX_VERSION:-latest}"
INSTALL_ARGS=()

while [ "$#" -gt 0 ]; do
    case "$1" in
        --version)
            VERSION="${2:?--version requires a tag like v0.1.0}"
            shift
            ;;
        --dir)
            INSTALL_DIR="${2:?--dir requires a path}"
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: bootstrap.sh [--version <vX.Y.Z|latest>] [--dir <path>] [install.sh options...]

Downloads a verified viplix3/vix release archive, unpacks it into
~/.local/share/vix (or --dir / $VIX_HOME), and runs install.sh with any
remaining arguments (e.g. --no-plugins, --join-hub, --work-config-dir <path>).
EOF
            exit 0
            ;;
        *)
            INSTALL_ARGS+=("$1")
            ;;
    esac
    shift
done

command -v curl >/dev/null 2>&1 || { echo "Error: curl is required." >&2; exit 1; }
command -v tar  >/dev/null 2>&1 || { echo "Error: tar is required." >&2; exit 1; }

INSTALL_DIR="${INSTALL_DIR%/}"
[ -n "$INSTALL_DIR" ] || { echo "Error: --dir cannot be empty or /." >&2; exit 1; }

if [ -d "${INSTALL_DIR}/.git" ]; then
    echo "Error: ${INSTALL_DIR} is a git checkout; run 'git pull' and '${INSTALL_DIR}/install.sh' instead." >&2
    exit 1
fi

if [ "$VERSION" = "latest" ]; then
    effective_url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/${REPO}/releases/latest")"
    TAG="${effective_url##*/}"
else
    TAG="v${VERSION#v}"
fi

if ! printf '%s\n' "$TAG" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$'; then
    echo "Error: resolved release tag '${TAG}' is not a valid vX.Y.Z version." >&2
    exit 1
fi

BASE_URL="${VIX_RELEASE_BASE_URL:-https://github.com/${REPO}/releases/download/${TAG}}"
TARBALL="vix-${TAG}.tar.gz"
TMP_DIR="$(mktemp -d)"
STAGE_DIR=""
cleanup() {
    rm -rf "$TMP_DIR"
    if [ -n "$STAGE_DIR" ]; then
        rm -rf "$STAGE_DIR"
    fi
}
trap cleanup EXIT

verify_sha256() {
    local sums_file="$1" target_path="$2" target_name="$3"
    local expected actual
    expected="$(awk -v f="$target_name" '{ name = $2; sub(/^\*/, "", name); if (name == f) { print $1; exit } }' "$sums_file")"
    [ -n "$expected" ] || { echo "Error: ${target_name} missing from SHA256SUMS." >&2; return 1; }
    if command -v sha256sum >/dev/null 2>&1; then
        actual="$(sha256sum "$target_path" | awk '{ print $1 }')"
    elif command -v shasum >/dev/null 2>&1; then
        actual="$(shasum -a 256 "$target_path" | awk '{ print $1 }')"
    else
        echo "Error: sha256sum or shasum is required to verify the release checksum." >&2
        return 1
    fi
    if [ "$actual" != "$expected" ]; then
        echo "Error: SHA-256 mismatch for ${target_name} (expected ${expected}, got ${actual})." >&2
        return 1
    fi
}

echo "==> Downloading ${REPO} ${TAG}"
curl -fsSL "${BASE_URL}/${TARBALL}" -o "${TMP_DIR}/${TARBALL}"
curl -fsSL "${BASE_URL}/SHA256SUMS" -o "${TMP_DIR}/SHA256SUMS"
verify_sha256 "${TMP_DIR}/SHA256SUMS" "${TMP_DIR}/${TARBALL}" "$TARBALL"
echo "==> Verified SHA-256 for ${TARBALL}"

tar -xzf "${TMP_DIR}/${TARBALL}" -C "$TMP_DIR"
EXTRACTED="${TMP_DIR}/vix-${TAG}"
[ -f "${EXTRACTED}/install.sh" ] || {
    echo "Error: release archive ${TARBALL} is missing install.sh." >&2
    exit 1
}

mkdir -p "$(dirname "$INSTALL_DIR")"
STAGE_DIR="${INSTALL_DIR}.new.$$"
rm -rf "$STAGE_DIR"
mv "$EXTRACTED" "$STAGE_DIR"

if [ -e "$INSTALL_DIR" ]; then
    BACKUP_DIR="${INSTALL_DIR}.old.$$"
    rm -rf "$BACKUP_DIR"
    mv "$INSTALL_DIR" "$BACKUP_DIR"
    if ! mv "$STAGE_DIR" "$INSTALL_DIR"; then
        mv "$BACKUP_DIR" "$INSTALL_DIR" || true
        exit 1
    fi
    STAGE_DIR=""
    rm -rf "$BACKUP_DIR"
else
    mv "$STAGE_DIR" "$INSTALL_DIR"
    STAGE_DIR=""
fi

echo "==> Installed ${REPO} ${TAG} to ${INSTALL_DIR}"
if [ "${#INSTALL_ARGS[@]}" -gt 0 ]; then
    bash "${INSTALL_DIR}/install.sh" "${INSTALL_ARGS[@]}"
else
    bash "${INSTALL_DIR}/install.sh"
fi
