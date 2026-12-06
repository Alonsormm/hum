cmake_minimum_required(VERSION 3.25)
project(HumGainAUv3 VERSION 0.1.0 LANGUAGES C CXX OBJC OBJCXX)

if(NOT APPLE OR NOT CMAKE_GENERATOR STREQUAL "Xcode")
    message(FATAL_ERROR "The macOS AUv3 experiment requires the Xcode generator.")
endif()

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CLAP_WRAPPER_COPY_AFTER_BUILD OFF)
set(CLAP_WRAPPER_BUILD_TESTS OFF)
add_subdirectory("${CLAP_WRAPPER_DIR}" clap-wrapper EXCLUDE_FROM_ALL)

set(bundle_id org.humexperiment.HumGainAUv3)
add_executable(gain_extension)
# The wrapper's Xcode pre-build phase stages the CLAP relative to this path.
set_target_properties(gain_extension PROPERTIES
    LIBRARY_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/Release")
target_add_auv3_wrapper(
    TARGET gain_extension
    OUTPUT_NAME HumGain
    BUNDLE_IDENTIFIER "${bundle_id}.AUv3"
    BUNDLE_VERSION "${PROJECT_VERSION}"
    MANUFACTURER_NAME "Hum experiment"
    MANUFACTURER_CODE Hume
    SUBTYPE_CODE HgA3
    INSTRUMENT_TYPE aufx
    MACOS_EMBEDDED_CLAP_LOCATION "${HUM_CLAP_BUNDLE}")

add_executable(gain_app)
target_add_auv3_standalone_wrapper(
    TARGET gain_app
    OUTPUT_NAME HumGainAUv3
    BUNDLE_IDENTIFIER "${bundle_id}"
    BUNDLE_VERSION "${PROJECT_VERSION}"
    AUV3_TARGET gain_extension
    AU_TYPE aufx
    AU_SUBTYPE HgA3
    AU_MANUFACTURER Hume)
