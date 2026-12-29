# SPDX-License-Identifier: GPL-3.0-or-later
# Game mode: daemon-spawned screen capture helper. Asks KWin for a
# downscaled PipeWire feed of the whole workspace and publishes it as a
# frame file (frame protocol v1) for kwe-led-worker. Plain C: libwayland
# and libpipewire only, no Qt.
enable_language(C)

find_package(PkgConfig REQUIRED)
pkg_check_modules(KWE_CAPTURE REQUIRED IMPORTED_TARGET libpipewire-0.3 wayland-client)
pkg_get_variable(KWE_WAYLAND_PROTOCOLS_DIR wayland-protocols pkgdatadir)
find_program(KWE_WAYLAND_SCANNER wayland-scanner REQUIRED)

set(_xdg_output "${KWE_WAYLAND_PROTOCOLS_DIR}/unstable/xdg-output/xdg-output-unstable-v1.xml")
set(_screencast "${CMAKE_CURRENT_SOURCE_DIR}/protocols/zkde-screencast-unstable-v1.xml")
if(NOT EXISTS "${_xdg_output}")
    message(FATAL_ERROR "wayland-protocols not found (xdg-output-unstable-v1.xml)")
endif()

set(_generated "")
foreach(_pair "xdg-output;${_xdg_output}" "zkde-screencast;${_screencast}")
    list(GET _pair 0 _name)
    list(GET _pair 1 _xml)
    add_custom_command(
        OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/${_name}-client.h"
        COMMAND "${KWE_WAYLAND_SCANNER}" client-header "${_xml}" "${CMAKE_CURRENT_BINARY_DIR}/${_name}-client.h"
        DEPENDS "${_xml}" VERBATIM
    )
    add_custom_command(
        OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/${_name}-protocol.c"
        COMMAND "${KWE_WAYLAND_SCANNER}" private-code "${_xml}" "${CMAKE_CURRENT_BINARY_DIR}/${_name}-protocol.c"
        DEPENDS "${_xml}" VERBATIM
    )
    list(APPEND _generated
        "${CMAKE_CURRENT_BINARY_DIR}/${_name}-client.h"
        "${CMAKE_CURRENT_BINARY_DIR}/${_name}-protocol.c"
    )
endforeach()

add_executable(kwe-capture-worker src/main.c ${_generated})
set_target_properties(kwe-capture-worker PROPERTIES
    AUTOMOC OFF
    C_STANDARD 11
    C_EXTENSIONS ON
)
target_include_directories(kwe-capture-worker PRIVATE "${CMAKE_CURRENT_BINARY_DIR}")
target_link_libraries(kwe-capture-worker PRIVATE PkgConfig::KWE_CAPTURE)

install(TARGETS kwe-capture-worker RUNTIME DESTINATION bin)
