#!/usr/bin/env bash
# Build the macOS .pkg for DisplayXR MCP Tools.
#
# Usage:
#   DISPLAYXR_VERSION=0.3.3 ./build_installer.sh <adapter-binary> [output.pkg]
#
# <adapter-binary> is the full path to the cmake-built displayxr-mcp
# executable (e.g. build/displayxr-mcp). Output defaults to
# ./DisplayXRMCP-<version>.pkg in the current dir.
#
# Two-stage build (mirroring displayxr-runtime / Gauss demo):
#   1. pkgbuild --root <staging> --scripts scripts/   → mcp.pkg
#   2. productbuild --distribution Distribution.xml … → DisplayXRMCP-<v>.pkg
#
# Payload layout:
#   /usr/local/bin/displayxr-mcp                                       — adapter
#   /Library/Application Support/DisplayXR/Capabilities/MCP/AdapterPath  — text
#   /Library/Application Support/DisplayXR/Capabilities/MCP/Version      — text
# `Enabled` is written by the postinstall script (not staged) so the
# capability bit is owned root:wheel regardless of who staged the payload.
#
# Signing (DisplayXR/displayxr-runtime#280): the payload is signed by
# scripts/macos_sign_notarize.sh sign-tree as the last step before pkgbuild:
# Developer ID + hardened runtime + secure timestamp when
# DXR_MACOS_APP_IDENTITY is set (CI on release tags), ad-hoc otherwise, which
# is what every contributor and fork-PR build gets. The product archive is
# signed + notarized afterwards by CI (.github/workflows/build.yml), not here.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ADAPTER_BIN="${1:?Usage: $0 <adapter-binary-path> [output.pkg]}"
VERSION="${DISPLAYXR_VERSION:-0.0.0}"
OUTPUT_PKG="${2:-$(pwd)/DisplayXRMCP-${VERSION}.pkg}"

if [ ! -f "$ADAPTER_BIN" ]; then
    echo "Error: adapter binary not found at '$ADAPTER_BIN'" >&2
    exit 1
fi
if [ ! -x "$ADAPTER_BIN" ]; then
    echo "Error: adapter binary at '$ADAPTER_BIN' is not executable" >&2
    exit 1
fi

# Resolve to absolute paths so cd around doesn't break them.
ADAPTER_BIN="$(cd "$(dirname "$ADAPTER_BIN")" && pwd)/$(basename "$ADAPTER_BIN")"
OUTPUT_PKG_DIR="$(cd "$(dirname "$OUTPUT_PKG")" && pwd)"
OUTPUT_PKG="$OUTPUT_PKG_DIR/$(basename "$OUTPUT_PKG")"
mkdir -p "$OUTPUT_PKG_DIR"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "==> Building DisplayXRMCP installer"
echo "    version:     $VERSION"
echo "    adapter:     $ADAPTER_BIN"
echo "    output:      $OUTPUT_PKG"
echo "    workdir:     $WORK_DIR"

# --- Stage payload --------------------------------------------------------
PAYLOAD_ROOT="$WORK_DIR/payload"
BIN_DIR="$PAYLOAD_ROOT/usr/local/bin"
CAP_DIR="$PAYLOAD_ROOT/Library/Application Support/DisplayXR/Capabilities/MCP"
mkdir -p "$BIN_DIR" "$CAP_DIR"

cp "$ADAPTER_BIN" "$BIN_DIR/displayxr-mcp"
chmod 0755 "$BIN_DIR/displayxr-mcp"

# Companion metadata. Enabled is intentionally NOT staged — postinstall
# writes it as root so the gate file is root:wheel 0644 regardless of who
# ran this script. See installer/macos/scripts/postinstall.
printf '/usr/local/bin/displayxr-mcp' > "$CAP_DIR/AdapterPath"
printf '%s' "$VERSION"               > "$CAP_DIR/Version"
chmod 0644 "$CAP_DIR/AdapterPath" "$CAP_DIR/Version"

# Strip stray AppleDouble metadata if any crept in.
find "$PAYLOAD_ROOT" \( -name '._*' -o -name '.DS_Store' \) -delete

# --- Final code signature on the payload ----------------------------------
# MUST stay the last thing that touches the payload: any edit to the Mach-O
# after this breaks the seal. The adapter needs no entitlements (it links only
# libSystem and loads no plug-ins), so it gets the hardened runtime alone.
# With DXR_MACOS_SIGN_FALLBACK=adhoc (CI on signed builds) a failed Developer
# ID signature (typically Apple's timestamp server) degrades to ad-hoc instead
# of failing the build, and is recorded in $DXR_MACOS_SIGN_STATUS_FILE so CI
# does not try to notarize it. Signing never gates publishing.
SIGN="$SCRIPT_DIR/../../scripts/macos_sign_notarize.sh"
if ! bash "$SIGN" sign-tree "$PAYLOAD_ROOT"; then
    if [ -n "${DXR_MACOS_APP_IDENTITY:-}" ] && [ "${DXR_MACOS_SIGN_FALLBACK:-}" = "adhoc" ]; then
        echo "::warning::Developer ID signing of displayxr-mcp failed - falling back to ad-hoc; this .pkg will NOT be notarized"
        [ -n "${DXR_MACOS_SIGN_STATUS_FILE:-}" ] && echo "adhoc-fallback" >> "$DXR_MACOS_SIGN_STATUS_FILE"
        DXR_MACOS_APP_IDENTITY="" bash "$SIGN" sign-tree "$PAYLOAD_ROOT"
    else
        exit 1
    fi
fi

# --- pkgbuild: component package ------------------------------------------
COMPONENT_PKG="$WORK_DIR/mcp.pkg"
pkgbuild \
    --root "$PAYLOAD_ROOT" \
    --scripts "$SCRIPT_DIR/scripts" \
    --identifier com.displayxr.mcp \
    --version "$VERSION" \
    --install-location / \
    --ownership recommended \
    "$COMPONENT_PKG"

# --- productbuild: distribution wrapper -----------------------------------
DIST_XML="$SCRIPT_DIR/Distribution.xml"
RESOURCES_DIR="$SCRIPT_DIR/resources"

if [ ! -f "$DIST_XML" ]; then
    echo "Error: $DIST_XML not found" >&2
    exit 1
fi
if [ ! -d "$RESOURCES_DIR" ]; then
    echo "Error: $RESOURCES_DIR not found" >&2
    exit 1
fi

productbuild \
    --distribution "$DIST_XML" \
    --resources "$RESOURCES_DIR" \
    --package-path "$WORK_DIR" \
    "$OUTPUT_PKG"

echo "==> Built: $OUTPUT_PKG"
ls -lh "$OUTPUT_PKG"
