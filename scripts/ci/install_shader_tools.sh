#!/usr/bin/env bash
# Installs the pinned Linux shader tools for CI from the LunarG Vulkan SDK
# archive: downloads it (unless a cached copy is already in <install-dir>),
# verifies its SHA-256, extracts slangc, spirv-cross, spirv-val,
# glslangValidator and slangc's libraries, then probes every executable the
# way later steps will find it. Any failure exits non-zero.
#
# Usage: install_shader_tools.sh <install-dir>
# Requires VULKAN_SDK_VERSION, VULKAN_SDK_SHA256 and SLANG_VERSION.
# SHADER_TOOLS_SELECT chooses how zimp finds slangc and spirv-cross:
#   path (default)  the SDK bin directory goes on PATH;
#   environment     they stay off PATH and ZIMP_SLANGC/ZIMP_SPIRV_CROSS hold
#                   their absolute paths. The validators are still on PATH.
# On GitHub Actions the result is exported through GITHUB_PATH and GITHUB_ENV.
set -euo pipefail

version="${VULKAN_SDK_VERSION:?set VULKAN_SDK_VERSION}"
sha256="${VULKAN_SDK_SHA256:?set VULKAN_SDK_SHA256}"
slang_version="${SLANG_VERSION:?set SLANG_VERSION}"
select="${SHADER_TOOLS_SELECT:-path}"
dest="${1:?usage: install_shader_tools.sh <install-dir>}"

case "$select" in
    path | environment) ;;
    *)
        echo "::error::SHADER_TOOLS_SELECT must be path or environment, got '${select}'" >&2
        exit 1
        ;;
esac

archive_name="vulkansdk-linux-x86_64-${version}.tar.xz"
archive="${dest}/${archive_name}"
url="https://sdk.lunarg.com/sdk/download/${version}/linux/${archive_name}"

mkdir -p "$dest"
if [[ ! -f "$archive" ]]; then
    curl --fail --location --retry 3 --silent --show-error --output "${archive}.part" "$url"
    mv "${archive}.part" "$archive"
fi
# Checked on every run, so a restored cache is verified too.
echo "${sha256}  ${archive}" | sha256sum --check --strict -

bin="${version}/x86_64/bin"
# glslangValidator is a symlink to glslang.
tar -xJf "$archive" -C "$dest" --wildcards \
    "${bin}/slangc" "${bin}/spirv-cross" "${bin}/spirv-val" "${bin}/glslang" "${bin}/glslangValidator" \
    "${version}/x86_64/lib/libslang*.so"

sdk="${dest}/${version}/x86_64"
# libslang.so loads libslang-glsl-module.so by name and has no RUNPATH, so
# slangc aborts without this even when it is run by absolute path.
export LD_LIBRARY_PATH="${sdk}/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"

if [[ "$select" == path ]]; then
    path_dir="${sdk}/bin"
    slangc=slangc
    spirv_cross=spirv-cross
else
    # Only the validators, so slangc and spirv-cross are reachable solely
    # through the ZIMP_* variables.
    path_dir="${dest}/validators"
    mkdir -p "$path_dir"
    ln -sf "${sdk}/bin/spirv-val" "${sdk}/bin/glslangValidator" "$path_dir/"
    slangc="${sdk}/bin/slangc"
    spirv_cross="${sdk}/bin/spirv-cross"
fi
export PATH="${path_dir}:${PATH}"

if ! slangc_version="$("$slangc" -v 2>&1)"; then
    echo "::error::'${slangc} -v' failed: ${slangc_version}" >&2
    exit 1
fi
echo "slangc ${slangc_version}"
if [[ "$slangc_version" != "${slang_version}"* ]]; then
    echo "::error::expected slangc ${slang_version}, found ${slangc_version}" >&2
    exit 1
fi
"$spirv_cross" --revision
spirv-val --version
glslangValidator --version

if [[ -n "${GITHUB_PATH:-}" ]]; then
    echo "$path_dir" >> "$GITHUB_PATH"
fi
if [[ -n "${GITHUB_ENV:-}" ]]; then
    echo "LD_LIBRARY_PATH=${LD_LIBRARY_PATH}" >> "$GITHUB_ENV"
    if [[ "$select" == environment ]]; then
        echo "ZIMP_SLANGC=${slangc}" >> "$GITHUB_ENV"
        echo "ZIMP_SPIRV_CROSS=${spirv_cross}" >> "$GITHUB_ENV"
    fi
fi
