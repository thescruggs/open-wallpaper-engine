// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
// The module's own C++ clients (CatalogClient, ApplyClient, …). The engine
// resolves them implicitly for a file of this module, but qmllint does not —
// these files sit one directory below the module root — and the type gate in
// scripts/qml-typecheck.sh is what keeps the QML_ELEMENT registration from
// silently disappearing again, so the dependency is stated explicitly.
import org.kde.kwe

// Details of the wallpaper selected through WallpaperSelection. Driven by that
// singleton alone: it is hosted either beside the grid or as a page of its own
// in a narrow window, and both may exist at once.
Kirigami.ScrollablePage {
    id: detailPage

    required property bool detailsVisible

    visible: detailPage.detailsVisible
    title: WallpaperSelection.selectedTitle !== ""
        ? WallpaperSelection.selectedTitle : qsTr("Wallpaper Details")

    readonly property bool hasSelection: WallpaperSelection.selectedId !== ""

    // W5: the selected item's live Workshop state, re-read whenever the
    // catalog changes (every catalogStats property notifies on that), so the
    // pane follows Steam's downloads, updates and removals.
    readonly property var selectedEntry: catalogStats.totalCount >= 0
        ? catalogStats.itemById(WallpaperSelection.selectedId) : ({})
    readonly property bool selectedSubscribed: selectedEntry.workshopState === "subscribed_installed"
        || selectedEntry.workshopState === "subscribed_missing"
        || selectedEntry.workshopState === "downloading"
    readonly property bool selectedUpdateAvailable: selectedEntry.updateAvailable === true
    readonly property bool workshopSignedIn: workshopClient.authState === WorkshopClient.SignedIn
    readonly property bool unsubscribePending: remoteCatalog.pendingIds.indexOf(WallpaperSelection.selectedId) >= 0
    // The item this pane last asked Steam to drop; scopes the outcome
    // messages so a Browse-view notice never shows up here.
    property string unsubscribeRequestedFor: ""
    // The Workshop notice only when it is about the selected item (another
    // item's failure, e.g. from the Browse view, never shows here).
    readonly property string paneNotice: remoteCatalog.noticeId === WallpaperSelection.selectedId
        ? remoteCatalog.notice : ""

    // The Subscribed view comes first, before the Browse view ever asked:
    // learn the sign-in state (local only, no network) once a subscription
    // is selected, so Unsubscribe can be offered.
    onSelectedSubscribedChanged: {
        if (selectedSubscribed && workshopClient.authState === WorkshopClient.Unknown)
            workshopClient.refreshAuthStatus();
    }

    function openIssueReport() {
        issueReportNoteField.text = "";
        issueReportDialog.open();
    }

    // Mirror the selected wallpaper's daemon-held grant record whenever the
    // details pane appears or the selection changes.
    function refreshPermissions() {
        if (WallpaperSelection.selectedId !== "")
            permissionsClient.requestPermissions(WallpaperSelection.selectedId);
    }

    // BETA_M4b: the live apply lane. The daemon owns the transaction; these
    // gates mirror its contract (docs/SUPERVISOR_API_V1.md) so Apply only
    // enables for content the service can actually start.
    readonly property bool applyableKind: WallpaperSelection.selectedKind === "video"
        || WallpaperSelection.selectedKind === "web"
        || WallpaperSelection.selectedKind === "scene"
    // Only a video needs a declared entry file: the daemon falls back to the
    // content root's scene.json for a scene and serves the root for web.
    // (Compared as a string: a url value is never strictly equal to "".)
    readonly property bool contentResolvable: WallpaperSelection.selectedKind !== "video"
        || WallpaperSelection.selectedEntry.toString() !== ""
    readonly property bool rendererCompatible: WallpaperSelection.selectedCompatibility === "renderer_dependent"
    // currentIndex alone is not enough: a ComboBox with an empty model must
    // not read as a valid target.
    readonly property bool hasOutput: outputPicker.currentIndex >= 0 && applyClient.outputs.length > 0
    readonly property bool wallpaperApplyable: detailPage.applyableKind
        && detailPage.contentResolvable && detailPage.rendererCompatible
    readonly property bool canApply: detailPage.wallpaperApplyable && detailPage.hasOutput

    // Why Apply is unavailable, in words, shown under the button: a disabled
    // control gets no hover, so a tooltip could not say it. Empty when Apply
    // works, while an operation runs (the button says so) and when the error
    // message below it already explains the missing displays.
    readonly property string applyBlockedReason: {
        if (WallpaperSelection.selectedCompatibility === "invalid" || WallpaperSelection.selectedKind === "invalid")
            return qsTr("This wallpaper cannot be applied because its files could not be read.");
        if (!detailPage.applyableKind)
            return qsTr("This type of wallpaper cannot be applied.");
        if (WallpaperSelection.selectedCompatibility === "quarantined")
            return qsTr("This wallpaper cannot be applied because it failed repeatedly on this system.");
        if (!detailPage.rendererCompatible)
            return qsTr("This wallpaper cannot be applied because it is not supported on this system.");
        if (!detailPage.contentResolvable)
            return qsTr("This wallpaper cannot be applied because its main file is missing.");
        if (applyClient.outputs.length === 0) {
            if (applyClient.state === ApplyClient.ListingOutputs)
                return qsTr("Looking for displays…");
            if (applyClient.outputsListed)
                return qsTr("No display was found. Check that a display is connected and turned on.");
            return applyClient.state === ApplyClient.Failed ? "" : qsTr("Displays have not been looked up yet.");
        }
        return detailPage.hasOutput ? "" : qsTr("Choose a display first.");
    }

    // One preview at a time, whichever kind it is.
    readonly property bool previewRunning: videoPreview.running || webPreview.running
    readonly property bool previewableKind: WallpaperSelection.selectedKind === "video"
        || WallpaperSelection.selectedKind === "web"
    readonly property bool previewFileKnown: WallpaperSelection.selectedEntry.toString() !== ""

    function togglePreview() {
        if (detailPage.previewRunning) {
            videoPreview.stop();
            webPreview.stop();
        } else if (WallpaperSelection.selectedKind === "video") {
            videoPreview.play(WallpaperSelection.selectedEntry);
        } else {
            webPreview.play(WallpaperSelection.selectedEntry, WallpaperSelection.selectedId);
        }
    }

    // entries() is an invokable: reading playlistRevision is what re-evaluates
    // the membership bindings after an edit. The names are mirrored so the
    // menu is only rebuilt when a playlist appears or goes, not on each edit.
    property int playlistRevision: 0
    property var playlistNames: playlistController.editableNames.slice()
    // The wallpaper last edited from here; scopes the playlist error message.
    property string playlistEditedFor: ""

    function inPlaylist(name) {
        return detailPage.playlistRevision >= 0
            && playlistController.entries(name).indexOf(WallpaperSelection.selectedId) >= 0;
    }
    readonly property bool inAnyPlaylist: detailPage.playlistNames.some(name => detailPage.inPlaylist(name))
    readonly property string playlistBlockedReason: detailPage.playlistNames.length === 0
        ? qsTr("Create a playlist first to add this wallpaper to it.")
        : !detailPage.wallpaperApplyable && !detailPage.inAnyPlaylist
            ? qsTr("Only wallpapers that can be applied can be added to a playlist.")
            : ""

    function togglePlaylist(name) {
        detailPage.playlistEditedFor = WallpaperSelection.selectedId;
        if (detailPage.inPlaylist(name))
            playlistController.removeMany(name, [WallpaperSelection.selectedId]);
        else
            playlistController.addMany(name, [WallpaperSelection.selectedId]);
    }

    Connections {
        target: playlistController
        function onChanged() {
            const names = playlistController.editableNames.slice();
            if (JSON.stringify(names) !== JSON.stringify(detailPage.playlistNames))
                detailPage.playlistNames = names;
            detailPage.playlistRevision += 1;
        }
    }

    // Permission ids from the project file, in words. The daemon knows exactly
    // these three; anything else is shown as given and cannot be changed.
    function permissionLabel(permission) {
        switch (permission) {
        case "network": return qsTr("Use the network");
        case "audio": return qsTr("React to audio playing on this system");
        case "pointer": return qsTr("React to the mouse pointer");
        default: return permission;
        }
    }
    function permissionKnown(permission) {
        return ["network", "audio", "pointer"].indexOf(permission) >= 0;
    }

    // The daemon's catalog content path per kind: the runnable entry file for
    // video/scene, the content root for web (the renderer serves the whole
    // root). Empty means unresolvable; the client then omits content and the
    // daemon starts its own catalog content.
    function applyContentUrl() {
        if (WallpaperSelection.selectedKind === "web")
            return WallpaperSelection.selectedContentRoot;
        return WallpaperSelection.selectedEntry;
    }

    // Outputs are loaded on demand: the daemon caches its enumeration for 5 s,
    // so re-listing on every appearance is cheap and picks up hotplugs. The
    // enumeration must never depend on a visibility *edge* alone: an Item is
    // visible by default, so a pane whose binding is already true when it is
    // created never emits visibleChanged, and the picker stayed empty forever.
    function ensureOutputs() {
        if (!detailPage.visible)
            return;
        // The lane is strictly serialized; onBusyChanged re-runs this when it
        // frees up, so a skipped listing is never simply dropped.
        if (applyClient.busy)
            return;
        applyClient.listOutputs();
    }

    Component.onCompleted: {
        detailPage.ensureOutputs();
        detailPage.seedApplyDefaults();
    }

    onVisibleChanged: {
        if (visible) {
            refreshPermissions();
            detailPage.ensureOutputs();
        }
    }

    Connections {
        target: applyClient
        // Re-arm a listing that was skipped because the lane was busy. Guarded
        // on outputsListed so a daemon that truthfully reports zero outputs is
        // asked once, not in a loop, and on Failed so an error stays on screen
        // for the user's Try Again instead of being retried behind their back.
        function onBusyChanged() {
            if (!applyClient.busy && !applyClient.outputsListed
                    && applyClient.state !== ApplyClient.Failed)
                detailPage.ensureOutputs();
        }
    }

    // Preselect the Apply controls from the per-renderer defaults (daemon
    // settings, edited on the Settings page). On selection change and when
    // the defaults themselves change: a value the user picked for THIS
    // wallpaper is otherwise never overwritten while it stays selected.
    function seedApplyDefaults() {
        if (!detailPage.applyableKind)
            return;
        const kind = WallpaperSelection.selectedKind;
        const scalingIndex = scalingPicker.indexOfValue(rendererDefaults.scaling(kind));
        if (scalingIndex >= 0)
            scalingPicker.currentIndex = scalingIndex;
        const fpsIndex = fpsPicker.indexOfValue(rendererDefaults.fps(kind));
        if (fpsIndex >= 0)
            fpsPicker.currentIndex = fpsIndex;
    }

    Connections {
        target: rendererDefaults
        function onChanged() {
            if (!applyClient.busy)
                detailPage.seedApplyDefaults();
        }
    }

    Connections {
        target: WallpaperSelection
        function onSelectedIdChanged() {
            // A result (confirmation or failure) belongs to the wallpaper
            // that produced it; never let it read as the next selection's.
            applyClient.resetStatus();
            reportMessage.visible = false;
            detailsButton.expanded = false;
            if (detailPage.visible)
                refreshPermissions();
            detailPage.seedApplyDefaults();
        }
    }

    // Bounded staleness guard for the grant mirror: while the pane is
    // visible, re-read the daemon-held record periodically so grants changed
    // by another client (or by a daemon restart) surface without waiting for
    // a toggle. Skipped while a request is queued or in flight — that request
    // already refreshes the mirror, and stacking redundant gets would only
    // lengthen the queue.
    Timer {
        id: permissionRefreshTimer
        interval: 5000
        repeat: true
        running: detailPage.visible
        onTriggered: {
            if (!permissionsClient.isPending(WallpaperSelection.selectedId))
                refreshPermissions();
        }
    }

    ColumnLayout {
        // One column whose edges everything shares, centered on a wide page:
        // the picture, Apply and the pickers would only get sparse beyond this.
        ColumnLayout {
            Layout.fillWidth: true
            Layout.maximumWidth: Kirigami.Units.gridUnit * 28
            Layout.alignment: Qt.AlignHCenter
            // Between groups; smallSpacing holds each group together.
            spacing: Kirigami.Units.largeSpacing * 2

            Kirigami.PlaceholderMessage {
                Layout.fillWidth: true
                visible: !detailPage.hasSelection
                text: qsTr("Select a Wallpaper")
                explanation: qsTr("Its compatibility and the controls to apply it appear here.")
                icon.name: "preferences-desktop-wallpaper-symbolic"
            }

            ColumnLayout {
                Layout.fillWidth: true
                visible: detailPage.hasSelection
                spacing: Kirigami.Units.smallSpacing

                // The box is reserved whatever the image does, so nothing below
                // moves when it arrives. Decorative: the heading names the
                // wallpaper.
                Item {
                    id: previewBox
                    objectName: "previewBox"
                    Layout.fillWidth: true
                    // Capped so Apply stays near the top on a short, wide page.
                    Layout.preferredHeight: Math.min(width * 9 / 16, Kirigami.Units.gridUnit * 14)
                    Accessible.ignored: true

                    Rectangle {
                        anchors.fill: parent
                        radius: Kirigami.Units.cornerRadius
                        color: Kirigami.ColorUtils.tintWithAlpha(Kirigami.Theme.backgroundColor,
                                                                 Kirigami.Theme.textColor, 0.08)
                    }
                    Image {
                        id: previewImage
                        anchors.fill: parent
                        visible: status === Image.Ready
                        source: WallpaperSelection.selectedPreview
                        fillMode: Image.PreserveAspectFit
                        asynchronous: true
                        Accessible.ignored: true
                    }
                    Kirigami.Icon {
                        anchors.centerIn: parent
                        width: Kirigami.Units.iconSizes.huge
                        height: width
                        visible: previewImage.status !== Image.Ready
                        source: WallpaperSelection.kindIcon(WallpaperSelection.selectedKind)
                        Accessible.ignored: true
                    }
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 0
                    Kirigami.Heading {
                        Layout.fillWidth: true
                        text: WallpaperSelection.selectedTitle
                        textFormat: Text.PlainText
                        level: 2
                        wrapMode: Text.Wrap
                    }
                    SecondaryLabel {
                        objectName: "metadataLabel"
                        Layout.fillWidth: true
                        text: [WallpaperSelection.kindLabel(WallpaperSelection.selectedKind)]
                            .concat(Array.from(WallpaperSelection.selectedTags)).join(" · ")
                    }
                }
            }

            // Compatibility sits above Apply: AGENTS.md asks for limits to be
            // explained before the wallpaper is applied. The daemon's own wording
            // is only behind Details.
            ColumnLayout {
                Layout.fillWidth: true
                visible: detailPage.hasSelection
                spacing: Kirigami.Units.smallSpacing

                RowLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.largeSpacing
                    Kirigami.Icon {
                        Layout.alignment: Qt.AlignTop
                        Layout.preferredWidth: Kirigami.Units.iconSizes.smallMedium
                        Layout.preferredHeight: Kirigami.Units.iconSizes.smallMedium
                        source: WallpaperSelection.compatibilityIcon(WallpaperSelection.selectedCompatibility)
                        Accessible.ignored: true
                    }
                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 0
                        Controls.Label {
                            objectName: "compatibilityLabel"
                            Layout.fillWidth: true
                            text: WallpaperSelection.compatibilityLabel(WallpaperSelection.selectedCompatibility)
                            wrapMode: Text.Wrap
                        }
                        SecondaryLabel {
                            Layout.fillWidth: true
                            text: WallpaperSelection.compatibilityExplanation(WallpaperSelection.selectedCompatibility)
                        }
                    }
                }
                Controls.ToolButton {
                    id: detailsButton
                    objectName: "detailsButton"
                    property bool expanded: false
                    text: expanded ? qsTr("Hide Details") : qsTr("Show Details")
                    icon.name: expanded ? "arrow-up-symbolic" : "arrow-down-symbolic"
                    onClicked: expanded = !expanded
                }
                SecondaryLabel {
                    Layout.fillWidth: true
                    visible: detailsButton.expanded
                    text: qsTr("Workshop ID: %1").arg(WallpaperSelection.selectedId)
                    wrapMode: Text.Wrap
                }
                SecondaryLabel {
                    objectName: "rawDetail"
                    Layout.fillWidth: true
                    visible: detailsButton.expanded && WallpaperSelection.selectedDetail !== ""
                    text: WallpaperSelection.selectedDetail
                    wrapMode: Text.Wrap
                }
                SecondaryLabel {
                    Layout.fillWidth: true
                    visible: detailsButton.expanded && WallpaperSelection.selectedDiagnosticSummary !== ""
                    text: WallpaperSelection.selectedDiagnosticSummary
                    wrapMode: Text.Wrap
                }
                // W5: Steam's manifest lists a newer version than the files on
                // disk. Steam fetches it by itself; the wallpaper keeps working.
                Kirigami.InlineMessage {
                    Layout.fillWidth: true
                    visible: detailPage.selectedUpdateAvailable
                    type: Kirigami.MessageType.Information
                    icon.name: "update-low-symbolic"
                    text: qsTr("An update is available. Steam downloads it while the Steam client is running; this version keeps working until then.")
                }
            }

            // BETA_M4b: the live apply lane. Outputs are enumerated on demand by
            // the daemon; Apply runs its bounded transaction (validate -> start ->
            // promote -> persist -> switch); Reset is the way back to the previous
            // (or stock) image wallpaper. Every failure surfaces the daemon's
            // detail in text, never color alone, and the daemon reverts the
            // desktop on its own failure path.
            ColumnLayout {
                Layout.fillWidth: true
                visible: detailPage.hasSelection
                spacing: Kirigami.Units.smallSpacing

                Kirigami.FormLayout {
                    id: displayForm
                    Layout.fillWidth: true
                    // Labels above: the pickers line up with Apply, which the
                    // centered two-column form cannot do at pane width.
                    wideMode: false

                    Controls.ComboBox {
                        id: outputPicker
                        objectName: "outputPicker"
                        Kirigami.FormData.label: qsTr("Display:")
                        Layout.preferredWidth: displayForm.width
                        Layout.fillWidth: true
                        model: applyClient.outputs
                        // Disabled while the enumeration is loading or while any
                        // apply-lane operation is in flight (the lane is strictly
                        // serialized).
                        enabled: !applyClient.busy && applyClient.outputs.length > 0
                        Accessible.name: qsTr("Display")
                        Accessible.description: qsTr("The display to apply the wallpaper to")
                        // A new target invalidates a stale failure: retry() replays
                        // the recorded output, so leaving Try Again armed after a
                        // reselection would silently apply to the old display while
                        // the UI shows the new one. Clearing also hides Try Again.
                        onCurrentIndexChanged: applyClient.resetStatus()
                    }
                }

                // The one highlighted button of the view. The desktop style draws
                // the accent for a default button and nothing for `highlighted`
                // alone, so both are set.
                Controls.Button {
                    objectName: "applyButton"
                    Layout.fillWidth: true
                    highlighted: true
                    Accessible.defaultButton: true
                    text: applyClient.state === ApplyClient.Applying
                        ? qsTr("Applying…")
                        : applyClient.outputs.length > 1 && detailPage.hasOutput
                            ? qsTr("Apply to %1").arg(outputPicker.currentText)
                            : qsTr("Apply")
                    icon.name: "dialog-ok-apply-symbolic"
                    enabled: detailPage.canApply && !applyClient.busy
                    onClicked: applyClient.applyWallpaper(outputPicker.currentText,
                        WallpaperSelection.selectedId, WallpaperSelection.selectedKind,
                        detailPage.applyContentUrl(), scalingPicker.currentValue, fpsPicker.currentValue)
                }
                SecondaryLabel {
                    objectName: "applyReason"
                    Layout.fillWidth: true
                    visible: text !== ""
                    text: detailPage.applyBlockedReason
                }
                Kirigami.InlineMessage {
                    objectName: "appliedMessage"
                    Layout.fillWidth: true
                    visible: applyClient.state === ApplyClient.Applied
                        && applyClient.appliedWallpaperId === WallpaperSelection.selectedId
                        && applyClient.appliedOutput === outputPicker.currentText
                    type: Kirigami.MessageType.Positive
                    text: qsTr("Applied to %1.").arg(applyClient.appliedOutput)
                }
                Kirigami.InlineMessage {
                    objectName: "failedMessage"
                    Layout.fillWidth: true
                    visible: applyClient.state === ApplyClient.Failed
                    type: Kirigami.MessageType.Error
                    text: applyClient.errorMessage
                    actions: [
                        Kirigami.Action {
                            // Re-runs the operation that failed (apply or reset),
                            // never a different one. A failed display lookup has no
                            // recorded target, so it is simply asked again.
                            text: qsTr("Try Again")
                            icon.name: "view-refresh-symbolic"
                            visible: applyClient.failedMethod !== "" || applyClient.outputs.length === 0
                            enabled: !applyClient.busy
                            onTriggered: applyClient.failedMethod !== ""
                                ? applyClient.retry() : detailPage.ensureOutputs()
                        }
                    ]
                }
                Kirigami.InlineMessage {
                    objectName: "resetMessage"
                    Layout.fillWidth: true
                    visible: applyClient.restoredOutput !== ""
                        && applyClient.restoredOutput === outputPicker.currentText
                    type: Kirigami.MessageType.Information
                    text: applyClient.restoreMode === "stock"
                        ? qsTr("Reset %1 to the default image wallpaper, because no earlier one was saved.")
                            .arg(applyClient.restoredOutput)
                        : qsTr("Reset %1 to its image wallpaper.").arg(applyClient.restoredOutput)
                }
                Kirigami.InlineMessage {
                    Layout.fillWidth: true
                    // SR-1c/SR-1e: re-derived from the live renderer.status poll
                    // (rendererStatus), not a one-shot toast tied to this apply — it
                    // still reads correctly after reopening the manager, and clears
                    // itself once the status no longer reports a limitation (a later
                    // apply, or the daemon restarting — SR-1c's recorded open risk
                    // is that capability_limitations is not persisted into the
                    // assignment, so a restart clears this notice even though the
                    // scene itself is unchanged).
                    visible: rendererStatus.capabilityLimitations.length > 0
                        && rendererStatus.wallpaperId === WallpaperSelection.selectedId
                    type: Kirigami.MessageType.Information
                    text: qsTr("Applied with limitations. Not supported yet: %1.").arg(
                        rendererStatus.capabilityLimitations.map(function (id) {
                            return applyClient.friendlyCapabilityName(id);
                        }).join(", "))
                }
            }

            ColumnLayout {
                Layout.fillWidth: true
                visible: detailPage.hasSelection && detailPage.applyableKind
                spacing: Kirigami.Units.smallSpacing

                Kirigami.Heading {
                    Layout.fillWidth: true
                    level: 4
                    text: qsTr("Options")
                }
                Kirigami.FormLayout {
                    id: optionsForm
                    Layout.fillWidth: true
                    wideMode: false

                    // F1: how the picture maps onto the output. Aspect keeps the
                    // whole picture (letterboxed), Fill crops to cover, Stretch
                    // ignores the aspect ratio — the daemon renders the canvas at
                    // the output's own size, so the mode mostly decides what a
                    // wallpaper whose own aspect differs from the display does.
                    Controls.ComboBox {
                        id: scalingPicker
                        objectName: "scalingPicker"
                        Kirigami.FormData.label: qsTr("Scaling:")
                        Layout.preferredWidth: optionsForm.width
                        Layout.fillWidth: true
                        textRole: "text"
                        valueRole: "value"
                        model: [
                            { text: qsTr("Aspect (fit, letterbox)"), value: "aspect" },
                            { text: qsTr("Fill (crop to cover)"), value: "fill" },
                            { text: qsTr("Stretch (ignore aspect)"), value: "stretch" }
                        ]
                        enabled: !applyClient.busy
                        Accessible.name: qsTr("Scaling")
                        Accessible.description: qsTr("How the wallpaper picture maps onto the display: keep the whole picture, crop to cover, or stretch")
                    }
                    // F2: the renderer's publish-rate limit. The renderer paces its
                    // frames to this; lower values cost less CPU/GPU (web screencast
                    // decode, libmpv software render, Vulkan composite all scale
                    // with it). Persisted per output with the assignment.
                    Controls.ComboBox {
                        id: fpsPicker
                        objectName: "fpsPicker"
                        Kirigami.FormData.label: qsTr("Frame Rate Limit:")
                        Layout.preferredWidth: optionsForm.width
                        Layout.fillWidth: true
                        textRole: "text"
                        valueRole: "value"
                        currentIndex: 2
                        model: [
                            { text: qsTr("15 fps"), value: 15 },
                            { text: qsTr("24 fps"), value: 24 },
                            { text: qsTr("30 fps (default)"), value: 30 },
                            { text: qsTr("60 fps"), value: 60 }
                        ]
                        enabled: !applyClient.busy
                        Accessible.name: qsTr("Frame Rate Limit")
                        Accessible.description: qsTr("Maximum frames per second the wallpaper renderer publishes")
                    }
                }
                SecondaryLabel {
                    Layout.fillWidth: true
                    text: qsTr("Used the next time the wallpaper is applied. A lower frame rate uses less CPU and GPU.")
                }
            }

            // BETA_M2c: the daemon owns each wallpaper's grant record
            // (permissions-v1.json); the switches read and write it through
            // permissionsClient, so grant state survives restarts and is shared
            // with every other client of the wallpaper service.
            ColumnLayout {
                Layout.fillWidth: true
                visible: detailPage.hasSelection && WallpaperSelection.selectedPermissions.length > 0
                spacing: Kirigami.Units.smallSpacing

                Kirigami.Heading {
                    Layout.fillWidth: true
                    level: 4
                    text: qsTr("Permissions")
                }
                Repeater {
                    model: WallpaperSelection.selectedPermissions
                    delegate: ColumnLayout {
                        id: permissionRow
                        required property string modelData
                        readonly property bool known: detailPage.permissionKnown(modelData)
                        // isGranted/isPending are invokables: reading revision is
                        // what re-evaluates these when the daemon answers.
                        readonly property bool granted: permissionsClient.revision >= 0
                            && permissionsClient.isGranted(WallpaperSelection.selectedId, modelData)
                        readonly property bool pending: permissionsClient.revision >= 0
                            && permissionsClient.isPending(WallpaperSelection.selectedId)
                        // The user's choice until the daemon has answered it: the
                        // switch neither bounces back nor gets disabled (which
                        // would take the keyboard focus away) while that runs.
                        property bool changing: false
                        property bool requested: false

                        Layout.fillWidth: true
                        spacing: 0

                        // Deferred: with several requests queued, the pending flag
                        // drops for a moment between two of them.
                        onPendingChanged: Qt.callLater(permissionRow.settle)
                        function settle() {
                            if (!permissionRow.pending)
                                permissionRow.changing = false;
                        }

                        Controls.Switch {
                            id: permissionSwitch
                            objectName: "permission_" + permissionRow.modelData
                            Layout.fillWidth: true
                            text: detailPage.permissionLabel(permissionRow.modelData)
                            enabled: permissionRow.known
                            function reflect() {
                                return permissionRow.changing ? permissionRow.requested : permissionRow.granted;
                            }
                            checked: reflect()
                            onToggled: {
                                permissionRow.requested = checked;
                                permissionRow.changing = true;
                                permissionsClient.setPermission(WallpaperSelection.selectedId,
                                    permissionRow.modelData, permissionRow.requested);
                                // Toggling replaced the binding; put it back.
                                checked = Qt.binding(reflect);
                                Qt.callLater(permissionRow.settle);
                            }
                        }
                        SecondaryLabel {
                            Layout.fillWidth: true
                            visible: !permissionRow.known
                            text: qsTr("This permission is not supported and stays off.")
                        }
                    }
                }
                Kirigami.InlineMessage {
                    Layout.fillWidth: true
                    visible: permissionsClient.errorMessage !== ""
                    type: Kirigami.MessageType.Error
                    text: qsTr("The permissions could not be read or changed: %1").arg(permissionsClient.errorMessage)
                }
            }

            ColumnLayout {
                Layout.fillWidth: true
                visible: detailPage.hasSelection
                spacing: Kirigami.Units.smallSpacing

                Flow {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.smallSpacing

                    Controls.Button {
                        objectName: "previewButton"
                        visible: detailPage.previewableKind
                        enabled: detailPage.previewRunning || detailPage.previewFileKnown
                        text: detailPage.previewRunning ? qsTr("Stop Preview") : qsTr("Preview")
                        icon.name: detailPage.previewRunning
                            ? "media-playback-stop-symbolic" : "media-playback-start-symbolic"
                        onClicked: detailPage.togglePreview()
                    }
                    Controls.Button {
                        id: playlistButton
                        objectName: "playlistButton"
                        text: qsTr("Add to Playlist")
                        icon.name: "view-media-playlist-symbolic"
                        enabled: detailPage.playlistBlockedReason === ""
                        // The style draws the menu arrow for this role.
                        Accessible.role: Accessible.ButtonMenu
                        onClicked: playlistMenu.visible ? playlistMenu.close()
                                                        : playlistMenu.popup(playlistButton, 0, height)

                        Controls.Menu {
                            id: playlistMenu
                            objectName: "playlistMenu"
                            // A press on the button is the button's to handle.
                            closePolicy: Controls.Popup.CloseOnEscape | Controls.Popup.CloseOnPressOutsideParent
                            Instantiator {
                                model: detailPage.playlistNames
                                delegate: Controls.MenuItem {
                                    required property string modelData
                                    function reflect() { return detailPage.inPlaylist(modelData); }
                                    text: modelData
                                    checkable: true
                                    checked: reflect()
                                    enabled: detailPage.wallpaperApplyable || checked
                                    onTriggered: {
                                        detailPage.togglePlaylist(modelData);
                                        // Triggering replaced the binding.
                                        checked = Qt.binding(reflect);
                                    }
                                }
                                onObjectAdded: (index, object) => playlistMenu.insertItem(index, object)
                                onObjectRemoved: (index, object) => playlistMenu.removeItem(object)
                            }
                        }
                    }
                    // Not in the More menu: it is the only way back from a
                    // wallpaper that misbehaves, so it has to be in plain sight.
                    // "Reset", not "Restore": on an output this client never
                    // applied to, the daemon falls back to the stock image —
                    // promising "the previous wallpaper back" would overstate it.
                    Controls.Button {
                        objectName: "resetButton"
                        text: applyClient.state === ApplyClient.Restoring
                            ? qsTr("Resetting…")
                            : applyClient.outputs.length > 1 && detailPage.hasOutput
                                ? qsTr("Reset %1 to Image Wallpaper").arg(outputPicker.currentText)
                                : qsTr("Reset to Image Wallpaper")
                        icon.name: "edit-undo-symbolic"
                        enabled: detailPage.hasOutput && !applyClient.busy
                        Accessible.description: qsTr("Uses the image wallpaper saved before, or the default one when none was saved")
                        onClicked: applyClient.restoreWallpaper(outputPicker.currentText)
                    }
                    IconButton {
                        id: moreButton
                        objectName: "moreButton"
                        text: qsTr("More")
                        icon.name: "overflow-menu-symbolic"
                        Accessible.role: Accessible.ButtonMenu
                        onClicked: moreMenu.visible ? moreMenu.close() : moreMenu.popup(moreButton, 0, height)

                        Controls.Menu {
                            id: moreMenu
                            objectName: "moreMenu"
                            closePolicy: Controls.Popup.CloseOnEscape | Controls.Popup.CloseOnPressOutsideParent
                            // F4: available whenever a wallpaper is selected,
                            // whether or not Apply succeeded — a problem noticed
                            // later still needs a report.
                            Controls.MenuItem {
                                objectName: "reportItem"
                                text: qsTr("Report an Issue…")
                                icon.name: "tools-report-bug-symbolic"
                                enabled: !issueReporter.busy
                                onTriggered: detailPage.openIssueReport()
                            }
                            Controls.MenuItem {
                                text: qsTr("Open in Steam Workshop")
                                icon.name: "internet-services-symbolic"
                                onTriggered: workshopClient.openItem(WallpaperSelection.selectedId)
                            }
                            // W5: unsubscribe a subscribed item from where it is
                            // shown. Same workshop.unsubscribe call and pending
                            // tracking as the Browse view.
                            Controls.MenuSeparator {
                                visible: detailPage.selectedSubscribed
                                height: visible ? implicitHeight : 0
                            }
                            Controls.MenuItem {
                                objectName: "unsubscribeItem"
                                visible: detailPage.selectedSubscribed
                                height: visible ? implicitHeight : 0
                                enabled: detailPage.workshopSignedIn && !detailPage.unsubscribePending
                                text: qsTr("Unsubscribe…")
                                icon.name: "edit-delete-symbolic"
                                onTriggered: unsubscribeDialog.open()
                            }
                        }
                    }
                }

                SecondaryLabel {
                    Layout.fillWidth: true
                    visible: detailPage.previewableKind && !detailPage.previewFileKnown
                        && detailPage.applyBlockedReason === ""
                    text: qsTr("There is no preview because the wallpaper’s main file is missing.")
                }
                SecondaryLabel {
                    objectName: "playlistReason"
                    Layout.fillWidth: true
                    visible: text !== ""
                    text: detailPage.playlistBlockedReason
                }
                SecondaryLabel {
                    Layout.fillWidth: true
                    visible: detailPage.selectedSubscribed && !detailPage.workshopSignedIn
                    text: qsTr("To unsubscribe, sign in to Steam under Workshop first, or use the Steam client.")
                }
                SecondaryLabel {
                    Layout.fillWidth: true
                    visible: detailPage.unsubscribePending
                        && detailPage.unsubscribeRequestedFor === WallpaperSelection.selectedId
                    text: qsTr("Unsubscribing…")
                }
                SecondaryLabel {
                    Layout.fillWidth: true
                    visible: issueReporter.busy
                    text: qsTr("Saving report…")
                }

                Kirigami.InlineMessage {
                    Layout.fillWidth: true
                    visible: detailPage.playlistEditedFor === WallpaperSelection.selectedId
                        && playlistController.errorMessage !== ""
                    type: Kirigami.MessageType.Error
                    text: playlistController.errorMessage
                }
                // Shown and hidden by hand rather than by a binding: the close
                // button assigns `visible`, and a report belongs to the wallpaper
                // it was made for.
                Kirigami.InlineMessage {
                    id: reportMessage
                    objectName: "reportMessage"
                    property string path: ""
                    Layout.fillWidth: true
                    visible: false
                    type: Kirigami.MessageType.Positive
                    showCloseButton: true
                    text: qsTr("Report saved to %1").arg(path)
                    actions: [
                        Kirigami.Action {
                            text: qsTr("Open Folder")
                            icon.name: "document-open-folder-symbolic"
                            onTriggered: Qt.openUrlExternally("file://"
                                + reportMessage.path.split("/").map(encodeURIComponent).join("/"))
                        },
                        Kirigami.Action {
                            text: qsTr("Copy Path")
                            icon.name: "edit-copy-symbolic"
                            onTriggered: {
                                clipboardHelper.text = reportMessage.path;
                                clipboardHelper.selectAll();
                                clipboardHelper.copy();
                            }
                        }
                    ]
                    Connections {
                        target: issueReporter
                        function onRecorded(path) {
                            reportMessage.path = path;
                            reportMessage.visible = true;
                        }
                    }
                }
                // QML reaches the clipboard only through a text item.
                TextEdit {
                    id: clipboardHelper
                    visible: false
                }
                Kirigami.InlineMessage {
                    Layout.fillWidth: true
                    visible: issueReporter.errorMessage !== ""
                    type: Kirigami.MessageType.Error
                    text: issueReporter.errorMessage
                }
                Kirigami.InlineMessage {
                    Layout.fillWidth: true
                    visible: detailPage.unsubscribeRequestedFor !== ""
                        && detailPage.unsubscribeRequestedFor === WallpaperSelection.selectedId
                        && !detailPage.unsubscribePending
                        && (detailPage.paneNotice !== "" || detailPage.selectedEntry.found !== true)
                    type: detailPage.paneNotice !== "" ? Kirigami.MessageType.Warning : Kirigami.MessageType.Positive
                    text: detailPage.paneNotice !== ""
                        ? detailPage.paneNotice
                        : qsTr("Unsubscribed. Steam removed this wallpaper from the library.")
                }
                Kirigami.InlineMessage {
                    Layout.fillWidth: true
                    visible: workshopClient.errorMessage !== ""
                    type: Kirigami.MessageType.Error
                    text: workshopClient.errorMessage
                }
                Kirigami.InlineMessage {
                    Layout.fillWidth: true
                    visible: videoPreview.errorMessage !== ""
                    type: Kirigami.MessageType.Warning
                    text: videoPreview.errorMessage
                }
                Kirigami.InlineMessage {
                    Layout.fillWidth: true
                    visible: webPreview.errorMessage !== ""
                    type: Kirigami.MessageType.Warning
                    text: webPreview.errorMessage
                }
            }
        }
    }

    // F4: the report note dialog. Recording is bounded and local — the
    // daemon's current renderer/assignment/health state, its recent journal,
    // and the last rendered frame are captured alongside the note; nothing
    // is uploaded anywhere.
    Controls.Dialog {
        id: issueReportDialog
        objectName: "issueReportDialog"
        // The window, not this pane, which can be too narrow for a dialog.
        parent: detailPage.Controls.Overlay.overlay
        modal: true
        focus: true
        title: qsTr("Report an Issue")
        standardButtons: Controls.Dialog.NoButton
        width: Math.min(parent ? parent.width - Kirigami.Units.largeSpacing * 2 : Infinity,
                        Kirigami.Units.gridUnit * 27)
        onOpened: issueReportNoteField.forceActiveFocus(Qt.PopupFocusReason)

        contentItem: ColumnLayout {
            spacing: Kirigami.Units.smallSpacing
            Controls.Label {
                Layout.fillWidth: true
                text: qsTr("Describe what looks wrong with “%1”.").arg(WallpaperSelection.selectedTitle)
                textFormat: Text.PlainText
                wrapMode: Text.Wrap
            }
            Controls.TextArea {
                id: issueReportNoteField
                objectName: "issueReportNoteField"
                Layout.fillWidth: true
                Layout.preferredHeight: Kirigami.Units.gridUnit * 6
                wrapMode: TextEdit.Wrap
                placeholderText: qsTr("For example: black layer, wrong colors, missing effect, slow")
                Accessible.name: qsTr("Description of the issue")
                // Tab leaves the field instead of typing into it, so the
                // keyboard can reach the buttons.
                Keys.onTabPressed: nextItemInFocusChain(true).forceActiveFocus(Qt.TabFocusReason)
                Keys.onBacktabPressed: nextItemInFocusChain(false).forceActiveFocus(Qt.BacktabFocusReason)
            }
            SecondaryLabel {
                Layout.fillWidth: true
                text: qsTr("The report stays on this system; nothing is sent. It also holds the renderer status, display assignments, recent service log, and the last rendered frame.")
            }
        }

        footer: Controls.DialogButtonBox {
            Controls.Button {
                text: qsTr("Cancel")
                Controls.DialogButtonBox.buttonRole: Controls.DialogButtonBox.RejectRole
            }
            Controls.Button {
                objectName: "saveReportButton"
                text: qsTr("Save Report")
                icon.name: "document-save-symbolic"
                enabled: !issueReporter.busy
                Controls.DialogButtonBox.buttonRole: Controls.DialogButtonBox.AcceptRole
            }
            // No onAccepted/onRejected here: the Dialog already follows the
            // box's roles; forwarding them again emitted accepted() twice
            // (review fixes C2, R9).
        }

        onAccepted: issueReporter.record(WallpaperSelection.selectedId, WallpaperSelection.selectedTitle,
            WallpaperSelection.selectedKind, issueReportNoteField.text)
    }

    // W5: unsubscribing makes Steam delete the wallpaper's files, so it is
    // confirmed first (UnsubscribeDialog.qml). Cancel (or Escape) leaves
    // everything untouched; Unsubscribe sends exactly one request (R9).
    UnsubscribeDialog {
        id: unsubscribeDialog
        objectName: "unsubscribeDialog"
        parent: detailPage.Controls.Overlay.overlay
        itemTitle: WallpaperSelection.selectedTitle
        onAccepted: {
            detailPage.unsubscribeRequestedFor = WallpaperSelection.selectedId;
            remoteCatalog.unsubscribe(WallpaperSelection.selectedId);
        }
    }
}
