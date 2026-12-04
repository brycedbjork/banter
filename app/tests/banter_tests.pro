QT += core gui qml quick quickcontrols2 testlib dbus sql
CONFIG += c++17 testcase
TARGET = banter_tests
TEMPLATE = app

INCLUDEPATH += ../src
DEFINES += BANTER_VERSION=\\\"0.1.0\\\" BANTER_SOURCE=\\\"$$clean_path($$PWD/..)\\\"

HEADERS += $$files(../src/*.h)
SOURCES += banter_tests.cpp $$files(../src/*.cpp)
SOURCES -= ../src/main.cpp
RESOURCES += ../src/resources.qrc
