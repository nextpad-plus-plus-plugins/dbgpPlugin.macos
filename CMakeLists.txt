cmake_minimum_required(VERSION 3.20)
project(dbgpPlugin VERSION 1.0.0 LANGUAGES CXX OBJCXX)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64")

set(NPP_MACOS_DIR "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos")
set(SCINTILLA_INCLUDE "${NPP_MACOS_DIR}/scintilla/include")
set(NPP_PLUGIN_INCLUDE "${NPP_MACOS_DIR}/src")

add_library(dbgpPlugin SHARED
    src/PluginEntry.mm
    src/DbgpTypes.mm
    src/PathMapper.mm
    src/DbgpSession.mm
    src/DbgpListener.mm
    src/DebugPanel.mm
    src/DbgDialogs.mm
)
target_include_directories(dbgpPlugin PRIVATE
    ${NPP_PLUGIN_INCLUDE}
    ${SCINTILLA_INCLUDE}
    src)
target_link_libraries(dbgpPlugin PRIVATE "-framework Cocoa")
target_compile_options(dbgpPlugin PRIVATE $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
set_target_properties(dbgpPlugin PROPERTIES PREFIX "" SUFFIX ".dylib")
# Stamp version into the dylib Mach-O current_version (Plugins Admin reads it).
target_link_options(dbgpPlugin PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")
set(PLUGIN_INSTALL_DIR "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/dbgpPlugin")
install(TARGETS dbgpPlugin DESTINATION "${PLUGIN_INSTALL_DIR}")
# Toolbar icon pair — NPPN_TBMODIFICATION passes "toolbar.png"; the host loads
# it (and toolbar_dark.png in dark mode) from the plugin's install folder.
install(FILES "${CMAKE_SOURCE_DIR}/assets/toolbar.png"
              "${CMAKE_SOURCE_DIR}/assets/toolbar_dark.png"
        DESTINATION "${PLUGIN_INSTALL_DIR}")

# Offline protocol tests (host-arch only, not part of the plugin).
add_executable(dbgp_test EXCLUDE_FROM_ALL
    test/dbgp_test.mm
    test/MockEngine.mm
    src/DbgpTypes.mm
    src/PathMapper.mm
    src/DbgpSession.mm
    src/DbgpListener.mm)
target_include_directories(dbgp_test PRIVATE src)
target_link_libraries(dbgp_test PRIVATE "-framework Foundation")
target_compile_options(dbgp_test PRIVATE -fobjc-arc)
set_target_properties(dbgp_test PROPERTIES OSX_ARCHITECTURES "")
