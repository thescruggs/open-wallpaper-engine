// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtTest
import org.kde.kirigami as Kirigami
import org.kde.kwe
import "../../qml" as Manager

// The wallpaper details view with stubbed clients. The stubs carry the names
// main.cpp gives the context properties; the view finds them through the
// context it is created in. The C++ types it reads enums from are stood in for
// by tests/qml/stubs (-import). Set shotDirectory to look at the layout.
Item {
    id: root
    width: Kirigami.Units.gridUnit * 60
    height: Kirigami.Units.gridUnit * 60

    property string shotDirectory: ""
    property var calls: []
    function log(entry) { calls = calls.concat([entry]); }

    QtObject {
        id: applyClient
        property int state: ApplyClient.Idle
        property var outputs: ["DP-1", "HDMI-A-1"]
        property bool outputsListed: true
        property string errorMessage: ""
        property bool busy: false
        property string appliedWallpaperId: ""
        property string appliedOutput: ""
        property string restoredOutput: ""
        property string restoreMode: ""
        property string failedMethod: ""
        function listOutputs() { root.log("listOutputs"); }
        function applyWallpaper(output, id, kind, content, scaling, fps) {
            root.log(["apply", output, id, kind, scaling, fps].join(" "));
        }
        function restoreWallpaper(output) { root.log("restore " + output); }
        function resetStatus() {
            state = ApplyClient.Idle; errorMessage = ""; failedMethod = "";
            appliedWallpaperId = ""; appliedOutput = ""; restoredOutput = "";
        }
        function retry() { root.log("retry"); }
        function friendlyCapabilityName(id) { return id; }
    }
    QtObject {
        id: permissionsClient
        property int revision: 0
        property string errorMessage: ""
        property var grants: ({ audio: true })
        property bool pendingFlag: false
        function isGranted(id, permission) { return grants[permission] === true; }
        function isPending(id) { return pendingFlag; }
        function requestPermissions(id) {}
        function setPermission(id, permission, value) {
            root.log("permission " + permission + " " + value);
            pendingFlag = true;
            revision += 1;
        }
        function answer(permission, value) {
            const next = Object.assign({}, grants);
            next[permission] = value;
            grants = next;
            pendingFlag = false;
            revision += 1;
        }
    }
    QtObject {
        id: playlistController
        property var names: ["Evening", "Work & Play"]
        // The picker lists these: every playlist but the built-in "All".
        readonly property var editableNames: names
        property string errorMessage: ""
        property var members: ({ "Evening": ["100"], "Work & Play": [] })
        signal changed()
        function entries(name) { return members[name] || []; }
        function addMany(name, ids) {
            root.log("add " + name + " " + ids.join());
            members[name] = entries(name).concat(ids);
            changed();
        }
        function removeMany(name, ids) {
            root.log("remove " + name + " " + ids.join());
            members[name] = entries(name).filter(id => ids.indexOf(id) < 0);
            changed();
        }
    }
    QtObject {
        id: issueReporter
        property bool busy: false
        property string lastReportPath: ""
        property string errorMessage: ""
        signal recorded(string path)
        function record(id, title, kind, note) {
            root.log("record " + note);
            recorded("/home/someone/.local/share/kwe/reports/20260101-101010-" + id);
        }
    }
    QtObject {
        id: rendererDefaults
        signal changed()
        function scaling(kind) { return "fill"; }
        function fps(kind) { return 60; }
    }
    QtObject {
        id: rendererStatus
        property string wallpaperId: ""
        property var capabilityLimitations: []
    }
    QtObject {
        id: catalogStats
        property int totalCount: 1
        function itemById(id) {
            return { found: true, workshopState: "subscribed_installed", updateAvailable: false };
        }
    }
    QtObject {
        id: workshopClient
        property int authState: WorkshopClient.SignedIn
        property string errorMessage: ""
        function refreshAuthStatus() {}
        function openItem(id) { root.log("openItem " + id); }
    }
    QtObject {
        id: remoteCatalog
        property var pendingIds: []
        property string notice: ""
        property string noticeId: ""
        function unsubscribe(id) { root.log("unsubscribe " + id); }
    }
    QtObject {
        id: videoPreview
        property bool running: false
        property string errorMessage: ""
        function play(url) { root.log("play video"); running = true; }
        function stop() { running = false; }
    }
    QtObject {
        id: webPreview
        property bool running: false
        property string errorMessage: ""
        function play(url, id) { root.log("play web"); running = true; }
        function stop() { running = false; }
    }

    Rectangle {
        id: frame
        width: Kirigami.Units.gridUnit * 20
        height: root.height
        color: Kirigami.Theme.backgroundColor
        Manager.WallpaperDetail {
            id: view
            anchors.fill: parent
            detailsVisible: true
        }
    }

    TestCase {
        name: "WallpaperDetail"
        when: windowShown

        function pick(kind, compatibility, entry) {
            WallpaperSelection.select("Rain over the <b>harbor</b> at night", "", kind, compatibility, "", "", [], "", "", "", []);
            WallpaperSelection.select("Rain over the <b>harbor</b> at night", "100", kind, compatibility,
                "raw daemon detail", "", ["Nature", "Relaxing"], entry, "file:///w/100",
                "raw diagnostic", ["network", "audio"]);
        }
        function shoot(target, name) {
            if (root.shotDirectory !== "")
                grabImage(target).save(root.shotDirectory + "/" + name + ".png");
        }
        function item(name) {
            const found = findChild(view, name);
            verify(found !== null, name);
            return found;
        }
        function init() {
            root.calls = [];
            applyClient.outputs = ["DP-1", "HDMI-A-1"];
            applyClient.outputsListed = true;
            applyClient.busy = false;
            applyClient.resetStatus();
            permissionsClient.grants = { audio: true };
            permissionsClient.pendingFlag = false;
            permissionsClient.revision += 1;
            playlistController.names = ["Evening", "Work & Play"];
            playlistController.members = { "Evening": ["100"], "Work & Play": [] };
            playlistController.changed();
            videoPreview.running = false;
            webPreview.running = false;
            pick("video", "renderer_dependent", "file:///w/100/a.mp4");
            root.calls = [];
        }

        function test_layout_fits_data() {
            return [{ tag: "16", units: 16 }, { tag: "24", units: 24 }, { tag: "40", units: 40 }];
        }
        function test_layout_fits(data) {
            frame.width = Kirigami.Units.gridUnit * data.units;
            waitForRendering(frame);
            wait(300);
            for (const name of ["previewBox", "outputPicker", "applyButton", "scalingPicker", "fpsPicker",
                                "permission_network", "previewButton", "playlistButton", "resetButton", "moreButton"]) {
                const control = item(name);
                const left = control.mapToItem(frame, 0, 0).x;
                verify(left >= 0 && left + control.width <= frame.width + 0.5, name + " inside the view");
                verify(control.width > 0 && control.height > 0, name + " has a size");
            }
            shoot(frame, "detail-" + data.tag);
            frame.width = Kirigami.Units.gridUnit * 20;
        }

        function test_words() {
            compare(view.title, "Rain over the <b>harbor</b> at night");
            compare(item("metadataLabel").text, "Video · Nature · Relaxing");
            compare(item("compatibilityLabel").text, "Expected to work");
            compare(item("rawDetail").visible, false);
            item("detailsButton").clicked();
            compare(item("rawDetail").visible, true);
        }

        function test_apply_uses_defaults_and_names_the_display() {
            const button = item("applyButton");
            compare(button.text, "Apply to DP-1");
            verify(button.highlighted);
            button.clicked();
            compare(root.calls, ["apply DP-1 100 video fill 60"]);
            applyClient.outputs = ["DP-1"];
            compare(button.text, "Apply");
        }

        function test_blocked_reason_data() {
            return [
                { tag: "unsupported", kind: "scene", compatibility: "unsupported", entry: "file:///x", reason: "not supported on this system" },
                { tag: "invalid", kind: "invalid", compatibility: "invalid", entry: "", reason: "files could not be read" },
                { tag: "video without file", kind: "video", compatibility: "renderer_dependent", entry: "", reason: "main file is missing" }
            ];
        }
        function test_blocked_reason(data) {
            pick(data.kind, data.compatibility, data.entry);
            compare(item("applyButton").enabled, false);
            verify(item("applyReason").visible);
            verify(item("applyReason").text.indexOf(data.reason) >= 0, item("applyReason").text);
        }

        // The daemon falls back to scene.json, so this one stays applyable.
        function test_scene_without_entry_stays_applyable() {
            pick("scene", "renderer_dependent", "");
            compare(item("applyButton").enabled, true);
        }

        function test_results_sit_under_apply() {
            applyClient.appliedWallpaperId = "100";
            applyClient.appliedOutput = "DP-1";
            applyClient.state = ApplyClient.Applied;
            compare(item("appliedMessage").visible, true);
            compare(item("appliedMessage").text, "Applied to DP-1.");
            applyClient.resetStatus();
            compare(item("appliedMessage").visible, false);
            applyClient.failedMethod = "apply";
            applyClient.errorMessage = "The wallpaper could not be started.";
            applyClient.state = ApplyClient.Failed;
            const failed = item("failedMessage");
            compare(failed.visible, true);
            verify(failed.actions[0].visible);
            wait(500);
            shoot(frame, "detail-failed");
            failed.actions[0].trigger();
            compare(root.calls, ["retry"]);
        }

        // A failed display lookup says so once and can be asked again.
        function test_failed_display_lookup_can_be_repeated() {
            applyClient.outputs = [];
            applyClient.outputsListed = false;
            applyClient.errorMessage = "The wallpaper service is unreachable.";
            applyClient.state = ApplyClient.Failed;
            compare(item("applyReason").visible, false);
            item("failedMessage").actions[0].trigger();
            compare(root.calls, ["listOutputs"]);
        }

        function test_looking_for_displays() {
            applyClient.outputs = [];
            applyClient.outputsListed = false;
            applyClient.state = ApplyClient.ListingOutputs;
            compare(item("applyReason").text, "Looking for displays…");
        }

        function test_permission_switch_keeps_the_choice_until_answered() {
            const toggle = item("permission_network");
            compare(toggle.checked, false);
            compare(item("permission_audio").checked, true);
            toggle.forceActiveFocus();
            keyClick(Qt.Key_Space);
            compare(root.calls, ["permission network true"]);
            wait(20);
            compare(toggle.checked, true);
            verify(toggle.activeFocus, "focus kept while the change runs");
            permissionsClient.answer("network", true);
            wait(20);
            compare(toggle.checked, true);
            // Changed by another client.
            permissionsClient.answer("network", false);
            compare(toggle.checked, false);
            // A refused change goes back to what the daemon holds.
            toggle.forceActiveFocus();
            keyClick(Qt.Key_Space);
            compare(toggle.checked, true);
            permissionsClient.answer("network", false);
            tryCompare(toggle, "checked", false);
        }

        function test_playlist_menu_shows_and_changes_membership() {
            const button = item("playlistButton");
            button.forceActiveFocus();
            keyClick(Qt.Key_Space);
            const menu = findChild(button, "playlistMenu");
            verify(menu !== null);
            tryCompare(menu, "opened", true);
            shoot(root, "detail-playlists");
            compare(menu.count, 2);
            compare(menu.itemAt(0).checked, true);
            compare(menu.itemAt(1).checked, false);
            menu.itemAt(1).triggered();
            menu.itemAt(0).triggered();
            compare(root.calls, ["add Work & Play 100", "remove Evening 100"]);
            compare(menu.itemAt(0).checked, false);
            compare(menu.itemAt(1).checked, true);
            menu.close();
            tryCompare(menu, "visible", false);
            playlistController.names = [];
            playlistController.changed();
            compare(button.enabled, false);
            verify(item("playlistReason").visible);
        }

        function test_preview_is_one_control() {
            const button = item("previewButton");
            compare(button.text, "Preview");
            button.clicked();
            compare(button.text, "Stop Preview");
            button.clicked();
            compare(button.text, "Preview");
            compare(root.calls, ["play video"]);
        }

        function test_report_dialog_focus_and_result() {
            const more = item("moreButton");
            more.clicked();
            const menu = findChild(more, "moreMenu");
            tryCompare(menu, "opened", true);
            shoot(root, "detail-menu");
            findChild(more, "reportItem").triggered();
            menu.close();
            const dialog = findChild(view, "issueReportDialog");
            tryCompare(dialog, "opened", true);
            const note = dialog.contentItem.children.find(c => c.objectName === "issueReportNoteField");
            tryCompare(note, "activeFocus", true);
            shoot(root, "detail-dialog");
            keyClick(Qt.Key_A);
            keyClick(Qt.Key_Tab);
            compare(note.text, "a");
            compare(note.activeFocus, false);
            dialog.accept();
            compare(root.calls, ["record a"]);
            const message = item("reportMessage");
            compare(message.visible, true);
            verify(message.text.indexOf("20260101-101010-100") >= 0);
            wait(500);
            shoot(frame, "detail-report");
            pick("scene", "renderer_dependent", "");
            compare(message.visible, false);
        }

        function test_unsubscribe_is_confirmed() {
            const more = item("moreButton");
            findChild(more, "unsubscribeItem").triggered();
            compare(root.calls, []);
            const dialog = findChild(view, "unsubscribeDialog");
            tryCompare(dialog, "opened", true);
            dialog.accept();
            compare(root.calls, ["unsubscribe 100"]);
        }
    }
}
