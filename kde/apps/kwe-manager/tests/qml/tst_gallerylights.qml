// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import QtTest
import org.kde.kirigami as Kirigami
import org.kde.kwe
import "../../qml" as Manager

// The light switches in the gallery's More menu, with stubbed clients named
// like main.cpp's context properties. Set shotDirectory to look at it.
Item {
    id: root
    width: Kirigami.Units.gridUnit * 50
    height: Kirigami.Units.gridUnit * 30

    property string shotDirectory: ""
    property int settingsRequests: 0

    QtObject {
        id: ledSync
        property string support: "ready"
        property bool enabled: true
        property string errorMessage: ""
        property bool whiteLight: false
        property bool fullBrightness: false
        property var whiteDevices: []
        property int refreshes: 0
        function refresh() { ++refreshes }
        // As the real client: each turns the other off.
        function setWhiteLight(on) { whiteLight = on; if (on) fullBrightness = false }
        function setFullBrightness(on) { fullBrightness = on; if (on) whiteLight = false }
    }
    QtObject {
        id: catalogClient
        property int state: CatalogClient.Ready
        property string errorMessage: ""
        property string changeMessage: ""
        property var changeHistory: []
        function rescan() {}
    }
    QtObject {
        id: catalogStats
        property int totalCount: 0
        property int subscribedCount: 0
        property int missingCount: 0
        property int downloadingCount: 0
        property int updateAvailableCount: 0
        property int issueCount: 0
        function itemById(id) { return {} }
    }
    QtObject {
        id: daemonActivator
        property int state: DaemonActivator.Running
        property string message: ""
    }
    QtObject {
        id: packageInstaller
        property int state: PackageInstaller.Installed
        property bool userPackagePresent: false
        property string message: ""
    }
    property string packageSource: ""
    QtObject {
        id: playlistController
        property var names: []
        property var editableNames: []
        property string errorMessage: ""
        signal changed()
        function entries(name) { return [] }
    }
    QtObject {
        id: rendererStatus
        property bool quarantined: false
        property string wallpaperId: ""
        property string detail: ""
        property var capabilityLimitations: []
    }
    ListModel {
        id: wallpapers
        property string searchText: ""
        property string kindFilter: "all"
        property bool favoritesOnly: false
        property string playlistFilter: "all"
        property string sortMode: "title"
        property var playlistIds: []
    }

    Manager.GalleryPage {
        id: gallery
        anchors.fill: parent
        filterModel: wallpapers
        workshopView: false
        // No details pane: it needs the other clients.
        detailsBeside: false
        onLightSettingsRequested: ++root.settingsRequests
    }

    TestCase {
        name: "GalleryLights"
        when: windowShown

        property var menu: null

        function init() {
            ledSync.enabled = true
            ledSync.whiteLight = false
            ledSync.fullBrightness = false
            ledSync.whiteDevices = ["0123456789abcdef"]
            ledSync.errorMessage = ""
            ledSync.refreshes = 0
            root.settingsRequests = 0
        }
        function cleanup() {
            if (!menu)
                return
            menu.close()
            // Closing is animated; a click during it would not reopen it.
            tryCompare(menu, "visible", false)
        }
        function entry(name) {
            for (let i = 0; i < menu.count; ++i) {
                if (menu.itemAt(i).objectName === name)
                    return menu.itemAt(i)
            }
            fail("no " + name)
        }
        function openMenu() {
            const button = findChild(gallery, "galleryMoreButton")
            verify(button)
            menu = findChild(button, "galleryMoreMenu")
            verify(menu)
            mouseClick(button)
            tryCompare(menu, "opened", true)
        }

        function test_switches_follow_and_exclude_each_other() {
            openMenu()
            compare(ledSync.refreshes, 1, "picks up a change made by the shortcut")
            const white = entry("whiteLightItem")
            const full = entry("fullBrightnessItem")
            verify(white.visible && white.enabled && white.checkable && !white.checked)
            verify(full.visible && full.enabled && full.checkable && !full.checked)
            if (root.shotDirectory !== "")
                grabImage(Controls.Overlay.overlay.parent).save(root.shotDirectory + "/menu.png")
            mouseClick(white)
            verify(ledSync.whiteLight)
            tryCompare(menu, "visible", false)
            openMenu()
            verify(white.checked && !full.checked)
            mouseClick(full)
            verify(ledSync.fullBrightness && !ledSync.whiteLight)
            tryCompare(menu, "visible", false)
            openMenu()
            verify(!white.checked && full.checked, "the bindings survive a click")
            mouseClick(full)
            verify(!ledSync.fullBrightness && !ledSync.whiteLight)
        }

        function test_no_lights_chosen() {
            ledSync.whiteDevices = []
            openMenu()
            verify(!entry("whiteLightItem").enabled)
            verify(!entry("fullBrightnessItem").enabled)
            const choose = entry("lightSettingsItem")
            compare(choose.text, "Choose Lights…")
            mouseClick(choose)
            compare(root.settingsRequests, 1)
        }

        function test_hidden_while_led_sync_is_off() {
            ledSync.enabled = false
            openMenu()
            for (const name of ["whiteLightItem", "fullBrightnessItem", "lightSettingsItem"]) {
                verify(!entry(name).visible, name)
                compare(entry(name).height, 0, name)
            }
        }
    }
}
