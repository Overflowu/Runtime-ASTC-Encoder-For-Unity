cmake_minimum_required(VERSION 3.16)
project(astc_openharmony_gpu_plugins LANGUAGES CXX)

if(NOT DEFINED UNITY_PLUGIN_HEADERS OR NOT EXISTS "${UNITY_PLUGIN_HEADERS}/IUnityGraphics.h")
    message(FATAL_ERROR "UNITY_PLUGIN_HEADERS must point to a directory containing IUnityGraphics.h and IUnityGraphicsVulkan.h")
endif()

if(NOT EXISTS "${UNITY_PLUGIN_HEADERS}/IUnityGraphicsVulkan.h")
    message(FATAL_ERROR "IUnityGraphicsVulkan.h was not found under UNITY_PLUGIN_HEADERS (${UNITY_PLUGIN_HEADERS})")
endif()

set(ASTC_NATIVE_SRC_DIR "${CMAKE_CURRENT_LIST_DIR}/../Android")

function(configure_ohos_plugin TARGET_NAME SOURCE_FILE SONAME)
    add_library(${TARGET_NAME} SHARED "${ASTC_NATIVE_SRC_DIR}/${SOURCE_FILE}")
    target_compile_features(${TARGET_NAME} PRIVATE cxx_std_17)
    target_include_directories(${TARGET_NAME} SYSTEM PRIVATE "${UNITY_PLUGIN_HEADERS}")
    target_compile_options(${TARGET_NAME} PRIVATE
        -O2
        -fPIC
        -fvisibility=hidden
        -fno-exceptions
        -fno-rtti
        -ffunction-sections
        -fdata-sections
        -Wall
        -Wextra
        -Werror
        -Wno-unused-command-line-argument
    )
    target_link_options(${TARGET_NAME} PRIVATE
        -Wl,--gc-sections
        -Wl,--exclude-libs,ALL
        -Wl,-z,defs
        -Wl,-z,max-page-size=16384
        -Wl,-soname,${SONAME}
    )
    target_link_libraries(${TARGET_NAME} PRIVATE EGL GLESv3)
    set_target_properties(${TARGET_NAME} PROPERTIES
        PREFIX "lib"
        OUTPUT_NAME "${TARGET_NAME}"
        CXX_EXTENSIONS OFF
    )
endfunction()

configure_ohos_plugin(astc-gles-mip-tail "AstcGlesMipTail.cpp" "libastc-gles-mip-tail.so")
configure_ohos_plugin(astc-gpu-timestamp "AstcGpuTimestamp.cpp" "libastc-gpu-timestamp.so")
