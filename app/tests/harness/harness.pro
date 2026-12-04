# Drives the real QML offscreen against the fake banterd and saves
# screenshots of made-up conversations. Built and run by bin/harness.
QT += core gui qml quick quickcontrols2 dbus sql testlib
CONFIG += c++17
TARGET = banter_harness
TEMPLATE = app
INCLUDEPATH += ../../src
DEFINES += BANTER_VERSION=\\\"0.1.0\\\" BANTER_SOURCE=\\\"$$clean_path($$PWD/../..)\\\"

HEADERS += $$files(../../src/*.h)
SOURCES += harness.cpp $$files(../../src/*.cpp)
SOURCES -= ../../src/main.cpp
RESOURCES += ../../src/resources.qrc
