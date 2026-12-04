QT += core gui qml quick quickcontrols2 dbus sql

CONFIG += c++17 release
TARGET = banter
TEMPLATE = app
VERSION = 0.1.0
DEFINES += BANTER_VERSION=\\\"$$VERSION\\\"

HEADERS += \
    src/appcontroller.h \
    src/backend.h \
    src/cache.h \
    src/config.h \
    src/connection.h \
    src/notifier.h \
    src/portalpicker.h \
    src/rowsmodel.h \
    src/store.h \
    src/theme.h \
    src/translator.h

SOURCES += \
    src/main.cpp \
    src/appcontroller.cpp \
    src/backend.cpp \
    src/cache.cpp \
    src/config.cpp \
    src/connection.cpp \
    src/notifier.cpp \
    src/portalpicker.cpp \
    src/rowsmodel.cpp \
    src/store.cpp \
    src/theme.cpp \
    src/translator.cpp

RESOURCES += src/resources.qrc
