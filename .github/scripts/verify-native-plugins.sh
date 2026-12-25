#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
PLUGINS_DIR="${REPO_ROOT}/Assets/ASTC Encoder/Plugins"
REQUIRE_OPENHARMONY=false

for arg in "$@"; do
  case "${arg}" in
    --require-openharmony) REQUIRE_OPENHARMONY=true ;;
  esac
done

REQUIRED_SYMBOLS=(
  "astcenc_config_init"
  "astcenc_context_alloc"
  "astcenc_compress_image"
  "astcenc_compress_reset"
  "astcenc_compress_cancel"
  "astcenc_decompress_image"
  "astcenc_decompress_reset"
  "astcenc_context_free"
)

GLES_MIP_TAIL_SYMBOLS=(
  "UnityPluginLoad"
  "UnityPluginUnload"
  "AstcGlesMipTailCallbacks"
  "AstcGlesMipTailCreateGeneral"
  "AstcGlesMipTailStatus"
  "AstcGlesMipTailSubmissionStatus"
  "AstcGlesMipTailRelease"
  "AstcGlesFenceCallbacks"
  "AstcGlesFenceCreate"
  "AstcGlesFenceStatus"
  "AstcGlesFenceRelease"
)

GPU_TIMESTAMP_SYMBOLS=(
  "UnityPluginLoad"
  "UnityPluginUnload"
  "AstcGpuTimestampGetCallback"
  "AstcGpuTimestampRead"
)

check_not_lfs_pointer() {
  local path="$1"
  if [[ ! -f "${path}" ]]; then
    echo "ERROR: Missing native plugin: ${path}" >&2
    exit 1
  fi
  if head -n 1 "${path}" | grep -q "^version https://git-lfs.github.com/spec/v1"; then
    echo "ERROR: Native plugin is still a Git LFS pointer (run 'git lfs pull'): ${path}" >&2
    exit 1
  fi
}

check_elf_symbol_list() {
  local path="$1"
  shift
  local exports
  exports="$(nm -D --defined-only "${path}")"
  for sym in "$@"; do
    if ! grep -q " T ${sym}$" <<< "${exports}"; then
      echo "ERROR: Missing exported symbol '${sym}' in ${path}" >&2
      exit 1
    fi
  done
}

check_elf_symbols() {
  check_elf_symbol_list "$1" "${REQUIRED_SYMBOLS[@]}"
}

check_ohos_dynamic_deps() {
  local path="$1"
  if command -v readelf >/dev/null 2>&1; then
    local dyn
    dyn="$(readelf -d "${path}")"
    if grep -qE 'NEEDED.*\[(liblog\.so|libandroid\.so|libc\+\+_shared\.so)\]' <<< "${dyn}"; then
      echo "ERROR: Unexpected Android Bionic or shared-STL dependency in OpenHarmony library ${path}" >&2
      echo "${dyn}" >&2
      exit 1
    fi
  fi
}

check_ohos_so() {
  local path="$1"
  local arch_regex="$2"
  local kind="$3"
  check_not_lfs_pointer "${path}"
  file "${path}"
  file "${path}" | grep -q "${arch_regex}"
  check_ohos_dynamic_deps "${path}"
  case "${kind}" in
    cpu) check_elf_symbols "${path}" ;;
    miptail) check_elf_symbol_list "${path}" "${GLES_MIP_TAIL_SYMBOLS[@]}" ;;
    timestamp) check_elf_symbol_list "${path}" "${GPU_TIMESTAMP_SYMBOLS[@]}" ;;
  esac
}

check_binary_contains_symbols() {
  local path="$1"
  local dump
  dump="$(strings "${path}")"
  for sym in "${REQUIRED_SYMBOLS[@]}"; do
    if ! grep -q "${sym}" <<< "${dump}"; then
      echo "ERROR: Missing expected symbol reference '${sym}' in ${path}" >&2
      exit 1
    fi
  done
}

echo "[verify-native-plugins] Checking prebuilt native plugins..."

WIN_SSE41="${PLUGINS_DIR}/x64/astcenc-sse4.1-shared.dll"
WIN_AVX2="${PLUGINS_DIR}/x64/astcenc-avx2-shared.dll"
MAC_DYLIB="${PLUGINS_DIR}/Mac/libastcenc-shared.dylib"
ANDROID_ARM64="${PLUGINS_DIR}/Android/arm64-v8a/libastcenc-neon-shared.so"
ANDROID_ARMV7="${PLUGINS_DIR}/Android/armeabi-v7a/libastcenc-none-shared.so"
IOS_STATIC="${PLUGINS_DIR}/iOS/libastcenc-neon-static.a"

for f in "${WIN_SSE41}" "${WIN_AVX2}" "${MAC_DYLIB}" "${ANDROID_ARM64}" "${ANDROID_ARMV7}" "${IOS_STATIC}"; do
  check_not_lfs_pointer "${f}"
  file "${f}"
done

file "${WIN_SSE41}" | grep -q "PE32+.*x86-64"
file "${WIN_AVX2}" | grep -q "PE32+.*x86-64"
file "${MAC_DYLIB}" | grep -q "Mach-O universal binary"
file "${ANDROID_ARM64}" | grep -q "ELF 64-bit.*ARM aarch64"
file "${ANDROID_ARMV7}" | grep -q "ELF 32-bit.*ARM"
file "${IOS_STATIC}" | grep -q "ar archive"

check_elf_symbols "${ANDROID_ARM64}"
check_elf_symbols "${ANDROID_ARMV7}"
check_binary_contains_symbols "${WIN_SSE41}"
check_binary_contains_symbols "${WIN_AVX2}"
check_binary_contains_symbols "${MAC_DYLIB}"
check_binary_contains_symbols "${IOS_STATIC}"

if [[ -f "${PLUGINS_DIR}/Linux/x86_64/libastcenc-sse4.1-shared.so" ]]; then
  LINUX_SO="${PLUGINS_DIR}/Linux/x86_64/libastcenc-sse4.1-shared.so"
  file "${LINUX_SO}" | grep -q "ELF 64-bit.*x86-64"
  check_elf_symbols "${LINUX_SO}"
fi

OHOS_DIR="${PLUGINS_DIR}/OpenHarmony"
if [[ "${REQUIRE_OPENHARMONY}" == "true" || -d "${OHOS_DIR}" ]]; then
  echo "[verify-native-plugins] Checking OpenHarmony native plugins..."
  OHOS_ARM64_CPU="${OHOS_DIR}/arm64-v8a/libastcenc-neon-shared.so"
  OHOS_ARM64_TAIL="${OHOS_DIR}/arm64-v8a/libastc-gles-mip-tail.so"
  OHOS_ARM64_TS="${OHOS_DIR}/arm64-v8a/libastc-gpu-timestamp.so"
  OHOS_X64_CPU="${OHOS_DIR}/x86_64/libastcenc-sse4.1-shared.so"
  OHOS_X64_TAIL="${OHOS_DIR}/x86_64/libastc-gles-mip-tail.so"
  OHOS_X64_TS="${OHOS_DIR}/x86_64/libastc-gpu-timestamp.so"
  OHOS_ARMV7_CPU="${OHOS_DIR}/armeabi-v7a/libastcenc-none-shared.so"

  if [[ "${REQUIRE_OPENHARMONY}" == "true" || -f "${OHOS_ARM64_CPU}" ]]; then
    check_ohos_so "${OHOS_ARM64_CPU}" "ELF 64-bit.*ARM aarch64" "cpu"
  fi
  if [[ "${REQUIRE_OPENHARMONY}" == "true" || -f "${OHOS_ARM64_TAIL}" ]]; then
    check_ohos_so "${OHOS_ARM64_TAIL}" "ELF 64-bit.*ARM aarch64" "miptail"
  fi
  if [[ "${REQUIRE_OPENHARMONY}" == "true" || -f "${OHOS_ARM64_TS}" ]]; then
    check_ohos_so "${OHOS_ARM64_TS}" "ELF 64-bit.*ARM aarch64" "timestamp"
  fi
  if [[ "${REQUIRE_OPENHARMONY}" == "true" || -f "${OHOS_X64_CPU}" ]]; then
    check_ohos_so "${OHOS_X64_CPU}" "ELF 64-bit.*x86-64" "cpu"
  fi
  if [[ "${REQUIRE_OPENHARMONY}" == "true" || -f "${OHOS_X64_TAIL}" ]]; then
    check_ohos_so "${OHOS_X64_TAIL}" "ELF 64-bit.*x86-64" "miptail"
  fi
  if [[ "${REQUIRE_OPENHARMONY}" == "true" || -f "${OHOS_X64_TS}" ]]; then
    check_ohos_so "${OHOS_X64_TS}" "ELF 64-bit.*x86-64" "timestamp"
  fi
  if [[ -f "${OHOS_ARMV7_CPU}" ]]; then
    check_ohos_so "${OHOS_ARMV7_CPU}" "ELF 32-bit.*ARM" "cpu"
  fi
fi

echo "[verify-native-plugins] All native plugin binaries and required P/Invoke symbols verified."
