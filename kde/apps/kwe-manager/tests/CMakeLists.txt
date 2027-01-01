# SPDX-License-Identifier: GPL-3.0-or-later
qt_add_executable(kwe-package-installer-test
    packageinstallertest.cpp
    ../src/packageinstaller.cpp
    ../src/packageinstaller.h
)
target_link_libraries(kwe-package-installer-test PRIVATE Qt6::Core Qt6::Qml Qt6::Test)
add_test(NAME kwe-package-installer-test COMMAND kwe-package-installer-test)

qt_add_executable(kwe-daemon-activator-test
    daemonactivatortest.cpp
    ../src/daemonactivator.cpp
    ../src/daemonactivator.h
)
target_link_libraries(kwe-daemon-activator-test PRIVATE Qt6::Core Qt6::Qml Qt6::Network Qt6::Test)
add_test(NAME kwe-daemon-activator-test COMMAND kwe-daemon-activator-test)

qt_add_executable(kwe-playlist-controller-test
    playlistcontrollertest.cpp
    ../src/playlistcontroller.cpp
    ../src/playlistcontroller.h
    ../src/playlistclient.cpp
    ../src/playlistclient.h
)
target_link_libraries(kwe-playlist-controller-test PRIVATE Qt6::Core Qt6::Network Qt6::Test)
add_test(NAME kwe-playlist-controller-test COMMAND kwe-playlist-controller-test)

qt_add_executable(kwe-settings-client-test
    settingsclienttest.cpp
    stubsettingsdaemon.h
    ../src/settingsclient.cpp
    ../src/settingsclient.h
)
target_link_libraries(kwe-settings-client-test PRIVATE Qt6::Core Qt6::Network Qt6::Test)
add_test(NAME kwe-settings-client-test COMMAND kwe-settings-client-test)

# OpenRGB L4: led.status / led.reprobe / settings.set {led} against a fake
# daemon socket (fakeleddaemon.h, shared with the Lighting page test).
qt_add_executable(kwe-led-sync-client-test
    ledsyncclienttest.cpp
    fakeleddaemon.h
    ../src/ledsyncclient.cpp
    ../src/ledsyncclient.h
)
target_link_libraries(kwe-led-sync-client-test PRIVATE Qt6::Core Qt6::Network Qt6::Test)
add_test(NAME kwe-led-sync-client-test COMMAND kwe-led-sync-client-test)

qt_add_executable(kwe-renderer-defaults-test
    rendererdefaultstest.cpp
    stubsettingsdaemon.h
    ../src/rendererdefaults.cpp
    ../src/rendererdefaults.h
    ../src/settingsclient.cpp
    ../src/settingsclient.h
)
target_link_libraries(kwe-renderer-defaults-test PRIVATE Qt6::Core Qt6::Network Qt6::Test)
add_test(NAME kwe-renderer-defaults-test COMMAND kwe-renderer-defaults-test)

qt_add_executable(kwe-permissions-client-test
    permissionsclienttest.cpp
    ../src/permissionsclient.cpp
    ../src/permissionsclient.h
)
target_link_libraries(kwe-permissions-client-test PRIVATE Qt6::Core Qt6::Network Qt6::Qml Qt6::Test)
add_test(NAME kwe-permissions-client-test COMMAND kwe-permissions-client-test)

qt_add_executable(kwe-apply-client-test
    applyclienttest.cpp
    ../src/applyclient.cpp
    ../src/applyclient.h
)
target_link_libraries(kwe-apply-client-test PRIVATE Qt6::Core Qt6::Network Qt6::Qml Qt6::Test)
add_test(NAME kwe-apply-client-test COMMAND kwe-apply-client-test)

qt_add_executable(kwe-renderer-status-test
    rendererstatustest.cpp
    ../src/rendererstatus.cpp
    ../src/rendererstatus.h
)
target_link_libraries(kwe-renderer-status-test PRIVATE Qt6::Core Qt6::Network Qt6::Test)
add_test(NAME kwe-renderer-status-test COMMAND kwe-renderer-status-test)

qt_add_executable(kwe-web-preview-test
    webpreviewtest.cpp
    ../src/webpreview.cpp
    ../src/webpreview.h
    ../src/permissionsclient.cpp
    ../src/permissionsclient.h
)
target_link_libraries(kwe-web-preview-test PRIVATE Qt6::Core Qt6::Network Qt6::Qml Qt6::Test)
add_test(NAME kwe-web-preview-test COMMAND kwe-web-preview-test)

qt_add_executable(kwe-issue-reporter-test
    issuereportertest.cpp
    ../src/issuereporter.cpp
    ../src/issuereporter.h
)
target_link_libraries(kwe-issue-reporter-test PRIVATE Qt6::Core Qt6::Gui Qt6::Test)
add_test(NAME kwe-issue-reporter-test COMMAND kwe-issue-reporter-test)

# Workshop browsing: the daemon client and its sign-in state machine, the
# Browse list model, and the sign-in QR matrix, against a fake QLocalServer.
qt_add_executable(kwe-workshop-client-test
    workshopclienttest.cpp
    fakeworkshopdaemon.h
    ../src/workshopclient.cpp
    ../src/workshopclient.h
)
target_link_libraries(kwe-workshop-client-test PRIVATE Qt6::Core Qt6::Gui Qt6::Network Qt6::Qml Qt6::Test)
add_test(NAME kwe-workshop-client-test COMMAND kwe-workshop-client-test)

qt_add_executable(kwe-remote-catalog-model-test
    remotecatalogmodeltest.cpp
    fakeworkshopdaemon.h
    ../src/remotecatalogmodel.cpp
    ../src/remotecatalogmodel.h
    ../src/workshopclient.cpp
    ../src/workshopclient.h
    ../src/catalogmodel.cpp
    ../src/catalogmodel.h
)
target_link_libraries(kwe-remote-catalog-model-test PRIVATE Qt6::Core Qt6::Gui Qt6::Network Qt6::Qml Qt6::Test)
add_test(NAME kwe-remote-catalog-model-test COMMAND kwe-remote-catalog-model-test)

qt_add_executable(kwe-qr-code-item-test
    qrcodeitemtest.cpp
    ../src/qrcodeitem.cpp
    ../src/qrcodeitem.h
)
target_link_libraries(kwe-qr-code-item-test PRIVATE Qt6::Core Qt6::Gui Qt6::Quick Qt6::Qml Qt6::Test PkgConfig::QRENCODE)
add_test(NAME kwe-qr-code-item-test COMMAND kwe-qr-code-item-test)

qt_add_executable(kwe-wallpaper-filter-model-test
    wallpaperfiltermodeltest.cpp
    ../src/catalogmodel.cpp
    ../src/catalogmodel.h
)
target_link_libraries(kwe-wallpaper-filter-model-test PRIVATE Qt6::Core Qt6::Gui Qt6::Test)
add_test(NAME kwe-wallpaper-filter-model-test COMMAND kwe-wallpaper-filter-model-test)

# Review fixes C2 (R9): offscreen QML check that the unsubscribe confirmation
# emits accepted() once per click and rejected() once on Cancel / Escape.
# Qt 6's qmltestrunner (a bare `qmltestrunner` on PATH may be Qt 5's).
find_program(KWE_QMLTESTRUNNER
    NAMES qmltestrunner6 qmltestrunner
    PATHS "${QT6_INSTALL_PREFIX}/${QT6_INSTALL_BINS}" /usr/lib/qt6/bin
    NO_DEFAULT_PATH)
if(KWE_QMLTESTRUNNER)
    add_test(NAME kwe-unsubscribe-dialog-qmltest
        COMMAND "${KWE_QMLTESTRUNNER}" -platform offscreen
            -input "${CMAKE_CURRENT_SOURCE_DIR}/qml/tst_unsubscribedialog.qml")
    # Browse page keyboard and confirmation flow, against the stand-in
    # org.kde.kwe module in qml/browsestubs.
    add_test(NAME kwe-workshop-browse-qmltest
        COMMAND "${KWE_QMLTESTRUNNER}" -platform offscreen
            -import "${CMAKE_CURRENT_SOURCE_DIR}/qml/browsestubs"
            -input "${CMAKE_CURRENT_SOURCE_DIR}/qml/tst_workshopbrowse.qml")
    # The wallpaper details view with stubbed clients (qml/stubs stands in for
    # the C++ types whose enums it reads).
    add_test(NAME kwe-wallpaper-detail-qmltest
        COMMAND "${KWE_QMLTESTRUNNER}" -platform offscreen
            -import "${CMAKE_CURRENT_SOURCE_DIR}/qml/stubs"
            -input "${CMAKE_CURRENT_SOURCE_DIR}/qml/tst_wallpaperdetail.qml")
    # The style main.cpp selects.
    set_tests_properties(kwe-wallpaper-detail-qmltest PROPERTIES
        ENVIRONMENT "QT_QUICK_CONTROLS_STYLE=org.kde.desktop")
    # The light switches in the Library's More menu.
    add_test(NAME kwe-gallery-lights-qmltest
        COMMAND "${KWE_QMLTESTRUNNER}" -platform offscreen
            -import "${CMAKE_CURRENT_SOURCE_DIR}/qml/gallerystubs"
            -input "${CMAKE_CURRENT_SOURCE_DIR}/qml/tst_gallerylights.qml")
    set_tests_properties(kwe-gallery-lights-qmltest PROPERTIES
        ENVIRONMENT "QT_QUICK_CONTROLS_STYLE=org.kde.desktop")
    # Keyboard model shared by every gallery (CardGrid.qml).
    add_test(NAME kwe-card-grid-qmltest
        COMMAND "${KWE_QMLTESTRUNNER}" -platform offscreen
            -input "${CMAKE_CURRENT_SOURCE_DIR}/qml/tst_cardgrid.qml")
    # Playlist entries: reordering keeps the focus and the rows (P1).
    # PlaylistPanel uses the WallpaperSelection singleton, which a plain
    # directory import cannot provide, so the files it needs are linked into
    # a small module of their own.
    set(KWE_PLAYLIST_TEST_MODULE "${CMAKE_CURRENT_BINARY_DIR}/qmlimports/KwePlaylistTest")
    file(MAKE_DIRECTORY "${KWE_PLAYLIST_TEST_MODULE}")
    foreach(name PlaylistPanel IconButton SecondaryLabel WallpaperSelection)
        file(CREATE_LINK "${CMAKE_CURRENT_SOURCE_DIR}/../qml/${name}.qml"
            "${KWE_PLAYLIST_TEST_MODULE}/${name}.qml" SYMBOLIC)
    endforeach()
    file(WRITE "${KWE_PLAYLIST_TEST_MODULE}/qmldir"
"module KwePlaylistTest
PlaylistPanel 1.0 PlaylistPanel.qml
IconButton 1.0 IconButton.qml
SecondaryLabel 1.0 SecondaryLabel.qml
singleton WallpaperSelection 1.0 WallpaperSelection.qml
")
    add_test(NAME kwe-playlist-panel-qmltest
        COMMAND "${KWE_QMLTESTRUNNER}" -platform offscreen
            -import "${CMAKE_CURRENT_BINARY_DIR}/qmlimports"
            -input "${CMAKE_CURRENT_SOURCE_DIR}/qml/tst_playlistpanel.qml")
else()
    message(WARNING "Qt 6 qmltestrunner not found: the QML tests are not registered")
endif()

# Lighting page interaction test: the real LightingPage.qml and
# PlacementItem.qml compiled into this test's own QML module (qmlcachegen,
# like the manager) and driven offscreen against FakeLedDaemon.
qt_add_executable(kwe-lighting-page-test
    lightingpagetest.cpp
    fakeleddaemon.h
    ../src/ledsyncclient.cpp
    ../src/ledsyncclient.h
)
set_source_files_properties(../qml/LightingPage.qml PROPERTIES QT_RESOURCE_ALIAS LightingPage.qml)
set_source_files_properties(../qml/PlacementItem.qml PROPERTIES QT_RESOURCE_ALIAS PlacementItem.qml)
set_source_files_properties(../qml/SecondaryLabel.qml PROPERTIES QT_RESOURCE_ALIAS SecondaryLabel.qml)
set_source_files_properties(../qml/IconButton.qml PROPERTIES QT_RESOURCE_ALIAS IconButton.qml)
set_source_files_properties(lighting/LightingHarness.qml PROPERTIES QT_RESOURCE_ALIAS LightingHarness.qml)
qt_add_qml_module(kwe-lighting-page-test
    URI KweLightingTest
    VERSION 1.0
    NO_IMPORT_SCAN
    QML_FILES
        ../qml/LightingPage.qml
        ../qml/PlacementItem.qml
        ../qml/SecondaryLabel.qml
        ../qml/IconButton.qml
        lighting/LightingHarness.qml
)
target_link_libraries(kwe-lighting-page-test PRIVATE
    Qt6::Core Qt6::Gui Qt6::Network Qt6::Qml Qt6::Quick Qt6::QuickControls2 Qt6::Test)
add_test(NAME kwe-lighting-page-test COMMAND kwe-lighting-page-test -platform offscreen)
