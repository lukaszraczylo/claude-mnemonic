#!/bin/bash
# Download ONNX Runtime libraries for embedding
# Usage: ./download-onnx-libs.sh [platform] [--force]
# Platform: darwin-arm64, linux-amd64, windows-amd64, or "all" (default)
# Use --force to re-download even if libraries exist

set -e

# Keep this at the ONNX Runtime minor that the onnxruntime_go binding in go.mod
# requires: v1.38 asks for ORT API 31 (ORT 1.31.x), and an older library fails
# with "The requested API version [31] is not available".
ONNX_VERSION="1.31.1"
ASSETS_DIR="internal/embedding/assets/lib"
PLATFORM="${1:-all}"
FORCE_DOWNLOAD=false

# Check for --force flag
for arg in "$@"; do
    if [ "$arg" = "--force" ]; then
        FORCE_DOWNLOAD=true
    fi
done

# Auto-detect platform if not specified
if [ "$PLATFORM" = "auto" ]; then
    OS=$(uname -s | tr '[:upper:]' '[:lower:]')
    ARCH=$(uname -m)
    case "$OS" in
        darwin) OS="darwin" ;;
        linux) OS="linux" ;;
        mingw*|msys*|cygwin*) OS="windows" ;;
        *) echo "Unsupported OS: $OS"; exit 1 ;;
    esac
    case "$ARCH" in
        x86_64|amd64) ARCH="amd64" ;;
        arm64|aarch64) ARCH="arm64" ;;
        *) echo "Unsupported arch: $ARCH"; exit 1 ;;
    esac
    PLATFORM="${OS}-${ARCH}"
fi

# Temporary directory for downloads
TEMP_DIR=$(mktemp -d)
trap "rm -rf ${TEMP_DIR}" EXIT

# Get the installed version for a platform
get_installed_version() {
    local plat="$1"
    local version_file="${ASSETS_DIR}/${plat}/.version"
    if [ -f "$version_file" ]; then
        cat "$version_file"
    else
        echo ""
    fi
}

# Gzip the libraries: Go embeds the .gz and gunzips once at first use, which
# shrinks the worker binary by roughly 25 MB.
compress_libs() {
    local plat="$1"
    local f
    for f in "${ASSETS_DIR}/${plat}"/*.dylib "${ASSETS_DIR}/${plat}"/*.so "${ASSETS_DIR}/${plat}"/*.dll; do
        if [ -f "$f" ]; then
            gzip -9 -n -f "$f"
        fi
    done
}

# Write version file after successful download
write_version_file() {
    local plat="$1"
    compress_libs "$plat"
    echo "${ONNX_VERSION}" > "${ASSETS_DIR}/${plat}/.version"
}

# Check if version matches
version_matches() {
    local plat="$1"
    local installed_version
    installed_version=$(get_installed_version "$plat")
    [ "$installed_version" = "$ONNX_VERSION" ]
}

# Microsoft made github.com/microsoft/onnxruntime private on 17 Nov 2026, so the
# release downloads return 404. The NuGet package carries the same native
# libraries for every platform and is unaffected.
NUGET_URL="https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/${ONNX_VERSION}/microsoft.ml.onnxruntime.${ONNX_VERSION}.nupkg"

# extract_member <zip> <member> <destination file>
# The windows-2025 runner image no longer ships unzip (image 20261207.335), so
# fall back to PowerShell on Windows. Runners with unzip keep using it.
extract_member() {
    local pkg="$1" member="$2" dest="$3" ps1
    if command -v unzip >/dev/null 2>&1; then
        unzip -p "$pkg" "$member" >"$dest"
        return
    fi
    ps1="${TEMP_DIR}/extract-member.ps1"
    cat >"$ps1" <<'PS1'
param([string]$Pkg, [string]$Member, [string]$Dest)
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::OpenRead($Pkg)
try {
    $entry = $zip.GetEntry($Member)
    if (-not $entry) { Write-Error "no entry $Member in $Pkg"; exit 1 }
    $out = [System.IO.File]::Create($Dest)
    try { $entry.Open().CopyTo($out) } finally { $out.Dispose() }
} finally { $zip.Dispose() }
PS1
    powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass \
        -File "$(cygpath -w -a "$ps1")" \
        -Pkg "$(cygpath -w -a "$pkg")" -Member "$member" -Dest "$(cygpath -w -a "$dest")"
}

# fetch_nuget <path inside the package> <destination file>
fetch_nuget() {
    local member="$1" dest="$2"
    if [ ! -s "${TEMP_DIR}/onnxruntime.nupkg" ]; then
        echo "Downloading ONNX Runtime ${ONNX_VERSION} from NuGet..."
        curl -fsSL --retry 3 "${NUGET_URL}" -o "${TEMP_DIR}/onnxruntime.nupkg"
    fi
    extract_member "${TEMP_DIR}/onnxruntime.nupkg" "$member" "$dest"
}

download_darwin_arm64() {
    echo "Downloading darwin-arm64..."
    mkdir -p "${ASSETS_DIR}/darwin-arm64"
    fetch_nuget "runtimes/osx-arm64/native/libonnxruntime.dylib" "${ASSETS_DIR}/darwin-arm64/libonnxruntime.dylib"
    write_version_file "darwin-arm64"
}

download_linux_amd64() {
    echo "Downloading linux-amd64..."
    mkdir -p "${ASSETS_DIR}/linux-amd64"
    fetch_nuget "runtimes/linux-x64/native/libonnxruntime.so" "${ASSETS_DIR}/linux-amd64/libonnxruntime.so"
    fetch_nuget "runtimes/linux-x64/native/libonnxruntime_providers_shared.so" "${ASSETS_DIR}/linux-amd64/libonnxruntime_providers_shared.so" 2>/dev/null || true
    write_version_file "linux-amd64"
}

download_linux_arm64() {
    echo "Downloading linux-arm64..."
    mkdir -p "${ASSETS_DIR}/linux-arm64"
    fetch_nuget "runtimes/linux-arm64/native/libonnxruntime.so" "${ASSETS_DIR}/linux-arm64/libonnxruntime.so"
    fetch_nuget "runtimes/linux-arm64/native/libonnxruntime_providers_shared.so" "${ASSETS_DIR}/linux-arm64/libonnxruntime_providers_shared.so" 2>/dev/null || true
    write_version_file "linux-arm64"
}

download_windows_amd64() {
    echo "Downloading windows-amd64..."
    mkdir -p "${ASSETS_DIR}/windows-amd64"
    fetch_nuget "runtimes/win-x64/native/onnxruntime.dll" "${ASSETS_DIR}/windows-amd64/onnxruntime.dll"
    fetch_nuget "runtimes/win-x64/native/onnxruntime_providers_shared.dll" "${ASSETS_DIR}/windows-amd64/onnxruntime_providers_shared.dll" 2>/dev/null || true
    write_version_file "windows-amd64"
}

# Check if library already exists for a platform
lib_exists() {
    local plat="$1"
    case "$plat" in
        darwin-*) [ -f "${ASSETS_DIR}/${plat}/libonnxruntime.dylib.gz" ] ;;
        linux-*) [ -f "${ASSETS_DIR}/${plat}/libonnxruntime.so.gz" ] ;;
        windows-*) [ -f "${ASSETS_DIR}/${plat}/onnxruntime.dll.gz" ] ;;
        *) return 1 ;;
    esac
}

# Download only if not present or version mismatch
download_if_needed() {
    local plat="$1"
    local need_download=false
    local reason=""

    if [ "$FORCE_DOWNLOAD" = true ]; then
        need_download=true
        reason="forced"
    elif ! lib_exists "$plat"; then
        need_download=true
        reason="not found"
    elif ! version_matches "$plat"; then
        local installed_version
        installed_version=$(get_installed_version "$plat")
        need_download=true
        reason="version mismatch (installed: ${installed_version:-unknown}, required: ${ONNX_VERSION})"
    fi

    if [ "$need_download" = true ]; then
        if [ -n "$reason" ] && [ "$reason" != "not found" ]; then
            echo "Re-downloading ${plat}: ${reason}"
        fi
        # Remove old library before downloading
        rm -rf "${ASSETS_DIR}/${plat}"
        case "$plat" in
            darwin-arm64) download_darwin_arm64 ;;
            linux-amd64) download_linux_amd64 ;;
            linux-arm64) download_linux_arm64 ;;
            windows-amd64) download_windows_amd64 ;;
        esac
    else
        echo "Library for ${plat} already exists (v${ONNX_VERSION}), skipping download"
    fi
}

echo "ONNX Runtime v${ONNX_VERSION} - Platform: ${PLATFORM}"

case "$PLATFORM" in
    darwin-arm64|linux-amd64|linux-arm64|windows-amd64)
        download_if_needed "$PLATFORM"
        ;;
    all)
        download_if_needed darwin-arm64
        download_if_needed linux-amd64
        download_if_needed linux-arm64
        download_if_needed windows-amd64
        ;;
    *)
        echo "Unknown platform: $PLATFORM"
        echo "Supported: darwin-arm64, linux-amd64, linux-arm64, windows-amd64, all, auto"
        exit 1
        ;;
esac

echo "Done!"
