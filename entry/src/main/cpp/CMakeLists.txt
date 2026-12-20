cmake_minimum_required(VERSION 3.5.0)
project(HomoXnet)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})
set(CMAKE_SKIP_RPATH TRUE)

if(DEFINED PACKAGE_FIND_FILE)
    include(${PACKAGE_FIND_FILE})
endif()

# 两种协议和诊断 ABI 共用一个 Go runtime。
add_library(vpncore SHARED IMPORTED)
set_target_properties(vpncore PROPERTIES
    IMPORTED_LOCATION ${NATIVERENDER_ROOT_PATH}/../../../libs/${OHOS_ARCH}/libvpncore.so
)

add_library(entry SHARED
    napi_init.cpp
    napi_shared.cpp
    napi_dns_probe.cpp
    napi_wireguard.cpp
    napi_runtime_probe.cpp
    napi_taildrop.cpp
)
target_include_directories(entry PRIVATE
    ${NATIVERENDER_ROOT_PATH}/include
)
target_link_libraries(entry PUBLIC
    libace_napi.z.so
    libhilog_ndk.z.so
    vpncore
)
