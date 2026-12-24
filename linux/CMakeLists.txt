cmake_minimum_required(VERSION 3.20)
project(TailRemoteLinux LANGUAGES C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_C_EXTENSIONS ON)

# Reuse shared pure-C11 TailRTC with system OpenSSL 3
set(TAILRTC_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(TAILRTC_CRYPTO_BACKEND "openssl" CACHE STRING "" FORCE)
include(CTest)
option(TAILREMOTE_ENABLE_X264 "Allow a system x264 fallback for H.264 on CPU-only hosts" OFF)
option(TAILREMOTE_TEST_MEDIA "Build the CPU encoder, TailRTC and decoder loopback" OFF)
if(TAILREMOTE_TEST_MEDIA)
  if(NOT BUILD_TESTING OR NOT TAILREMOTE_ENABLE_X264)
    message(FATAL_ERROR "TAILREMOTE_TEST_MEDIA requires BUILD_TESTING and TAILREMOTE_ENABLE_X264")
  endif()
  # Local variables keep a previous test build from changing the next host configuration.
  set(TAILRTC_BUILD_CLIENT ON)
  set(TAILRTC_DTLS_SERVER_ONLY OFF)
else()
  set(TAILRTC_DTLS_SERVER_ONLY ON)
endif()
add_subdirectory("${CMAKE_CURRENT_SOURCE_DIR}/../tailrtc" "${CMAKE_CURRENT_BINARY_DIR}/tailrtc")

find_package(PkgConfig REQUIRED)
pkg_check_modules(WAYLAND_CLIENT REQUIRED IMPORTED_TARGET wayland-client)
pkg_check_modules(WAYLAND_PROTOCOLS REQUIRED wayland-protocols)
pkg_get_variable(WAYLAND_PROTOCOLS_DIR wayland-protocols pkgdatadir)
find_program(WAYLAND_SCANNER wayland-scanner REQUIRED)
pkg_check_modules(PIPEWIRE QUIET IMPORTED_TARGET libpipewire-0.3)
pkg_check_modules(SYSTEMD QUIET IMPORTED_TARGET libsystemd)
if(TAILREMOTE_ENABLE_X264)
  pkg_check_modules(X264 REQUIRED IMPORTED_TARGET x264)
endif()

set(TR_WL_GENERATED_HDRS "")
set(TR_WL_GENERATED_SRCS "")

function(tr_add_wayland_protocol XML_PATH NAME)
  set(_hdr "${CMAKE_CURRENT_BINARY_DIR}/${NAME}-client-protocol.h")
  set(_src "${CMAKE_CURRENT_BINARY_DIR}/${NAME}-protocol.c")
  add_custom_command(
    OUTPUT "${_hdr}"
    COMMAND ${WAYLAND_SCANNER} client-header "${XML_PATH}" "${_hdr}"
    DEPENDS "${XML_PATH}"
    COMMENT "Generating ${NAME}-client-protocol.h"
  )
  add_custom_command(
    OUTPUT "${_src}"
    COMMAND ${WAYLAND_SCANNER} private-code "${XML_PATH}" "${_src}"
    DEPENDS "${XML_PATH}"
    COMMENT "Generating ${NAME}-protocol.c"
  )
  list(APPEND TR_WL_GENERATED_HDRS "${_hdr}")
  list(APPEND TR_WL_GENERATED_SRCS "${_src}")
  set(TR_WL_GENERATED_HDRS "${TR_WL_GENERATED_HDRS}" PARENT_SCOPE)
  set(TR_WL_GENERATED_SRCS "${TR_WL_GENERATED_SRCS}" PARENT_SCOPE)
endfunction()

tr_add_wayland_protocol("${CMAKE_CURRENT_SOURCE_DIR}/protocols/wlr-screencopy-unstable-v1.xml" "wlr-screencopy-unstable-v1")
tr_add_wayland_protocol("${WAYLAND_PROTOCOLS_DIR}/unstable/linux-dmabuf/linux-dmabuf-unstable-v1.xml" "linux-dmabuf-unstable-v1")
tr_add_wayland_protocol("${CMAKE_CURRENT_SOURCE_DIR}/protocols/wlr-virtual-pointer-unstable-v1.xml" "wlr-virtual-pointer-unstable-v1")
tr_add_wayland_protocol("${CMAKE_CURRENT_SOURCE_DIR}/protocols/wlr-layer-shell-unstable-v1.xml" "wlr-layer-shell-unstable-v1")
tr_add_wayland_protocol("${CMAKE_CURRENT_SOURCE_DIR}/protocols/virtual-keyboard-unstable-v1.xml" "virtual-keyboard-unstable-v1")
tr_add_wayland_protocol("${WAYLAND_PROTOCOLS_DIR}/unstable/idle-inhibit/idle-inhibit-unstable-v1.xml" "idle-inhibit-unstable-v1")
tr_add_wayland_protocol("${WAYLAND_PROTOCOLS_DIR}/stable/xdg-shell/xdg-shell.xml" "xdg-shell")

set(TR_SHARED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../shared")

add_library(tailopus STATIC
  "${TR_SHARED_DIR}/TailOpus.c"
)
target_include_directories(tailopus PUBLIC
  "${TR_SHARED_DIR}"
)
target_compile_options(tailopus PRIVATE
  $<$<CONFIG:Release>:-Os>
  $<$<NOT:$<CONFIG:Release>>:-O2>
  -ffunction-sections -fdata-sections
  $<$<CONFIG:Release>:-fvisibility=hidden -fno-exceptions -fno-unwind-tables -fno-asynchronous-unwind-tables -fomit-frame-pointer -fno-ident -fmerge-all-constants>
  $<$<AND:$<CONFIG:Release>,$<C_COMPILER_ID:GNU>>:-flto=auto>
)

add_library(tailhttp STATIC
  src/tailhttp/tailhttp.c
  src/tailhttp/tailhttp_request.c
  src/tailhttp/tailhttp_response.c
)
target_include_directories(tailhttp
  PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/src"
  PRIVATE "${TR_SHARED_DIR}"
)
target_compile_definitions(tailhttp PRIVATE _GNU_SOURCE)
target_compile_options(tailhttp PRIVATE
  -Wall -Wextra -Werror
  $<$<C_COMPILER_ID:GNU>:-Wno-format-truncation>
  $<$<CONFIG:Release>:-Os -ffunction-sections -fdata-sections -fvisibility=hidden -fno-exceptions -fno-unwind-tables -fno-asynchronous-unwind-tables -fomit-frame-pointer -fno-ident -fmerge-all-constants>
  $<$<AND:$<CONFIG:Release>,$<C_COMPILER_ID:GNU>>:-flto=auto>
)
target_link_options(tailhttp INTERFACE
  $<$<AND:$<CONFIG:Release>,$<C_COMPILER_ID:GNU>>:-flto=auto>
)
target_link_libraries(tailhttp PRIVATE pthread)

set(TR_WOL_SOURCES
  src/wol/tr_wol.c
  src/wol/tr_wol_cache.c
  src/wol/tr_wol_relay.c
)

set(TR_LINUX_SOURCES
  src/tr_json.c
  src/tr_proc.c
  src/util/tr_proc_spawn.c
  src/util/tr_curl.c
  src/util/tr_hypr.c
  src/tr_settings.c
  src/tr_tailscale.c
  src/transfer/tr_transfer.c
  src/transfer/tr_transfer_clipboard.c
  ${TR_WOL_SOURCES}
  src/host/tr_host.c
  src/host/tr_host_http.c
  src/host/tr_tailscale_proxy_peer.c
  src/host/tr_host_status.c
  src/host/tr_host_media.c
  src/host/tr_host_offer.c
  src/host/tr_host_pairing.c
  src/host/tr_host_sessions.c
  src/host/tr_host_transfer.c
  src/host/tr_update.c
  src/capture/tr_capture_hypr.c
  src/capture/tr_capture_displays.c
  src/capture/tr_capture_outputs.c
  src/capture/tr_capture_wayland.c
  src/encoder/tr_encoder_nvenc.c
  src/encoder/tr_encoder_nvenc_probe.c
  src/encoder/tr_encoder_vaapi.c
  src/encoder/tr_vaapi_device.c
  src/encoder/tr_vaapi_upload.c
  src/encoder/tr_vaapi_bitstream.c
  src/encoder/tr_vaapi_buffers.c
  src/encoder/tr_encoder.c
  src/tr_input_wayland.c
  src/tr_input_keyboard.c
  src/input/tr_input_xkb.c
  src/input/tr_input_hypr.c
  src/tr_clipboard_wayland.c
  src/tr_wayland_dnd.c
  src/tr_wayland_dnd_protocol.c
  src/tr_drop_target_hypr.c
  src/tr_drop_target_geometry.c
  src/tr_audio_pipewire.c
  src/tr_omarchy.c
  src/panel/tr_panel_state.c
  src/panel/tr_panel_peers.c
  src/panel/tr_panel_runtime.c
  src/panel/tr_panel_layout.c
  src/panel/tr_panel_draw.c
  src/panel/tr_panel_render.c
  src/panel/tr_panel_actions.c
  src/panel/tr_panel_browser.c
  src/panel/tr_panel_peer_actions.c
  src/panel/tr_panel_events.c
  src/panel/tr_panel_wayland.c
  "${TR_SHARED_DIR}/MiniQr.c"
  "${TR_SHARED_DIR}/cc_pairing.c"
  "${TR_SHARED_DIR}/monocypher.c"
  "${TR_SHARED_DIR}/monocypher-ed25519.c"
  src/main.c
  ${TR_WL_GENERATED_SRCS}
  ${TR_WL_GENERATED_HDRS}
)

# Unmodified third-party code: GCC -O3 reports a read past 32 bytes that the length check above it rules out.
set_source_files_properties("${TR_SHARED_DIR}/monocypher-ed25519.c" PROPERTIES COMPILE_OPTIONS "-Wno-array-bounds")
add_executable(tailremote ${TR_LINUX_SOURCES})
target_include_directories(tailremote PRIVATE
  "${CMAKE_CURRENT_SOURCE_DIR}/include"
  "${CMAKE_CURRENT_SOURCE_DIR}/src"
  "${TR_SHARED_DIR}"
  "${CMAKE_CURRENT_BINARY_DIR}"
)
# The update command and package follow the distribution this is built on.
if(EXISTS /etc/os-release)
  file(STRINGS /etc/os-release os_release REGEX "^(ID|VERSION_ID)=")
  if(os_release MATCHES "(^|;)ID=ubuntu" AND os_release MATCHES "VERSION_ID=\"([0-9.]+)\"")
    add_compile_definitions(TR_UPDATE_UBUNTU="${CMAKE_MATCH_1}")
  endif()
endif()
if(NOT DEFINED TAILREMOTE_VERSION)
  set(TAILREMOTE_VERSION "3.5.0-beta.2")
endif()
target_compile_definitions(tailremote PRIVATE
  TAILREMOTE_VERSION="${TAILREMOTE_VERSION}"
  TAILREMOTE_HAS_VAAPI=1
  _GNU_SOURCE
)
target_compile_options(tailremote PRIVATE
  -Wall -Wextra -Werror
  $<$<C_COMPILER_ID:GNU>:-Wno-format-truncation>
  $<$<CONFIG:Release>:-Os -ffunction-sections -fdata-sections -fvisibility=hidden -fno-exceptions -fno-unwind-tables -fno-asynchronous-unwind-tables -fomit-frame-pointer -fno-ident -fmerge-all-constants>
  $<$<AND:$<CONFIG:Release>,$<C_COMPILER_ID:GNU>>:-flto=auto>
)
set_source_files_properties(${TR_WL_GENERATED_SRCS} PROPERTIES COMPILE_OPTIONS "-Wno-unused-parameter")

target_link_options(tailremote PRIVATE
  $<$<CONFIG:Release>:-Wl,--gc-sections -Wl,--as-needed -Wl,--build-id=none>
  $<$<AND:$<CONFIG:Release>,$<C_COMPILER_ID:GNU>>:-flto=auto>
)
target_link_libraries(tailremote PRIVATE
  tailrtc
  tailopus
  tailhttp
  PkgConfig::WAYLAND_CLIENT
  dl
  pthread
  m
)
if(PIPEWIRE_FOUND)
  target_compile_definitions(tailremote PRIVATE TAILREMOTE_HAS_PIPEWIRE=1)
  target_link_libraries(tailremote PRIVATE PkgConfig::PIPEWIRE)
endif()
if(PIPEWIRE_FOUND AND SYSTEMD_FOUND)
  target_sources(tailremote PRIVATE src/gnome/tr_gnome.c src/gnome/tr_gnome_clipboard.c)
  target_compile_definitions(tailremote PRIVATE TAILREMOTE_HAS_GNOME=1)
  target_link_libraries(tailremote PRIVATE PkgConfig::SYSTEMD)
else()
  message(STATUS "GNOME support needs libpipewire-0.3 and libsystemd, skipped")
endif()
if(TAILREMOTE_ENABLE_X264)
  target_sources(tailremote PRIVATE src/encoder/tr_encoder_x264.c)
  target_compile_definitions(tailremote PRIVATE TAILREMOTE_HAS_X264=1)
  target_link_libraries(tailremote PRIVATE PkgConfig::X264)
endif()

if(BUILD_TESTING)
  if(TAILREMOTE_TEST_MEDIA)
    pkg_check_modules(TEST_DECODER REQUIRED IMPORTED_TARGET libavcodec libavutil)
    add_executable(test_software_stream tests/test_software_stream.c src/encoder/tr_encoder_x264.c)
    target_compile_options(test_software_stream PRIVATE -Wall -Wextra -Werror)
    target_include_directories(test_software_stream PRIVATE include src ../tailrtc/tests)
    target_link_libraries(test_software_stream PRIVATE tailrtc_client PkgConfig::X264 PkgConfig::TEST_DECODER)
    add_test(NAME test_software_stream COMMAND test_software_stream)
    set_tests_properties(test_software_stream PROPERTIES TIMEOUT 30)
  endif()
  add_executable(test_cc_pairing "${TR_SHARED_DIR}/tests/test_cc_pairing.c" "${TR_SHARED_DIR}/cc_pairing.c"
    "${TR_SHARED_DIR}/monocypher.c" "${TR_SHARED_DIR}/monocypher-ed25519.c")
  target_include_directories(test_cc_pairing PRIVATE "${TR_SHARED_DIR}")
  target_compile_options(test_cc_pairing PRIVATE -Wall -Wextra -Werror)
  add_test(NAME test_cc_pairing COMMAND test_cc_pairing)

  add_executable(test_host_keyframe tests/test_host_keyframe.c src/tr_json.c)
  target_include_directories(test_host_keyframe PRIVATE include src "${TR_SHARED_DIR}" ../tailrtc/include)
  target_compile_definitions(test_host_keyframe PRIVATE _GNU_SOURCE)
  target_compile_options(test_host_keyframe PRIVATE -Wall -Wextra -Werror -Wno-unused-parameter $<$<C_COMPILER_ID:GNU>:-Wno-format-truncation>)
  target_link_libraries(test_host_keyframe PRIVATE pthread m)
  add_test(NAME test_host_keyframe COMMAND test_host_keyframe)

  add_executable(test_transfer_pacer tests/test_transfer_pacer.c)
  add_test(NAME test_transfer_pacer COMMAND test_transfer_pacer)

  add_executable(test_capture_fit tests/test_capture_fit.c)
  target_compile_definitions(test_capture_fit PRIVATE _GNU_SOURCE)
  target_compile_options(test_capture_fit PRIVATE -Wall -Wextra -Werror)
  add_test(NAME test_capture_fit COMMAND test_capture_fit)

  add_executable(test_input_keymap tests/test_input_keymap.c)
  target_include_directories(test_input_keymap PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
  )
  target_compile_options(test_input_keymap PRIVATE -Wall -Wextra -Werror)
  add_test(NAME test_input_keymap COMMAND test_input_keymap)

  add_executable(test_input_xkb
    tests/test_input_xkb.c
    src/input/tr_input_xkb.c
    src/input/tr_input_hypr.c
    src/util/tr_hypr.c
    src/tr_proc.c
    src/tr_json.c
  )
  target_include_directories(test_input_xkb PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
  )
  target_compile_definitions(test_input_xkb PRIVATE _GNU_SOURCE)
  target_compile_options(test_input_xkb PRIVATE
    -Wall -Wextra -Werror
    $<$<C_COMPILER_ID:GNU>:-Wno-format-truncation>
  )
  target_link_libraries(test_input_xkb PRIVATE dl)
  add_test(NAME test_input_xkb COMMAND test_input_xkb)

  add_executable(test_proc
    tests/test_proc.c
    src/tr_proc.c
    src/util/tr_proc_spawn.c
  )
  target_include_directories(test_proc PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
  )
  target_compile_definitions(test_proc PRIVATE _GNU_SOURCE)
  target_compile_options(test_proc PRIVATE -Wall -Wextra -Werror)
  add_test(NAME test_proc COMMAND test_proc)

  add_executable(test_vdisp_lifecycle
    tests/test_vdisp_lifecycle.c
    src/capture/tr_capture_displays.c
    src/capture/tr_capture_outputs.c
    src/util/tr_hypr.c
    src/tr_json.c
    src/tr_proc.c
    src/util/tr_proc_spawn.c
  )
  target_include_directories(test_vdisp_lifecycle PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
  )
  target_compile_definitions(test_vdisp_lifecycle PRIVATE _GNU_SOURCE)
  target_compile_options(test_vdisp_lifecycle PRIVATE
    -Wall -Wextra -Werror
    $<$<C_COMPILER_ID:GNU>:-Wno-format-truncation>
  )
  target_link_libraries(test_vdisp_lifecycle PRIVATE pthread m PkgConfig::WAYLAND_CLIENT)
  add_test(NAME test_vdisp_lifecycle COMMAND test_vdisp_lifecycle)

  # Opt-in: tests/test_gnome.sh runs it inside a private headless GNOME Shell.
  if(PIPEWIRE_FOUND AND SYSTEMD_FOUND)
    add_executable(test_gnome EXCLUDE_FROM_ALL tests/test_gnome.c src/gnome/tr_gnome.c src/gnome/tr_gnome_clipboard.c)
    target_include_directories(test_gnome PRIVATE include src)
    target_compile_definitions(test_gnome PRIVATE _GNU_SOURCE TAILREMOTE_HAS_GNOME=1)
    target_compile_options(test_gnome PRIVATE -Wall -Wextra -Werror)
    target_link_libraries(test_gnome PRIVATE PkgConfig::PIPEWIRE PkgConfig::SYSTEMD pthread m)
  endif()

  # Opt-in integration test. Its runner creates two private, headless Sway
  # outputs. Never connect to a developer's real desktop during ctest.
  add_executable(test_wayland_capture EXCLUDE_FROM_ALL
    tests/test_wayland_capture.c
    src/capture/tr_capture_hypr.c
    src/capture/tr_capture_displays.c
    src/capture/tr_capture_outputs.c
    src/capture/tr_capture_wayland.c
    src/util/tr_hypr.c
    src/tr_json.c
    src/tr_proc.c
    src/util/tr_proc_spawn.c
    ${TR_WL_GENERATED_SRCS}
    ${TR_WL_GENERATED_HDRS}
  )
  target_include_directories(test_wayland_capture PRIVATE include src "${CMAKE_CURRENT_BINARY_DIR}")
  target_compile_definitions(test_wayland_capture PRIVATE _GNU_SOURCE)
  target_compile_options(test_wayland_capture PRIVATE -Wall -Wextra -Werror
    $<$<C_COMPILER_ID:GNU>:-Wno-format-truncation>)
  target_link_libraries(test_wayland_capture PRIVATE PkgConfig::WAYLAND_CLIENT dl pthread m)
  if(TAILREMOTE_TEST_MEDIA)
    target_compile_definitions(test_wayland_capture PRIVATE TAILREMOTE_TEST_MEDIA=1)
    target_sources(test_wayland_capture PRIVATE src/encoder/tr_encoder_x264.c)
    target_link_libraries(test_wayland_capture PRIVATE PkgConfig::X264)
  endif()

  add_executable(test_update_check
    tests/test_update_check.c
    src/host/tr_update.c
    src/panel/tr_panel_layout.c
    src/tr_json.c
    src/tr_proc.c
    src/util/tr_proc_spawn.c
  )
  target_include_directories(test_update_check PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
    "${TR_SHARED_DIR}"
  )
  target_compile_definitions(test_update_check PRIVATE _GNU_SOURCE)
  target_compile_options(test_update_check PRIVATE
    -Wall -Wextra -Werror
    $<$<C_COMPILER_ID:GNU>:-Wno-format-truncation>
  )
  target_link_libraries(test_update_check PRIVATE pthread m)
  add_test(NAME test_update_check COMMAND test_update_check)

  add_executable(test_panel_browser
    tests/test_panel_browser.c
    src/panel/tr_panel_browser.c
  )
  target_include_directories(test_panel_browser PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
  )
  target_compile_definitions(test_panel_browser PRIVATE _GNU_SOURCE)
  target_compile_options(test_panel_browser PRIVATE -Wall -Wextra -Werror)
  add_test(NAME test_panel_browser COMMAND test_panel_browser)

  add_executable(test_wol
    tests/test_wol.c
    ${TR_WOL_SOURCES}
    src/util/tr_curl.c
    src/tr_settings.c
    src/tr_json.c
  )
  target_include_directories(test_wol PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
  )
  target_compile_definitions(test_wol PRIVATE _GNU_SOURCE)
  target_compile_options(test_wol PRIVATE
    -Wall -Wextra -Werror
    $<$<C_COMPILER_ID:GNU>:-Wno-format-truncation>
  )
  target_link_libraries(test_wol PRIVATE dl pthread)
  add_test(NAME test_wol COMMAND test_wol)

  add_executable(test_local_auth
    tests/test_local_auth.c
    src/tr_settings.c
    src/tr_json.c
    src/tailhttp/tailhttp_request.c
  )
  target_include_directories(test_local_auth PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
  )
  target_compile_definitions(test_local_auth PRIVATE _GNU_SOURCE)
  target_compile_options(test_local_auth PRIVATE
    -Wall -Wextra -Werror
    $<$<C_COMPILER_ID:GNU>:-Wno-format-truncation>
  )
  add_test(NAME test_local_auth COMMAND test_local_auth)

  add_executable(test_vaapi_hevc_geom
    tests/test_vaapi_hevc_geom.c
    src/encoder/tr_vaapi_buffers.c
    src/encoder/tr_vaapi_bitstream.c
  )
  target_include_directories(test_vaapi_hevc_geom PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
  )
  target_compile_definitions(test_vaapi_hevc_geom PRIVATE _GNU_SOURCE)
  target_compile_options(test_vaapi_hevc_geom PRIVATE -Wall -Wextra -Werror)
  add_test(NAME test_vaapi_hevc_geom COMMAND test_vaapi_hevc_geom)

  add_executable(tailhttp_test_host
    tests/tailhttp_test_host.c
    src/tr_json.c
  )
  target_include_directories(tailhttp_test_host PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
  )
  target_compile_definitions(tailhttp_test_host PRIVATE _GNU_SOURCE)
  target_compile_options(tailhttp_test_host PRIVATE
    -Wall -Wextra -Werror
    $<$<C_COMPILER_ID:GNU>:-Wno-format-truncation>
  )
  target_link_libraries(tailhttp_test_host PRIVATE
    tailhttp
    pthread
  )

  add_executable(test_tailhttp_guards
    tests/test_tailhttp_guards.c
    src/tr_json.c
  )
  target_include_directories(test_tailhttp_guards PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
    "${TR_SHARED_DIR}"
  )
  target_compile_definitions(test_tailhttp_guards PRIVATE _GNU_SOURCE)
  target_compile_options(test_tailhttp_guards PRIVATE
    -Wall -Wextra -Werror
    $<$<C_COMPILER_ID:GNU>:-Wno-format-truncation>
  )
  target_link_libraries(test_tailhttp_guards PRIVATE
    tailhttp
    pthread
  )
  add_test(NAME test_tailhttp_guards COMMAND test_tailhttp_guards)

  add_executable(test_tailscale_proxy_peer
    tests/test_tailscale_proxy_peer.c
    src/host/tr_tailscale_proxy_peer.c
  )
  target_include_directories(test_tailscale_proxy_peer PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
  )
  target_compile_definitions(test_tailscale_proxy_peer PRIVATE _GNU_SOURCE)
  target_compile_options(test_tailscale_proxy_peer PRIVATE -Wall -Wextra -Werror)
  add_test(NAME test_tailscale_proxy_peer COMMAND test_tailscale_proxy_peer)

  add_executable(test_tailscale
    tests/test_tailscale.c
    src/tr_tailscale.c
    src/tr_json.c
    src/tr_proc.c
    src/util/tr_proc_spawn.c
  )
  target_include_directories(test_tailscale PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
  )
  target_compile_definitions(test_tailscale PRIVATE _GNU_SOURCE TR_TAILSCALE_TEST_HOOKS=1)
  target_compile_options(test_tailscale PRIVATE
    -Wall -Wextra -Werror
    $<$<C_COMPILER_ID:GNU>:-Wno-format-truncation>
  )
  add_test(NAME test_tailscale COMMAND test_tailscale)

  add_executable(test_serve_error_log
    tests/test_serve_error_log.c
  )
  target_include_directories(test_serve_error_log PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
  )
  target_compile_definitions(test_serve_error_log PRIVATE _GNU_SOURCE)
  target_compile_options(test_serve_error_log PRIVATE -Wall -Wextra -Werror)
  add_test(NAME test_serve_error_log COMMAND test_serve_error_log)

  add_executable(test_transfer_sanitize
    tests/test_transfer_sanitize.c
    src/transfer/tr_transfer.c
  )
  target_include_directories(test_transfer_sanitize PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
  )
  target_compile_definitions(test_transfer_sanitize PRIVATE _GNU_SOURCE)
  target_compile_options(test_transfer_sanitize PRIVATE
    -Wall -Wextra -Werror
    $<$<C_COMPILER_ID:GNU>:-Wno-format-truncation>
  )
  target_link_libraries(test_transfer_sanitize PRIVATE tailhttp pthread)
  add_test(NAME test_transfer_sanitize COMMAND test_transfer_sanitize)

  find_package(Python3 COMPONENTS Interpreter QUIET)
  if(Python3_Interpreter_FOUND)
    add_test(
      NAME test_tailhttp_contract
      COMMAND ${Python3_EXECUTABLE}
        "${CMAKE_CURRENT_SOURCE_DIR}/../tests/linux/test_tailhttp_contract.py"
        --host $<TARGET_FILE:tailhttp_test_host>
    )
  endif()
endif()
