// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import QtQuick.Window
import org.kde.kirigami as Kirigami
// The module's own C++ clients (CatalogClient, ApplyClient, …). The engine
// resolves them implicitly for a file of this module, but qmllint does not —
// these files sit one directory below the module root — and the type gate in
// scripts/qml-typecheck.sh is what keeps the QML_ELEMENT registration from
// silently disappearing again, so the dependency is stated explicitly.
import org.kde.kwe
// The C++ clients (CatalogClient, ApplyClient, …) are registered into this
// module, but these files live one directory below the module root, so the
// implicit directory import does not cover them: without this explicit
// import every type-based enum read is a ReferenceError at runtime.

// One gallery destination: the Installed view shows every indexed item, the
// Workshop view shows only subscribed items (installed, downloading, or
// awaiting download). Both share the card and details components.
Kirigami.Page {
    id: galleryPage

    required property var filterModel
    required property bool workshopView
    required property string emptyExplanation

    signal createPlaylistRequested()

    // Playlist edit mode: cards show a checkbox and a click toggles
    // membership in the selected playlist. `playlistMembers` is the
    // reactive copy of the playlist's entries the cards bind to.
    property bool playlistEditMode: false
    readonly property string currentPlaylist: playlistSelector.currentText
    property var playlistMembers: ({})
    property int playlistCount: 0
    // Shift-click applies the state the last plain click produced to every
    // shown card between the two.
    property string rangeAnchorId: ""
    property bool rangeAnchorAdded: true

    function syncPlaylist() {
        const entries = currentPlaylist !== "" ? playlistController.entries(currentPlaylist) : []
        const members = {}
        for (const id of entries)
            members[id] = true
        playlistMembers = members
        playlistCount = entries.length
        filterModel.playlistIds = entries
        if (currentPlaylist === "") {
            playlistEditMode = false
            filterModel.playlistFilter = "all"
        }
    }

    function togglePlaylist(workshopId, extendRange) {
        if (currentPlaylist === "")
            return
        if (extendRange && rangeAnchorId !== "" && rangeAnchorId !== workshopId) {
            const ids = filterModel.selectableIdsBetween(rangeAnchorId, workshopId)
            if (ids.length > 0) {
                if (rangeAnchorAdded)
                    playlistController.addMany(currentPlaylist, ids)
                else
                    playlistController.removeMany(currentPlaylist, ids)
                rangeAnchorId = workshopId
                return
            }
        }
        rangeAnchorAdded = playlistMembers[workshopId] !== true
        rangeAnchorId = workshopId
        if (rangeAnchorAdded)
            playlistController.addMany(currentPlaylist, [workshopId])
        else
            playlistController.removeMany(currentPlaylist, [workshopId])
    }

    // Called after "New playlist": select it and go straight to choosing
    // its wallpapers.
    function beginEditing(name) {
        const index = playlistController.names.indexOf(name)
        if (index < 0)
            return
        playlistSelector.currentIndex = index
        syncPlaylist()
        filterModel.playlistFilter = "all"
        playlistEditMode = true
    }

    onCurrentPlaylistChanged: {
        rangeAnchorId = ""
        syncPlaylist()
    }
    onPlaylistEditModeChanged: rangeAnchorId = ""
    Component.onCompleted: syncPlaylist()

    Connections {
        target: playlistController
        function onChanged() { galleryPage.syncPlaylist() }
    }

    Shortcut {
        sequences: [StandardKey.Cancel]
        enabled: galleryPage.playlistEditMode && galleryPage.visible
        onActivated: galleryPage.playlistEditMode = false
    }

    padding: 0

    header: Controls.ToolBar {
        contentItem: RowLayout {
            spacing: Kirigami.Units.smallSpacing

            Kirigami.SearchField {
                Layout.fillWidth: true
                Layout.maximumWidth: Kirigami.Units.gridUnit * 28
                placeholderText: qsTr("Search title or Workshop ID…")
                Accessible.name: qsTr("Search wallpapers")
                onTextChanged: galleryPage.filterModel.searchText = text
            }

            Controls.ComboBox {
                textRole: "label"
                valueRole: "value"
                Accessible.name: qsTr("Filter by wallpaper type")
                model: [
                    { label: qsTr("All types"), value: "all" },
                    { label: qsTr("Scenes"), value: "scene" },
                    { label: qsTr("Videos"), value: "video" },
                    { label: qsTr("Web"), value: "web" },
                    { label: qsTr("Unknown"), value: "unknown" },
                    { label: qsTr("Invalid"), value: "invalid" }
                ]
                onCurrentValueChanged: galleryPage.filterModel.kindFilter = currentValue
            }

            Controls.ComboBox {
                textRole: "label"
                valueRole: "value"
                Accessible.name: qsTr("Sort wallpapers")
                model: [
                    { label: qsTr("Title"), value: "title" },
                    { label: qsTr("Type"), value: "kind" }
                ]
                onCurrentValueChanged: galleryPage.filterModel.sortMode = currentValue
            }

            Controls.ComboBox {
                id: playlistSelector
                visible: playlistController.names.length > 0
                model: playlistController.names
                Accessible.name: qsTr("Select playlist")
            }
            Controls.ToolButton {
                text: qsTr("New playlist")
                icon.name: "list-add-symbolic"
                onClicked: galleryPage.createPlaylistRequested()
            }
            Controls.Label {
                visible: playlistSelector.currentText !== ""
                text: qsTr("%1 items").arg(galleryPage.playlistCount)
                opacity: 0.75
            }
            Controls.ToolButton {
                visible: playlistSelector.currentText !== ""
                // Not `checkable`: a user toggle would break the binding and
                // the Done button in the selection bar could not reset it.
                checked: galleryPage.playlistEditMode
                text: checked ? qsTr("Done") : qsTr("Edit playlist")
                icon.name: checked ? "dialog-ok-apply-symbolic" : "document-edit-symbolic"
                display: Controls.AbstractButton.TextBesideIcon
                Accessible.name: checked ? qsTr("Finish editing the playlist")
                                         : qsTr("Choose the wallpapers in the selected playlist")
                onClicked: galleryPage.playlistEditMode = !galleryPage.playlistEditMode
            }
            Controls.ToolButton {
                visible: playlistSelector.currentText !== ""
                // Cycles all -> in playlist -> not in playlist -> all.
                readonly property string mode: galleryPage.filterModel.playlistFilter
                checked: mode !== "all"
                text: mode === "in" ? qsTr("In playlist")
                    : mode === "out" ? qsTr("Not in playlist")
                    : qsTr("All wallpapers")
                icon.name: "view-filter-symbolic"
                display: Controls.AbstractButton.TextBesideIcon
                Accessible.name: mode === "in" ? qsTr("Showing only wallpapers in the selected playlist; activate to show those not in it")
                    : mode === "out" ? qsTr("Showing only wallpapers not in the selected playlist; activate to show all")
                    : qsTr("Showing all wallpapers; activate to show only those in the selected playlist")
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: Accessible.name
                onClicked: galleryPage.filterModel.playlistFilter = mode === "all" ? "in" : mode === "in" ? "out" : "all"
            }

            Controls.ToolButton {
                text: galleryPage.filterModel.favoritesOnly ? qsTr("All") : qsTr("Favorites")
                icon.name: galleryPage.filterModel.favoritesOnly ? "view-list-symbolic" : "starred-symbolic"
                display: Controls.AbstractButton.TextBesideIcon
                Accessible.name: galleryPage.filterModel.favoritesOnly ? qsTr("Show all wallpapers") : qsTr("Show favorite wallpapers")
                onClicked: galleryPage.filterModel.favoritesOnly = !galleryPage.filterModel.favoritesOnly
            }

            Controls.ToolButton {
                text: qsTr("Rescan")
                icon.name: "view-refresh-symbolic"
                display: Controls.AbstractButton.TextBesideIcon
                enabled: catalogClient.state !== CatalogClient.Loading
                Accessible.name: qsTr("Rescan Steam Workshop folders")
                onClicked: catalogClient.rescan()
            }

            Controls.ToolButton {
                readonly property bool inSafeMode: packageInstaller.state === PackageInstaller.SafeMode
                text: inSafeMode
                    ? qsTr("Leave safe mode") : qsTr("Safe mode")
                icon.name: inSafeMode
                    ? "dialog-ok-apply-symbolic" : "security-high-symbolic"
                display: Controls.AbstractButton.TextBesideIcon
                enabled: (packageInstaller.state === PackageInstaller.Installed
                        && packageInstaller.userPackagePresent)
                    || inSafeMode
                Accessible.name: text
                onClicked: inSafeMode
                    ? packageInstaller.leaveSafeMode() : packageInstaller.enterSafeMode()
            }
        }
    }

    ColumnLayout {
        anchors.fill: parent
        spacing: 0

        Controls.ToolBar {
            Layout.fillWidth: true
            visible: galleryPage.playlistEditMode
            Accessible.name: qsTr("Playlist selection")
            contentItem: RowLayout {
                spacing: Kirigami.Units.smallSpacing
                Kirigami.Icon {
                    source: "document-edit-symbolic"
                    implicitWidth: Kirigami.Units.iconSizes.smallMedium
                    implicitHeight: implicitWidth
                }
                Controls.Label {
                    Layout.fillWidth: true
                    elide: Text.ElideRight
                    textFormat: Text.PlainText
                    text: qsTr("Editing “%1” · %2 in playlist. Click a wallpaper to add or remove it; Shift-click to do the same for a range.")
                        .arg(galleryPage.currentPlaylist).arg(galleryPage.playlistCount)
                }
                Controls.ToolButton {
                    text: qsTr("Select all")
                    icon.name: "edit-select-all-symbolic"
                    display: Controls.AbstractButton.TextBesideIcon
                    enabled: galleryPage.filterModel.count > 0
                    Accessible.name: qsTr("Add every wallpaper shown to the playlist")
                    Controls.ToolTip.visible: hovered
                    Controls.ToolTip.text: Accessible.name
                    onClicked: playlistController.addMany(galleryPage.currentPlaylist, galleryPage.filterModel.selectableIds())
                }
                Controls.ToolButton {
                    text: qsTr("Deselect all")
                    icon.name: "edit-select-none-symbolic"
                    display: Controls.AbstractButton.TextBesideIcon
                    enabled: galleryPage.filterModel.count > 0 && galleryPage.playlistCount > 0
                    Accessible.name: qsTr("Remove every wallpaper shown from the playlist")
                    Controls.ToolTip.visible: hovered
                    Controls.ToolTip.text: Accessible.name
                    onClicked: playlistController.removeMany(galleryPage.currentPlaylist, galleryPage.filterModel.selectableIds())
                }
            }
        }

        Kirigami.InlineMessage {
            Layout.fillWidth: true
            type: Kirigami.MessageType.Error
            // The activator's Failed banner is authoritative for a
            // daemon-down startup; showing both would stack two actions for
            // the same root cause.
            visible: catalogClient.state === CatalogClient.Error
                && daemonActivator.state !== DaemonActivator.Failed
            text: catalogClient.errorMessage
            actions: [
                Kirigami.Action {
                    text: qsTr("Try Again")
                    icon.name: "view-refresh-symbolic"
                    onTriggered: catalogClient.refresh()
                },
                Kirigami.Action {
                    text: qsTr("Start service")
                    icon.name: "system-run-symbolic"
                    // Belt-and-braces: whenever the daemon is not known to
                    // be up, the catalog error offers the activation action
                    // too, even if the activator never got a chance to run.
                    visible: daemonActivator.state !== DaemonActivator.Running
                    onTriggered: daemonActivator.activate()
                }
            ]
        }

        // The manager starts the daemon user service itself when its socket
        // is absent; these two messages cover the activation in progress and
        // the actionable failure state once the bounded attempts run out.
        Kirigami.InlineMessage {
            Layout.fillWidth: true
            type: Kirigami.MessageType.Information
            visible: daemonActivator.state === DaemonActivator.Activating
            text: daemonActivator.message
        }

        Kirigami.InlineMessage {
            Layout.fillWidth: true
            type: Kirigami.MessageType.Error
            visible: daemonActivator.state === DaemonActivator.Failed
            text: daemonActivator.message
            actions: [
                Kirigami.Action {
                    text: qsTr("Start service")
                    icon.name: "system-run-symbolic"
                    onTriggered: daemonActivator.activate()
                }
            ]
        }

        Kirigami.InlineMessage {
            Layout.fillWidth: true
            type: Kirigami.MessageType.Error
            visible: playlistController.errorMessage !== ""
            text: playlistController.errorMessage
        }

        Controls.Frame {
            Layout.fillWidth: true
            visible: playlistSelector.currentText !== ""
            Accessible.name: qsTr("Selected playlist playback settings")

            contentItem: ColumnLayout {
                spacing: Kirigami.Units.smallSpacing

                PlaylistPanel {
                    Layout.fillWidth: true
                    playlistName: playlistSelector.currentText
                }

                Flow {
                    Layout.fillWidth: true
                    Layout.preferredHeight: childrenRect.height
                    spacing: Kirigami.Units.largeSpacing

                    Controls.Label {
                        text: qsTr("Playlist settings")
                        font.bold: true
                    }
                    Controls.CheckBox {
                        text: qsTr("Shuffle")
                        checked: playlistController.shuffle(playlistSelector.currentText)
                        Accessible.name: qsTr("Shuffle selected playlist")
                        onToggled: playlistController.setShuffle(playlistSelector.currentText, checked)
                    }
                    Controls.CheckBox {
                        text: qsTr("Repeat")
                        checked: playlistController.repeat(playlistSelector.currentText)
                        Accessible.name: qsTr("Repeat selected playlist")
                        onToggled: playlistController.setRepeat(playlistSelector.currentText, checked)
                    }
                    Controls.Label { text: qsTr("Duration") }
                    Controls.SpinBox {
                        id: playlistDuration
                        from: 10
                        to: 86400
                        stepSize: 10
                        value: playlistController.durationSeconds(playlistSelector.currentText)
                        editable: true
                        Accessible.name: qsTr("Wallpaper duration in seconds")
                        Accessible.description: qsTr("Time before the playlist selects the next available wallpaper")
                        onValueModified: playlistController.setDurationSeconds(playlistSelector.currentText, value)
                    }
                    Controls.Label { text: qsTr("seconds") }
                    Controls.ComboBox {
                        id: playlistTransition
                        textRole: "label"
                        valueRole: "value"
                        model: [
                            { label: qsTr("No transition"), value: "none" },
                            { label: qsTr("Crossfade"), value: "crossfade" }
                        ]
                        currentIndex: playlistController.transition(playlistSelector.currentText) === "crossfade" ? 1 : 0
                        Accessible.name: qsTr("Playlist transition")
                        onActivated: playlistController.setTransition(playlistSelector.currentText, currentValue)
                    }
                    Controls.SpinBox {
                        from: 0
                        to: 10
                        value: playlistController.transitionSeconds(playlistSelector.currentText)
                        enabled: playlistTransition.currentValue === "crossfade"
                        Accessible.name: qsTr("Transition duration in seconds")
                        onValueModified: playlistController.setTransitionSeconds(playlistSelector.currentText, value)
                    }
                }
                Controls.Label {
                    // Single-wallpaper display assignment exists since BETA_M4b
                    // (the details pane Apply flow); playlist-to-display
                    // assignment is a later milestone.
                    text: qsTr("Playlist display assignment arrives in a later milestone")
                    opacity: 0.7
                }
            }
        }

        Kirigami.InlineMessage {
            Layout.fillWidth: true
            visible: catalogClient.changeHistory.length > 0
            type: Kirigami.MessageType.Information
            text: qsTr("Recent Workshop changes\n%1").arg(catalogClient.changeHistory.join("\n"))
            actions: [
                Kirigami.Action {
                    text: qsTr("Clear history")
                    icon.name: "edit-clear-history-symbolic"
                    onTriggered: catalogClient.clearHistory()
                }
            ]
        }

        Kirigami.InlineMessage {
            Layout.fillWidth: true
            visible: rendererStatus.quarantined
            type: Kirigami.MessageType.Error
            text: qsTr("Renderer quarantined wallpaper %1. %2")
                .arg(rendererStatus.wallpaperId)
                .arg(rendererStatus.detail !== "" ? rendererStatus.detail : qsTr("The last-known-good frame remains active."))
        }

        Kirigami.InlineMessage {
            Layout.fillWidth: true
            type: Kirigami.MessageType.Information
            visible: catalogClient.state === CatalogClient.Ready
            // BETA_M4b: applying is no longer alpha-gated; the daemon's apply
            // transaction is what the details pane drives, and every switch
            // is reversible from the same page.
            text: qsTr("Applying wallpapers is available for video, web, and scene content. Use Reset to image wallpaper on the wallpaper details page to switch back.")
            showCloseButton: true
        }

        Kirigami.InlineMessage {
            Layout.fillWidth: true
            visible: packageInstaller.state !== PackageInstaller.Installed
            type: packageInstaller.state === PackageInstaller.Failed
                ? Kirigami.MessageType.Error : Kirigami.MessageType.Warning
            text: packageInstaller.message
            actions: [
                Kirigami.Action {
                    text: qsTr("Install display bridge")
                    icon.name: "install-symbolic"
                    visible: packageSource !== ""
                        && packageInstaller.state !== PackageInstaller.SafeMode
                    onTriggered: packageInstaller.installFrom(packageSource)
                },
                Kirigami.Action {
                    text: qsTr("Leave safe mode")
                    icon.name: "dialog-ok-apply-symbolic"
                    visible: packageInstaller.state === PackageInstaller.SafeMode
                    onTriggered: packageInstaller.leaveSafeMode()
                }
            ]
        }

        Kirigami.InlineMessage {
            Layout.fillWidth: true
            visible: catalogClient.changeMessage !== ""
            type: Kirigami.MessageType.Information
            text: catalogClient.changeMessage
            actions: [
                Kirigami.Action {
                    text: qsTr("Rescan now")
                    icon.name: "view-refresh-symbolic"
                    onTriggered: catalogClient.rescan()
                },
                Kirigami.Action {
                    text: qsTr("Dismiss")
                    icon.name: "dialog-close-symbolic"
                    onTriggered: catalogClient.dismissChange()
                }
            ]
        }

        RowLayout {
            Layout.fillWidth: true
            Layout.margins: Kirigami.Units.largeSpacing
            spacing: Kirigami.Units.largeSpacing

            Kirigami.Heading {
                text: galleryPage.workshopView
                    ? qsTr("%1 subscribed").arg(catalogStats.subscribedCount)
                    : qsTr("%1 installed").arg(catalogStats.totalCount)
                level: 2
            }
            Controls.Label { visible: !galleryPage.workshopView; text: qsTr("%1 scenes").arg(catalogStats.sceneCount) }
            Controls.Label { visible: !galleryPage.workshopView; text: qsTr("%1 videos").arg(catalogStats.videoCount) }
            Controls.Label { visible: !galleryPage.workshopView; text: qsTr("%1 web").arg(catalogStats.webCount) }
            Controls.Label {
                visible: catalogStats.missingCount > 0
                text: qsTr("%1 awaiting download").arg(catalogStats.missingCount)
            }
            Controls.Label {
                visible: catalogStats.downloadingCount > 0
                text: qsTr("%1 downloading").arg(catalogStats.downloadingCount)
            }
            Kirigami.Icon {
                visible: catalogStats.updateAvailableCount > 0
                implicitWidth: Kirigami.Units.iconSizes.small
                implicitHeight: Kirigami.Units.iconSizes.small
                source: "update-low-symbolic"
                Accessible.ignored: true
            }
            Controls.Label {
                visible: catalogStats.updateAvailableCount > 0
                text: qsTr("%1 update(s) available").arg(catalogStats.updateAvailableCount)
                Accessible.name: text
            }
            Controls.Label {
                visible: catalogStats.issueCount > 0
                text: qsTr("%1 need attention").arg(catalogStats.issueCount)
                Accessible.name: text
            }
            Item { Layout.fillWidth: true }
            Controls.Label {
                text: qsTr("Showing %1").arg(galleryPage.filterModel.count)
                opacity: 0.75
            }
        }

        Controls.SplitView {
            Layout.fillWidth: true
            Layout.fillHeight: true

            Item {
                Controls.SplitView.fillWidth: true
                Controls.SplitView.minimumWidth: Kirigami.Units.gridUnit * 24

                CardGrid {
                    id: grid
                    anchors.fill: parent
                    anchors.margins: Kirigami.Units.largeSpacing
                    model: galleryPage.filterModel
                    cellWidth: Math.max(Kirigami.Units.gridUnit * 13, width / Math.max(1, Math.floor(width / (Kirigami.Units.gridUnit * 13))))
                    // 16:9 artwork plus the title and one state line.
                    cellHeight: cellWidth * 9 / 16 + Kirigami.Units.gridUnit * 3
                    reuseItems: true
                    Accessible.name: qsTr("Wallpapers")

                    delegate: WallpaperCard {
                        // The view initializes the card's required properties
                        // from the model roles directly. On Qt 6.11
                        // re-declaring them here shadows the component's own
                        // properties, leaving them unset, so every card
                        // failed to instantiate and the gallery stayed empty.
                        cellWidth: grid.cellWidth
                        cellHeight: grid.cellHeight
                        workshopView: galleryPage.workshopView
                        selectionMode: galleryPage.playlistEditMode
                        playlistMembers: galleryPage.playlistMembers
                        onPlaylistToggleRequested: (workshopId, extendRange) => galleryPage.togglePlaylist(workshopId, extendRange)
                    }

                    Kirigami.PlaceholderMessage {
                        anchors.centerIn: parent
                        width: Math.min(parent.width - Kirigami.Units.gridUnit * 2, Kirigami.Units.gridUnit * 28)
                        visible: catalogClient.state === CatalogClient.Loading || (catalogClient.state === CatalogClient.Ready && galleryPage.filterModel.count === 0)
                        text: catalogClient.state === CatalogClient.Loading ? qsTr("Scanning installed wallpapers…") : qsTr("No matching wallpapers")
                        explanation: catalogClient.state === CatalogClient.Loading ? qsTr("Workshop metadata is parsed by the isolated service.") : galleryPage.emptyExplanation
                        icon.name: catalogClient.state === CatalogClient.Loading ? "view-refresh-symbolic" : "edit-find-symbolic"
                    }
                }
            }

            WallpaperDetail {
                id: detailsPane
                Controls.SplitView.preferredWidth: Kirigami.Units.gridUnit * 20
                Controls.SplitView.minimumWidth: Kirigami.Units.gridUnit * 16
                // Qt 6.11 dropped the bare `window` identifier; use the
                // Window attached property (null until the page is attached).
                detailsVisible: Window.window !== null
                    && Window.window.width >= Kirigami.Units.gridUnit * 48
                activePlaylistName: playlistSelector.currentText
            }
        }
    }
}
