cmake_minimum_required(VERSION 3.21)
project(banter VERSION 0.1.0 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTORCC ON)
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()

find_package(Qt6 REQUIRED COMPONENTS Core Gui Network Qml Quick QuickControls2 DBus Sql Multimedia Test)

# Everything but main.cpp, shared by the app, the tests and the screenshot
# harness, so each source compiles once and a new file in src/ needs no line here.
file(GLOB banter_sources CONFIGURE_DEPENDS src/*.cpp src/*.h)
list(REMOVE_ITEM banter_sources ${CMAKE_SOURCE_DIR}/src/main.cpp)
add_library(banter_core STATIC ${banter_sources})
target_include_directories(banter_core PUBLIC src)
target_link_libraries(banter_core PUBLIC
  Qt6::Core Qt6::Gui Qt6::Network Qt6::Qml Qt6::Quick Qt6::QuickControls2 Qt6::DBus Qt6::Sql Qt6::Multimedia)
target_compile_options(banter_core PUBLIC -Wall -Wextra)
target_compile_definitions(banter_core PUBLIC BANTER_VERSION="${PROJECT_VERSION}")

add_executable(banter src/main.cpp src/resources.qrc)
target_link_libraries(banter PRIVATE banter_core)

# The tests load the real Main.qml, so they carry the resources too, and run
# the fake banterd from this checkout.
enable_testing()
add_executable(banter_tests tests/banter_tests.cpp src/resources.qrc)
target_link_libraries(banter_tests PRIVATE banter_core Qt6::Test)
target_compile_definitions(banter_tests PRIVATE BANTER_SOURCE="${CMAKE_SOURCE_DIR}")
add_test(NAME banter_tests COMMAND banter_tests)
set_tests_properties(banter_tests PROPERTIES ENVIRONMENT QT_QPA_PLATFORM=offscreen)

# bin/harness runs it: every screen, offscreen, against the fake banterd, for
# the README's screenshots. Not a test: it only draws.
add_executable(banter_harness tests/harness/harness.cpp src/resources.qrc)
target_link_libraries(banter_harness PRIVATE banter_core Qt6::Test)
target_compile_definitions(banter_harness PRIVATE BANTER_SOURCE="${CMAKE_SOURCE_DIR}")

# `cmake --install build --prefix ~/.local` puts the app in the launcher
# before it is packaged; a package installs the same files under /usr.
include(GNUInstallDirs)
install(TARGETS banter RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR})
install(FILES share/banter.desktop DESTINATION ${CMAKE_INSTALL_DATADIR}/applications)
install(FILES share/banter.svg DESTINATION ${CMAKE_INSTALL_DATADIR}/icons/hicolor/scalable/apps)
install(FILES ../LICENSE DESTINATION ${CMAKE_INSTALL_DATADIR}/licenses/banter)
