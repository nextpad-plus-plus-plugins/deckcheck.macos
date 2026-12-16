cmake_minimum_required(VERSION 3.20)
# Version tracks the upstream deckcheck release the plugin is built against.
project(deckcheck VERSION 0.2.0 LANGUAGES CXX OBJCXX)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64")

set(NPP_MACOS_DIR "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos")
set(SCINTILLA_INCLUDE "${NPP_MACOS_DIR}/scintilla/include")
set(NPP_PLUGIN_INCLUDE "${NPP_MACOS_DIR}/src")

add_library(deckcheck SHARED
    src/Plugin.mm
    src/Panel.mm
    src/EngineRun.mm
    src/DeckcheckCore.mm
)
target_include_directories(deckcheck PRIVATE
    ${NPP_PLUGIN_INCLUDE}
    ${SCINTILLA_INCLUDE}
    src)
target_compile_definitions(deckcheck PRIVATE DECKCHECK_VERSION="${PROJECT_VERSION}")
target_link_libraries(deckcheck PRIVATE "-framework Cocoa")
target_compile_options(deckcheck PRIVATE $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
set_target_properties(deckcheck PROPERTIES PREFIX "" SUFFIX ".dylib")
# Stamp version into the dylib Mach-O current_version (Plugins Admin reads it).
target_link_options(deckcheck PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")
set(PLUGIN_INSTALL_DIR "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/deckcheck")
install(TARGETS deckcheck DESTINATION "${PLUGIN_INSTALL_DIR}")

# Core logic tests (host-arch only, not part of the plugin).
add_executable(core_test EXCLUDE_FROM_ALL
    test/core_test.mm
    src/DeckcheckCore.mm)
target_include_directories(core_test PRIVATE src)
target_compile_options(core_test PRIVATE -fobjc-arc)
target_link_libraries(core_test PRIVATE "-framework Foundation")
