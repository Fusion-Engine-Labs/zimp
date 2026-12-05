#!/usr/bin/env bash
# Installs the shader tools pinned in fusion-workspace's toolchain.lock, using
# its setup.sh, then exposes them to later CI steps the way this job's tests
# should find them. setup.sh verifies the download and probes every tool;
# this script checks only that the chosen selection works.
#
# Usage: use_workspace_shader_tools.sh <fusion-workspace checkout>
# SHADER_TOOLS_SELECT chooses how zimp finds slangc and spirv-cross:
#   path (default)  the SDK bin directory goes on PATH; ZIMP_* stay unset;
#   environment     they stay off PATH and ZIMP_SLANGC/ZIMP_SPIRV_CROSS hold
#                   their absolute paths. The validators are still on PATH.
# On GitHub Actions the result is exported through GITHUB_PATH and GITHUB_ENV.
set -euo pipefail

workspace="$(cd "${1:?usage: use_workspace_shader_tools.sh <fusion-workspace checkout>}" && pwd)"
select="${SHADER_TOOLS_SELECT:-path}"
case "$select" in
    path | environment) ;;
    *)
        echo "::error::SHADER_TOOLS_SELECT must be path or environment, got '${select}'" >&2
        exit 1
        ;;
esac

"$workspace/setup.sh" --skip-system --skip-repos

# env.sh also puts the workspace's Zig first on PATH; this job keeps the Zig
# from mlugg/setup-zig, so take only the shader tool settings from it.
original_path="$PATH"
# shellcheck source=/dev/null
. "$workspace/.toolchain/env.sh"
PATH="$original_path"
if [[ -z "${ZIMP_SLANGC:-}" ]]; then
    echo "::error::setup.sh installed no shader tools on this host" >&2
    exit 1
fi
sdk_bin="${ZIMP_SLANGC%/*}"

if [[ "$select" == path ]]; then
    path_dir="$sdk_bin"
    unset ZIMP_SLANGC ZIMP_SPIRV_CROSS
    slangc=slangc
    spirv_cross=spirv-cross
else
    # Only the validators, so slangc and spirv-cross are reachable solely
    # through the ZIMP_* variables.
    path_dir="$workspace/.toolchain/validators"
    mkdir -p "$path_dir"
    ln -sf "$sdk_bin/spirv-val" "$sdk_bin/glslangValidator" "$path_dir/"
    if command -v slangc >/dev/null || command -v spirv-cross >/dev/null; then
        echo "::error::environment mode needs slangc and spirv-cross off PATH, found $(command -v slangc spirv-cross | tr '\n' ' ')" >&2
        exit 1
    fi
    slangc="$ZIMP_SLANGC"
    spirv_cross="$ZIMP_SPIRV_CROSS"
fi
export PATH="$path_dir:$PATH"

# Run each tool the way later steps will find it.
probe() {
    local output
    if ! output="$("$@" 2>&1)"; then
        echo "::error::'$*' failed: ${output}" >&2
        exit 1
    fi
}
probe "$slangc" -v
probe "$spirv_cross" --revision
probe spirv-val --version
probe glslangValidator --version
echo "shader tools selected by ${select}: slangc=$(command -v "$slangc") spirv-cross=$(command -v "$spirv_cross")"

if [[ -n "${GITHUB_PATH:-}" ]]; then
    echo "$path_dir" >> "$GITHUB_PATH"
fi
if [[ -n "${GITHUB_ENV:-}" ]]; then
    # slangc loads its libraries by name; env.sh put them here.
    echo "LD_LIBRARY_PATH=${LD_LIBRARY_PATH}" >> "$GITHUB_ENV"
    if [[ "$select" == environment ]]; then
        echo "ZIMP_SLANGC=${slangc}" >> "$GITHUB_ENV"
        echo "ZIMP_SPIRV_CROSS=${spirv_cross}" >> "$GITHUB_ENV"
    fi
fi
