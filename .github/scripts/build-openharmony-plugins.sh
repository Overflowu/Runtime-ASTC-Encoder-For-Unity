#!/usr/bin/env bash
set -euo pipefail

META_ONLY=false
CPU_ONLY=false
SDK_NATIVE="${OHOS_SDK_NATIVE:-${OHOS_NDK_HOME:-}}"
UNITY_HEADERS="${UNITY_PLUGIN_HEADERS:-}"
ABIS="arm64-v8a,x86_64"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SUBMODULE_DIR="${REPO_ROOT}/ThirdParty/astc-encoder"
NATIVE_OHOS_DIR="${REPO_ROOT}/Native/OpenHarmony"
OUTPUT_ROOT="${REPO_ROOT}/Assets/ASTC Encoder/Plugins/OpenHarmony"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --meta-only)
      META_ONLY=true
      shift
      ;;
    --cpu-only)
      CPU_ONLY=true
      shift
      ;;
    --sdk-native)
      SDK_NATIVE="$2"
      shift 2
      ;;
    --unity-headers)
      UNITY_HEADERS="$2"
      shift 2
      ;;
    --abi)
      if [[ "$2" == "all" ]]; then
        ABIS="arm64-v8a,x86_64,armeabi-v7a"
      else
        ABIS="$2"
      fi
      shift 2
      ;;
    --output-dir)
      OUTPUT_ROOT="$2"
      shift 2
      ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

guid_for_key() {
  case "$1" in
    "OpenHarmony") echo "9a34092541b043e88a839750a13c716b" ;;
    "arm64-v8a") echo "72f99aa839df4151aaa0a583a14f8d63" ;;
    "x86_64") echo "1b5abda36ff94d31be5ed8cbc6d38145" ;;
    "armeabi-v7a") echo "aebf44e830af4b27ac6115389ee00abb" ;;
    "arm64-v8a/libastcenc-neon-shared.so") echo "eb11c6cced8e456fb0acec41624fbe07" ;;
    "arm64-v8a/libastc-gles-mip-tail.so") echo "f814c81a76364c3584d0fb075796e0b6" ;;
    "arm64-v8a/libastc-gpu-timestamp.so") echo "db2a767c3c89493988a27821fd89ed30" ;;
    "x86_64/libastcenc-sse4.1-shared.so") echo "838d2ea9f6b94547869aa423ccb6f86f" ;;
    "x86_64/libastc-gles-mip-tail.so") echo "8e4f886db7e44a79902355c24a8dc0ec" ;;
    "x86_64/libastc-gpu-timestamp.so") echo "d03711ee909943d092fea7a65e881ae6" ;;
    "armeabi-v7a/libastcenc-none-shared.so") echo "80ed77ee83154fc090ffaa36a44b0403" ;;
    *)
      echo "ERROR: No deterministic GUID registered for OpenHarmony key '$1'." >&2
      exit 1
      ;;
  esac
}

cpu_meta_for_abi() {
  case "$1" in
    "arm64-v8a") echo "ARM64" ;;
    "x86_64") echo "X86_64" ;;
    "armeabi-v7a") echo "ARMv7" ;;
    *)
      echo "ERROR: Unsupported OpenHarmony ABI '$1'." >&2
      exit 1
      ;;
  esac
}

write_folder_meta() {
  local folder="$1"
  local guid="$2"
  cat > "${folder}.meta" <<EOF
fileFormatVersion: 2
guid: ${guid}
folderAsset: yes
DefaultImporter:
  externalObjects: {}
  userData: 
  assetBundleName: 
  assetBundleVariant: 
EOF
}

write_plugin_meta() {
  local so_path="$1"
  local guid="$2"
  local cpu="$3"
  local preloaded="$4"
  cat > "${so_path}.meta" <<EOF
fileFormatVersion: 2
guid: ${guid}
PluginImporter:
  externalObjects: {}
  serializedVersion: 2
  iconMap: {}
  executionOrder: {}
  defineConstraints: []
  isPreloaded: ${preloaded}
  isOverridable: 0
  isExplicitlyReferenced: 0
  validateReferences: 1
  platformData:
  - first:
      : Any
    second:
      enabled: 0
      settings:
        Exclude Android: 1
        Exclude Editor: 1
        Exclude Linux64: 1
        Exclude OSXUniversal: 1
        Exclude OpenHarmony: 0
        Exclude Win: 1
        Exclude Win64: 1
        Exclude iOS: 1
  - first:
      Any: 
    second:
      enabled: 0
      settings: {}
  - first:
      Editor: Editor
    second:
      enabled: 0
      settings:
        CPU: AnyCPU
        DefaultValueInitialized: true
        OS: AnyOS
  - first:
      OpenHarmony: OpenHarmony
    second:
      enabled: 1
      settings:
        CPU: ${cpu}
        OpenHarmonySharedLibraryType: Executable
  userData: 
  assetBundleName: 
  assetBundleVariant: 
EOF
}

sync_metadata() {
  local root="$1"
  if [[ ! -d "${root}" ]]; then
    return
  fi
  write_folder_meta "${root}" "$(guid_for_key "OpenHarmony")"
  for abi in arm64-v8a x86_64 armeabi-v7a; do
    local abi_dir="${root}/${abi}"
    if [[ ! -d "${abi_dir}" ]]; then
      continue
    fi
    write_folder_meta "${abi_dir}" "$(guid_for_key "${abi}")"
    local cpu
    cpu="$(cpu_meta_for_abi "${abi}")"
    shopt -s nullglob
    for so_file in "${abi_dir}"/*.so; do
      local base
      base="$(basename "${so_file}")"
      local key="${abi}/${base}"
      local preloaded=1
      if [[ "${base}" == libastcenc-* ]]; then
        preloaded=0
      fi
      write_plugin_meta "${so_file}" "$(guid_for_key "${key}")" "${cpu}" "${preloaded}"
    done
    shopt -u nullglob
  done
}

if [[ "${META_ONLY}" == "true" ]]; then
  sync_metadata "${OUTPUT_ROOT}"
  echo "[build-openharmony-plugins] Generated Unity .meta files under ${OUTPUT_ROOT}"
  exit 0
fi

if [[ -z "${SDK_NATIVE}" || ! -d "${SDK_NATIVE}" ]]; then
  echo "ERROR: OpenHarmony native SDK path is required (--sdk-native or OHOS_SDK_NATIVE)." >&2
  exit 1
fi

TOOLCHAIN="${SDK_NATIVE}/build/cmake/ohos.toolchain.cmake"
if [[ ! -f "${TOOLCHAIN}" ]]; then
  echo "ERROR: OpenHarmony CMake toolchain not found at ${TOOLCHAIN}" >&2
  exit 1
fi

CMAKE_BIN="${SDK_NATIVE}/build-tools/cmake/bin/cmake"
if [[ ! -x "${CMAKE_BIN}" ]]; then
  CMAKE_BIN="$(command -v cmake)"
fi
NINJA_BIN="${SDK_NATIVE}/build-tools/cmake/bin/ninja"
if [[ ! -x "${NINJA_BIN}" ]]; then
  NINJA_BIN="$(command -v ninja || true)"
fi

LLVM_BIN="${SDK_NATIVE}/llvm/bin"
LLVM_STRIP="${LLVM_BIN}/llvm-strip"
LLVM_READELF="${LLVM_BIN}/llvm-readelf"
LLVM_NM="${LLVM_BIN}/llvm-nm"
if [[ ! -x "${LLVM_STRIP}" ]]; then
  echo "ERROR: llvm-strip not found at ${LLVM_STRIP}" >&2
  exit 1
fi

if [[ ! -f "${SUBMODULE_DIR}/CMakeLists.txt" ]]; then
  echo "[build-openharmony-plugins] Initializing ThirdParty/astc-encoder submodule..."
  git -C "${REPO_ROOT}" submodule update --init --depth 1 ThirdParty/astc-encoder
fi

BUILD_GPU=false
if [[ "${CPU_ONLY}" == "false" && -n "${UNITY_HEADERS}" ]]; then
  if [[ ! -f "${UNITY_HEADERS}/IUnityGraphics.h" || ! -f "${UNITY_HEADERS}/IUnityGraphicsVulkan.h" ]]; then
    echo "ERROR: --unity-headers (${UNITY_HEADERS}) must contain IUnityGraphics.h and IUnityGraphicsVulkan.h" >&2
    exit 1
  fi
  BUILD_GPU=true
elif [[ "${CPU_ONLY}" == "false" ]]; then
  echo "[build-openharmony-plugins] WARNING: --unity-headers not provided; building CPU astc-encoder libraries only." >&2
fi

JOBS="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
WORK_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

verify_ohos_so() {
  local so_path="$1"
  if [[ -x "${LLVM_READELF}" ]]; then
    local dyn
    dyn="$("${LLVM_READELF}" -d "${so_path}")"
    if grep -qE 'NEEDED.*\[(liblog\.so|libandroid\.so|libc\+\+_shared\.so)\]' <<< "${dyn}"; then
      echo "ERROR: Unexpected Android Bionic or shared-STL dependency in ${so_path}" >&2
      echo "${dyn}" >&2
      exit 1
    fi
  fi
}

IFS=',' read -r -a ABI_LIST <<< "${ABIS}"
for abi in "${ABI_LIST[@]}"; do
  abi="$(echo "${abi}" | xargs)"
  [[ -z "${abi}" ]] && continue

  case "${abi}" in
    arm64-v8a)
      ISA_FLAG="-DASTCENC_ISA_NEON=ON"
      TARGET="astcenc-neon-shared"
      SO_NAME="libastcenc-neon-shared.so"
      ;;
    x86_64)
      ISA_FLAG="-DASTCENC_ISA_SSE41=ON"
      TARGET="astcenc-sse4.1-shared"
      SO_NAME="libastcenc-sse4.1-shared.so"
      ;;
    armeabi-v7a)
      ISA_FLAG="-DASTCENC_ISA_NONE=ON"
      TARGET="astcenc-none-shared"
      SO_NAME="libastcenc-none-shared.so"
      ;;
    *)
      echo "ERROR: Unsupported ABI '${abi}'." >&2
      exit 1
      ;;
  esac

  ABI_OUT="${OUTPUT_ROOT}/${abi}"
  mkdir -p "${ABI_OUT}"

  echo "[build-openharmony-plugins] Building CPU ${SO_NAME} (${abi})..."
  CPU_BUILD="${WORK_DIR}/astcenc-${abi}"
  CMAKE_GEN_ARGS=()
  if [[ -n "${NINJA_BIN}" ]]; then
    CMAKE_GEN_ARGS=(-G Ninja "-DCMAKE_MAKE_PROGRAM=${NINJA_BIN}")
  fi

  "${CMAKE_BIN}" -S "${SUBMODULE_DIR}" -B "${CPU_BUILD}" \
    "${CMAKE_GEN_ARGS[@]}" \
    "-DCMAKE_TOOLCHAIN_FILE=${TOOLCHAIN}" \
    -DOHOS_PLATFORM=OHOS \
    "-DOHOS_ARCH=${abi}" \
    -DOHOS_STL=c++_static \
    -DCMAKE_BUILD_TYPE=Release \
    "-DCMAKE_SHARED_LINKER_FLAGS=-Wl,-z,max-page-size=16384" \
    -DASTCENC_CLI=OFF \
    -DASTCENC_SHAREDLIB=ON \
    "${ISA_FLAG}" \
    -DASTCENC_WERROR=OFF

  "${CMAKE_BIN}" --build "${CPU_BUILD}" --target "${TARGET}" --parallel "${JOBS}"

  BUILT_CPU="$(find "${CPU_BUILD}" -name "${SO_NAME}" | head -n 1)"
  if [[ -z "${BUILT_CPU}" || ! -f "${BUILT_CPU}" ]]; then
    echo "ERROR: ${SO_NAME} was not produced for ${abi}." >&2
    exit 1
  fi
  cp "${BUILT_CPU}" "${ABI_OUT}/${SO_NAME}"
  "${LLVM_STRIP}" --strip-unneeded "${ABI_OUT}/${SO_NAME}"
  verify_ohos_so "${ABI_OUT}/${SO_NAME}"
  if [[ -x "${LLVM_NM}" ]]; then
    "${LLVM_NM}" -D --defined-only "${ABI_OUT}/${SO_NAME}" | grep -q " T astcenc_config_init$"
  fi

  if [[ "${BUILD_GPU}" == "true" && ( "${abi}" == "arm64-v8a" || "${abi}" == "x86_64" ) ]]; then
    echo "[build-openharmony-plugins] Building GPU helper plugins (${abi})..."
    GPU_BUILD="${WORK_DIR}/gpu-${abi}"
    "${CMAKE_BIN}" -S "${NATIVE_OHOS_DIR}" -B "${GPU_BUILD}" \
      "${CMAKE_GEN_ARGS[@]}" \
      "-DCMAKE_TOOLCHAIN_FILE=${TOOLCHAIN}" \
      -DOHOS_PLATFORM=OHOS \
      "-DOHOS_ARCH=${abi}" \
      -DOHOS_STL=c++_static \
      -DCMAKE_BUILD_TYPE=Release \
      "-DUNITY_PLUGIN_HEADERS=${UNITY_HEADERS}"

    "${CMAKE_BIN}" --build "${GPU_BUILD}" --parallel "${JOBS}"

    for helper in libastc-gles-mip-tail.so libastc-gpu-timestamp.so; do
      BUILT_HELPER="$(find "${GPU_BUILD}" -name "${helper}" | head -n 1)"
      if [[ -z "${BUILT_HELPER}" || ! -f "${BUILT_HELPER}" ]]; then
        echo "ERROR: ${helper} was not produced for ${abi}." >&2
        exit 1
      fi
      cp "${BUILT_HELPER}" "${ABI_OUT}/${helper}"
      "${LLVM_STRIP}" --strip-unneeded "${ABI_OUT}/${helper}"
      verify_ohos_so "${ABI_OUT}/${helper}"
      if [[ -x "${LLVM_NM}" ]]; then
        "${LLVM_NM}" -D --defined-only "${ABI_OUT}/${helper}" | grep -q " T UnityPluginLoad$"
      fi
    done
  fi
done

sync_metadata "${OUTPUT_ROOT}"
echo "[build-openharmony-plugins] Installed OpenHarmony native plugins under ${OUTPUT_ROOT}"
find "${OUTPUT_ROOT}" -name '*.so' -exec ls -lh {} +
