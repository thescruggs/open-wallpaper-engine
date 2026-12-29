# SPDX-License-Identifier: GPL-3.0-or-later
find_package(PkgConfig REQUIRED)
pkg_check_modules(QRENCODE REQUIRED IMPORTED_TARGET libqrencode)

qt_add_executable(kwe-manager
    src/main.cpp
    src/catalogmodel.cpp
    src/catalogmodel.h
    src/daemonactivator.cpp
    src/daemonactivator.h
    src/videopreview.cpp
    src/videopreview.h
    src/rendererstatus.cpp
    src/rendererstatus.h
    src/webpreview.cpp
    src/webpreview.h
    src/playlistcontroller.cpp
    src/playlistcontroller.h
    src/playlistclient.cpp
    src/playlistclient.h
    src/issuereporter.cpp
    src/issuereporter.h
    src/rendererdefaults.cpp
    src/rendererdefaults.h
    src/settingsclient.cpp
    src/settingsclient.h
    src/ledsyncclient.cpp
    src/ledsyncclient.h
)

# WallpaperSelection is a pragma Singleton; the generated qmldir must
# register it as such, otherwise QML resolves the type object instead of the
# instance and every WallpaperSelection.* read is undefined. The property
# must be set before qt_add_qml_module, which reads it at call time.
set_source_files_properties(qml/WallpaperSelection.qml PROPERTIES
    QT_QML_SINGLETON_TYPE TRUE
)

qt_add_qml_module(kwe-manager
    URI org.kde.kwe
    VERSION 1.0
    NO_IMPORT_SCAN
    # These five clients carry QML_ELEMENT + QML_UNCREATABLE: the instances
    # are built in C++ and exposed as context properties, while the
    # registered type is what makes their Q_ENUM State values reachable as
    # CatalogClient.Ready / PackageInstaller.Installed /
    # PermissionsClient.Ready / ApplyClient.Applied (instance-based enum
    # access is gone on Qt 6.11). QML_UNCREATABLE alone registers NOTHING —
    # qmltyperegistrar skips a class that never declares itself an element,
    # and every type-based enum read then throws a ReferenceError at
    # runtime. scripts/check.sh asserts the generated qmltypes is not the
    # empty `Module {}` so this cannot regress silently again.
    SOURCES
        src/applyclient.cpp
        src/applyclient.h
        src/catalogclient.cpp
        src/catalogclient.h
        src/daemonactivator.cpp
        src/daemonactivator.h
        src/packageinstaller.cpp
        src/packageinstaller.h
        src/permissionsclient.cpp
        src/permissionsclient.h
        # Workshop browsing: the daemon client (AuthState enum), the Browse
        # list model (State enum) and the sign-in QR item.
        src/workshopclient.cpp
        src/workshopclient.h
        src/remotecatalogmodel.cpp
        src/remotecatalogmodel.h
        src/qrcodeitem.cpp
        src/qrcodeitem.h
    QML_FILES
        qml/Main.qml
        qml/GalleryPage.qml
        qml/PlaylistPanel.qml
        qml/PlaylistsPage.qml
        qml/SettingsPage.qml
        qml/LedSyncSection.qml
        qml/LightingPage.qml
        qml/PlacementItem.qml
        qml/SteamSignInCard.qml
        qml/RemoteItemCard.qml
        qml/WorkshopBrowsePage.qml
        qml/WallpaperCard.qml
        qml/MediaCard.qml
        qml/CardGrid.qml
        qml/SecondaryLabel.qml
        qml/IconButton.qml
        qml/WallpaperDetail.qml
        qml/UnsubscribeDialog.qml
        qml/WallpaperSelection.qml
)

# Plural forms. Qt needs a catalogue even for English to turn
# qsTr("%n wallpaper(s)", "", n) into "1 wallpaper" / "2 wallpapers";
# i18n/kwe-manager_en.ts carries only those strings (lupdate -pluralonly).
# Other languages add i18n/kwe-manager_<locale>.ts here; main.cpp loads them
# from the :/i18n resource.
find_package(Qt6 REQUIRED COMPONENTS LinguistTools)
qt_add_translations(kwe-manager
    TS_FILES i18n/kwe-manager_en.ts
    RESOURCE_PREFIX "/i18n"
    LUPDATE_OPTIONS -pluralonly -locations none
)

# The generated kwe-manager_qmltyperegistrations.cpp includes each registered
# class's header as <applyclient.h>, so src/ must be on the include path.
target_include_directories(kwe-manager PRIVATE src)

# F4: IssueReporter's package-version fallback when `pacman -Q
# kde-wallpaper-engine` is unavailable.
target_compile_definitions(kwe-manager PRIVATE KWE_APP_VERSION="${PROJECT_VERSION}")

target_link_libraries(kwe-manager PRIVATE
    KF6Kirigami
    Qt6::Core
    Qt6::Gui
    Qt6::Network
    Qt6::Qml
    Qt6::Quick
    Qt6::QuickControls2
    PkgConfig::QRENCODE
)

install(TARGETS kwe-manager RUNTIME DESTINATION bin)

if(BUILD_TESTING)
    add_subdirectory(tests)
endif()
