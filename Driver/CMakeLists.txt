# libASPL の examples/SinewaveDevice を写したもの。署名は scripts/build-driver.sh が行う。
cmake_minimum_required(VERSION 3.12.0)
project(SilentCatDriver CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(CMAKE_OSX_ARCHITECTURES arm64)

set(DRIVER_NAME "SilentCat")
set(DRIVER_VERSION "0.1.0")
set(DRIVER_IDENTIFIER "app.silentcat.driver")
set(DRIVER_UID "4520FA8C-EEF7-4AA4-AB9D-C26864660191") # ファクトリーの UUID（固定）
set(DRIVER_ENTRYPOINT "SilentCatDriverEntry")

# scripts/build-driver.sh が取得して版を照合した libASPL
get_filename_component(LIBASPL_SOURCE_DIR ${CMAKE_CURRENT_SOURCE_DIR}/../vendor/libaspl ABSOLUTE)

include(ExternalProject)
ExternalProject_Add(SilentCat_libASPL
  SOURCE_DIR ${LIBASPL_SOURCE_DIR}
  BINARY_DIR ${CMAKE_CURRENT_BINARY_DIR}/libASPL-build
  INSTALL_DIR ${CMAKE_CURRENT_BINARY_DIR}/libASPL-prefix
  CMAKE_ARGS -DCMAKE_INSTALL_PREFIX=<INSTALL_DIR> -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64
  LOG_CONFIGURE YES
  LOG_BUILD YES
  LOG_INSTALL YES
  )

# MODULE = Mach-O の loadable bundle。下の設定で SilentCat.driver/Contents/{Info.plist,MacOS/SilentCat} になる
add_library(${DRIVER_NAME} MODULE "Driver.cpp")
add_dependencies(${DRIVER_NAME} SilentCat_libASPL)
target_include_directories(${DRIVER_NAME} PRIVATE ${CMAKE_CURRENT_BINARY_DIR}/libASPL-prefix/include)
find_library(LIB_CoreFoundation CoreFoundation REQUIRED)
target_link_libraries(${DRIVER_NAME} PRIVATE
  ${CMAKE_CURRENT_BINARY_DIR}/libASPL-prefix/lib/libASPL.a
  ${LIB_CoreFoundation}
  )
set_target_properties(${DRIVER_NAME} PROPERTIES
  OUTPUT_NAME "${DRIVER_NAME}"
  BUNDLE true
  BUNDLE_EXTENSION "driver"
  PREFIX ""
  SUFFIX ""
  MACOSX_BUNDLE ON
  MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/Info.plist.in"
  MACOSX_BUNDLE_BUNDLE_NAME "${DRIVER_NAME}"
  MACOSX_BUNDLE_BUNDLE_VERSION "${DRIVER_VERSION}"
  MACOSX_BUNDLE_GUI_IDENTIFIER "${DRIVER_IDENTIFIER}"
  MACOSX_BUNDLE_SHORT_VERSION_STRING "${DRIVER_VERSION}"
  )
