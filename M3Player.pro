QT       += core gui multimedia multimediawidgets widgets pdf pdfwidgets concurrent
greaterThan(QT_MAJOR_VERSION, 4): QT += widgets
CONFIG += c++17
isEmpty(VCPKG_ROOT): VCPKG_ROOT = C:/vcpkg
RC_ICONS = icons/convertico-ex_curve.ico

win32 {
    INCLUDEPATH += $$VCPKG_ROOT/installed/x64-windows/include
    LIBS += -L$$VCPKG_ROOT/installed/x64-windows/lib
    LIBS += -ltag

    VCPKG_BIN = $$VCPKG_ROOT/installed/x64-windows/bin

    DESTDIR_WIN = $$shell_path($$OUT_PWD)
    copytagdll.commands = \
        copy /Y $$shell_path($$VCPKG_BIN/tag.dll) $$DESTDIR_WIN
    first.depends = $(first) copytagdll
    export(first.depends)
    export(copytagdll.commands)
    QMAKE_EXTRA_TARGETS += first copytagdll
}

unix:!android {
    CONFIG += link_pkgconfig
    PKGCONFIG += taglib
    INCLUDEPATH += $$system(pkg-config --variable=includedir taglib)
}

DEFINES += QT_DISABLE_DEPRECATED_BEFORE=0x060000
QMAKE_PROJECT_DEPTH = 0
INCLUDEPATH += vendor/miniz

SOURCES += \
    main.cpp \
    mainwindow.cpp \
    mediatypes.cpp \
    vendor/miniz/miniz.c \
    vendor/miniz/miniz_tdef.c \
    vendor/miniz/miniz_tinfl.c \
    vendor/miniz/miniz_zip.c

HEADERS += \
    mainwindow.h \
    mediatypes.h

FORMS += \
    mainwindow.ui

qnx: target.path = /tmp/$${TARGET}/bin
else: unix:!android: target.path = /opt/$${TARGET}/bin
!isEmpty(target.path): INSTALLS += target

RESOURCES += \
    resources.qrc

DISTFILES +=
