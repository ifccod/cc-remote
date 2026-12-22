cmake_minimum_required(VERSION 3.16)
project(tailrtc C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

set(TAILRTC_CRYPTO_BACKEND "mbedtls" CACHE STRING "Crypto/DTLS backend: mbedtls or openssl")
option(TAILRTC_ENABLE_SANITIZERS "Enable AddressSanitizer and UndefinedBehaviorSanitizer" OFF)
option(TAILRTC_BUILD_TESTS "Build TailRTC C unit tests" ON)
option(TAILRTC_DTLS_SERVER_ONLY "Build TailRTC with DTLS server role only (size optimization)" OFF)
option(TAILRTC_BUILD_CLIENT "Build the TailRTC receive client (viewer side) as tailrtc_client" OFF)
if(TAILRTC_BUILD_CLIENT AND TAILRTC_DTLS_SERVER_ONLY)
    message(FATAL_ERROR "TAILRTC_BUILD_CLIENT needs the DTLS client role (TAILRTC_DTLS_SERVER_ONLY=OFF)")
endif()

if(TAILRTC_CRYPTO_BACKEND STREQUAL "openssl")
    find_package(OpenSSL 3.0 REQUIRED)
elseif(TAILRTC_CRYPTO_BACKEND STREQUAL "mbedtls")
    set(MBEDTLS_HINTS "")
    if(DEFINED ENV{TAILRTC_MBEDTLS_PREFIX} AND NOT "$ENV{TAILRTC_MBEDTLS_PREFIX}" STREQUAL "")
        list(APPEND MBEDTLS_HINTS "$ENV{TAILRTC_MBEDTLS_PREFIX}")
    endif()
    list(APPEND MBEDTLS_HINTS
        "${CMAKE_CURRENT_SOURCE_DIR}/.deps/mbedtls-min"
        /opt/homebrew/opt/mbedtls@3
        /usr/local/opt/mbedtls@3
        /opt/homebrew/opt/mbedtls
        /usr/local/opt/mbedtls
    )
    set(MBEDTLS_PREFIX "")
    foreach(_prefix IN LISTS MBEDTLS_HINTS)
        if(EXISTS "${_prefix}/include/mbedtls/build_info.h")
            file(STRINGS "${_prefix}/include/mbedtls/build_info.h" _mbed_ver REGEX "^#define[ \t]+MBEDTLS_VERSION_MAJOR[ \t]+3([^0-9]|$)")
            if(_mbed_ver)
                set(MBEDTLS_PREFIX "${_prefix}")
                break()
            endif()
        endif()
    endforeach()

    if(MBEDTLS_PREFIX)
        find_path(MBEDTLS_INCLUDE_DIR mbedtls/ssl.h PATHS "${MBEDTLS_PREFIX}/include" NO_DEFAULT_PATH)
        if(TAILRTC_DTLS_SERVER_ONLY)
            find_library(MBEDTLS_SRV_LIB mbedtls_srv PATHS "${MBEDTLS_PREFIX}/lib" NO_DEFAULT_PATH)
            if(MBEDTLS_SRV_LIB)
                set(MBEDTLS_SSL_LIB "${MBEDTLS_SRV_LIB}")
            else()
                find_library(MBEDTLS_LIB mbedtls PATHS "${MBEDTLS_PREFIX}/lib" NO_DEFAULT_PATH)
                set(MBEDTLS_SSL_LIB "${MBEDTLS_LIB}")
            endif()
        else()
            find_library(MBEDTLS_LIB mbedtls PATHS "${MBEDTLS_PREFIX}/lib" NO_DEFAULT_PATH)
            set(MBEDTLS_SSL_LIB "${MBEDTLS_LIB}")
        endif()
        find_library(MBEDX509_LIB mbedx509 PATHS "${MBEDTLS_PREFIX}/lib" NO_DEFAULT_PATH)
        find_library(MBEDCRYPTO_LIB mbedcrypto PATHS "${MBEDTLS_PREFIX}/lib" NO_DEFAULT_PATH)
    else()
        find_path(MBEDTLS_INCLUDE_DIR mbedtls/ssl.h
            HINTS /opt/homebrew/opt/mbedtls@3/include /usr/local/opt/mbedtls@3/include /opt/homebrew/opt/mbedtls/include /usr/local/include)
        find_library(MBEDTLS_LIB mbedtls HINTS /opt/homebrew/opt/mbedtls@3/lib /usr/local/opt/mbedtls@3/lib /opt/homebrew/opt/mbedtls/lib /usr/local/lib)
        set(MBEDTLS_SSL_LIB "${MBEDTLS_LIB}")
        find_library(MBEDX509_LIB mbedx509 HINTS /opt/homebrew/opt/mbedtls@3/lib /usr/local/opt/mbedtls@3/lib /opt/homebrew/opt/mbedtls/lib /usr/local/lib)
        find_library(MBEDCRYPTO_LIB mbedcrypto HINTS /opt/homebrew/opt/mbedtls@3/lib /usr/local/opt/mbedtls@3/lib /opt/homebrew/opt/mbedtls/lib /usr/local/lib)
    endif()
else()
    message(FATAL_ERROR "Unsupported TAILRTC_CRYPTO_BACKEND: ${TAILRTC_CRYPTO_BACKEND}")
endif()

if(TAILRTC_ENABLE_SANITIZERS)
    add_compile_options(-fsanitize=address,undefined -fno-omit-frame-pointer)
    add_link_options(-fsanitize=address,undefined)
endif()

set(TAILRTC_SOURCES
    src/slab.c
    src/sdp.c
    src/sdp_answer.c
    src/ice_stun.c
    src/srtp_wrap.c
    src/rtp_rtcp.c
    src/bwe.c
    src/sctp.c
    src/sctp_data.c
    src/tailrtc.c
    src/tailrtc_crypto.c
    src/tailrtc_send.c
    src/tailrtc_transport.c
    src/tailrtc_media.c
)
if(TAILRTC_CRYPTO_BACKEND STREQUAL "openssl")
    list(APPEND TAILRTC_SOURCES src/dtls_openssl.c)
else()
    list(APPEND TAILRTC_SOURCES src/dtls.c)
    if(WIN32)
        list(APPEND TAILRTC_SOURCES src/cng_alt.c src/crypto/ecp_p256_alt.c)
    elseif(APPLE)
        list(APPEND TAILRTC_SOURCES src/apple_alt.c src/crypto/ecp_p256_alt.c)
    endif()
endif()

add_library(tailrtc STATIC ${TAILRTC_SOURCES})

target_include_directories(tailrtc
    PUBLIC include
    PRIVATE src
)
if(TAILRTC_CRYPTO_BACKEND STREQUAL "openssl")
    target_compile_definitions(tailrtc PUBLIC TAILRTC_CRYPTO_OPENSSL=1)
else()
    target_include_directories(tailrtc PRIVATE ${MBEDTLS_INCLUDE_DIR})
endif()
if(NOT MSVC)
    target_compile_options(tailrtc PRIVATE -Wall -Wextra -Werror)
else()
    target_compile_options(tailrtc PRIVATE /W3 /experimental:c11atomics)
    target_compile_definitions(tailrtc PRIVATE _CRT_SECURE_NO_WARNINGS WIN32_LEAN_AND_MEAN NOMINMAX)
endif()
if(TAILRTC_DTLS_SERVER_ONLY)
    target_compile_definitions(tailrtc PRIVATE TAILRTC_DTLS_SERVER_ONLY=1)
endif()
if(UNIX AND NOT APPLE AND NOT TAILRTC_ENABLE_SANITIZERS)
    target_compile_options(tailrtc PRIVATE
        $<$<CONFIG:Release>:-Os -ffunction-sections -fdata-sections -fvisibility=hidden -fno-exceptions -fno-unwind-tables -fno-asynchronous-unwind-tables -fomit-frame-pointer -fno-ident -fmerge-all-constants>
        $<$<AND:$<CONFIG:Release>,$<C_COMPILER_ID:GNU>>:-flto=auto>
    )
    target_link_options(tailrtc INTERFACE
        $<$<AND:$<CONFIG:Release>,$<C_COMPILER_ID:GNU>>:-flto=auto>
    )
endif()
if(TAILRTC_CRYPTO_BACKEND STREQUAL "openssl")
    target_link_libraries(tailrtc PUBLIC OpenSSL::SSL OpenSSL::Crypto)
else()
    target_link_libraries(tailrtc PUBLIC ${MBEDTLS_SSL_LIB} ${MBEDX509_LIB} ${MBEDCRYPTO_LIB})
endif()

if(UNIX AND NOT APPLE)
    target_link_libraries(tailrtc PUBLIC pthread m)
elseif(APPLE)
    target_link_libraries(tailrtc PUBLIC pthread "-framework Security" "-framework CoreFoundation")
elseif(WIN32)
    target_link_libraries(tailrtc PUBLIC ws2_32 bcrypt)
endif()

# Viewer-side client. Optional and separate, so host and server-only builds are unchanged.
if(TAILRTC_BUILD_CLIENT)
    function(tailrtc_client_settings target)
        target_include_directories(${target} PRIVATE src)
        if(TAILRTC_CRYPTO_BACKEND STREQUAL "mbedtls")
            target_include_directories(${target} PRIVATE ${MBEDTLS_INCLUDE_DIR})
        endif()
        if(MSVC)
            target_compile_options(${target} PRIVATE /W3 /experimental:c11atomics)
            target_compile_definitions(${target} PRIVATE _CRT_SECURE_NO_WARNINGS WIN32_LEAN_AND_MEAN NOMINMAX)
        else()
            target_compile_options(${target} PRIVATE -Wall -Wextra -Werror)
        endif()
    endfunction()
    set(TAILRTC_CLIENT_SUPPORT src/tailrtc_client_os.c src/video_depacketizer.c)
    add_library(tailrtc_client STATIC src/tailrtc_client.c ${TAILRTC_CLIENT_SUPPORT})
    tailrtc_client_settings(tailrtc_client)
    target_link_libraries(tailrtc_client PUBLIC tailrtc)
endif()

if(TAILRTC_BUILD_TESTS)
    enable_testing()
    foreach(t test_sdp test_stun test_rtp_packetizer test_video_depacketizer test_dtls_srtp test_bwe test_bwe_chaos test_sctp test_session test_session_dualstack)
        add_executable(${t} tests/${t}.c)
        if(t STREQUAL "test_video_depacketizer")
            target_sources(${t} PRIVATE src/video_depacketizer.c)
        endif()
        target_include_directories(${t} PRIVATE src)
        if(TAILRTC_CRYPTO_BACKEND STREQUAL "mbedtls")
            target_include_directories(${t} PRIVATE ${MBEDTLS_INCLUDE_DIR})
        endif()
        if(NOT MSVC)
            target_compile_options(${t} PRIVATE -Wall -Wextra -Werror)
        else()
            target_compile_options(${t} PRIVATE /W3 /experimental:c11atomics)
            target_compile_definitions(${t} PRIVATE _CRT_SECURE_NO_WARNINGS WIN32_LEAN_AND_MEAN NOMINMAX)
        endif()
        target_link_libraries(${t} PRIVATE tailrtc)
        add_test(NAME ${t} COMMAND ${t})
    endforeach()
    if(TAILRTC_BUILD_CLIENT)
        # White-box: includes src/tailrtc_client.c for the SR parser; loopback against the real host.
        add_executable(test_client tests/test_client.c ${TAILRTC_CLIENT_SUPPORT})
        tailrtc_client_settings(test_client)
        target_link_libraries(test_client PRIVATE tailrtc)
        add_test(NAME test_client COMMAND test_client)
        add_executable(test_client_os tests/test_client_os.c src/tailrtc_client_os.c)
        tailrtc_client_settings(test_client_os)
        if(WIN32)
            target_link_libraries(test_client_os PRIVATE ws2_32)
        else()
            target_link_libraries(test_client_os PRIVATE pthread)
        endif()
        add_test(NAME test_client_os COMMAND test_client_os)

        # Link the separately built public library as a consumer would. The
        # two endpoints can also be built with different system TLS backends.
        add_executable(interop_peer tests/interop_peer.c)
        tailrtc_client_settings(interop_peer)
        target_link_libraries(interop_peer PRIVATE tailrtc_client)
        find_package(Python3 COMPONENTS Interpreter QUIET)
        if(Python3_Interpreter_FOUND)
            add_test(NAME test_client_interop COMMAND "${Python3_EXECUTABLE}"
                "${CMAKE_CURRENT_SOURCE_DIR}/tests/run_interop.py" $<TARGET_FILE:interop_peer>)
            set_tests_properties(test_client_interop PROPERTIES TIMEOUT 60)
        endif()
    endif()
endif()
