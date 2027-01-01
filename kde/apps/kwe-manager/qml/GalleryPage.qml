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

// One gallery destination: the Library shows every indexed item, the
// Workshop's Subscribed view only subscribed items (installed, downloading,
// or awaiting download). Both share the card and details components.
Kirigami.Page {
    id: galleryPage

    required property var filterModel
    required property bool workshopView
    // Wide window: the details of the selected wallpaper sit beside the
    // grid. Otherwise the window shows them as a page of their own.
    required property bool detailsBeside

    // The user is done choosing the playlist's wallpapers.
    signal editingFinished(string playlistName)
    // The empty Subscribed view sends people to the Workshop browser.
    signal browseRequested()
    // The menu's way to the light selection and the white temperature.
    signal lightSettingsRequested()

    // Playlist edit mode: cards show a checkbox and activating one toggles
    // membership in `currentPlaylist`. Entered only through beginEditing().
    // `playlistMembers` is the reactive copy of the playlist's entries the
    // cards bind to.
    property bool playlistEditMode: false
    property string currentPlaylist: ""
    property var playlistMembers: ({})
    property int playlistCount: 0
    // Extending a range applies the state the last plain activation produced
    // to every shown card between the two.
    property string rangeAnchorId: ""
    property bool rangeAnchorAdded: true

    readonly property bool scanning: catalogClient.state === CatalogClient.Loading
    readonly property bool filtersActive: filterModel.searchText.trim() !== ""
        || filterModel.kindFilter !== "all" || filterModel.favoritesOnly
        || filterModel.playlistFilter !== "all"
    // Everything this view could show, before search and filters.
    readonly property int viewTotal: workshopView
        ? catalogStats.subscribedCount + catalogStats.missingCount + catalogStats.downloadingCount
        : catalogStats.totalCount

    function syncPlaylist() {
        if (currentPlaylist !== "" && playlistController.names.indexOf(currentPlaylist) < 0) {
            // Deleted by another client while it was being edited.
            stopEditing()
            return
        }
        const entries = currentPlaylist !== "" ? playlistController.entries(currentPlaylist) : []
        const members = {}
        for (const id of entries)
            members[id] = true
        playlistMembers = members
        playlistCount = entries.length
        filterModel.playlistIds = entries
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

    // Choose the wallpapers of an existing playlist (Playlists page, or
    // right after creating one).
    function beginEditing(name) {
        if (playlistController.editableNames.indexOf(name) < 0)
            return
        clearSelection()
        rangeAnchorId = ""
        filterModel.playlistFilter = "all"
        currentPlaylist = name
        syncPlaylist()
        playlistEditMode = true
        Qt.callLater(focusGrid)
    }

    function stopEditing() {
        playlistEditMode = false
        currentPlaylist = ""
        rangeAnchorId = ""
        // No control for this filter exists outside edit mode.
        filterModel.playlistFilter = "all"
        syncPlaylist()
    }

    function finishEditing() {
        const name = currentPlaylist
        stopEditing()
        editingFinished(name)
    }

    function clearFilters() {
        searchField.clear()
        typeBox.currentIndex = 0
        filterModel.favoritesOnly = false
        filterModel.playlistFilter = "all"
        // The button that called this has just disappeared.
        Qt.callLater(focusGrid)
    }

    function clearSelection() {
        WallpaperSelection.clear()
    }

    function focusGrid() {
        if (galleryPage.visible)
            grid.forceActiveFocus(Qt.OtherFocusReason)
    }

    Component.onCompleted: syncPlaylist()

    Connections {
        target: playlistController
        function onChanged() { galleryPage.syncPlaylist() }
    }

    Shortcut {
        sequences: [StandardKey.Cancel]
        enabled: galleryPage.playlistEditMode && galleryPage.visible
        onActivated: galleryPage.finishEditing()
    }

    padding: 0

    header: Controls.ToolBar {
        id: toolBar
        contentItem: GridLayout {
            // The search field gets its own row as soon as the other
            // controls would squeeze it (narrow window, large text).
            readonly property bool stacked: toolBar.availableWidth
                < filterRow.implicitWidth + columnSpacing + Kirigami.Units.gridUnit * 14
            columns: stacked ? 1 : 2
            columnSpacing: Kirigami.Units.smallSpacing
            rowSpacing: Kirigami.Units.smallSpacing

            Kirigami.SearchField {
                id: searchField
                Layout.fillWidth: true
                Layout.maximumWidth: parent.stacked ? -1 : Kirigami.Units.gridUnit * 28
                placeholderText: qsTr("Search title or Workshop ID…")
                Accessible.name: qsTr("Search wallpapers")
                onTextChanged: galleryPage.filterModel.searchText = text
            }

            RowLayout {
                id: filterRow
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing

                Controls.ComboBox {
                    id: typeBox
                    textRole: "label"
                    valueRole: "value"
                    Accessible.name: qsTr("Wallpaper type: %1").arg(displayText)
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
                    // The closed box says what it does, not only its value.
                    displayText: qsTr("Sort: %1").arg(currentText)
                    implicitContentWidthPolicy: Controls.ComboBox.ContentItemImplicitWidth
                    Accessible.name: displayText
                    model: [
                        { label: qsTr("Title"), value: "title" },
                        { label: qsTr("Type"), value: "kind" }
                    ]
                    onCurrentValueChanged: galleryPage.filterModel.sortMode = currentValue
                }

                Controls.ToolButton {
                    text: qsTr("Favorites")
                    icon.name: "starred-symbolic"
                    display: Controls.AbstractButton.TextBesideIcon
                    checkable: true
                    checked: galleryPage.filterModel.favoritesOnly
                    Accessible.description: qsTr("Show only favorite wallpapers")
                    onToggled: galleryPage.filterModel.favoritesOnly = checked
                }

                Item { Layout.fillWidth: true }

                IconButton {
                    id: moreButton
                    objectName: "galleryMoreButton"
                    text: qsTr("More")
                    icon.name: "overflow-menu-symbolic"
                    down: pressed || moreMenu.visible
                    Accessible.role: Accessible.ButtonMenu
                    onClicked: moreMenu.popup(moreButton, 0, moreButton.height)

                    Controls.Menu {
                        id: moreMenu
                        objectName: "galleryMoreMenu"

                        // Same rule as the Lighting tab: only while LED
                        // sync is on. Both act on the lights chosen in
                        // Settings, and turn each other off.
                        readonly property bool lighting: ledSync.support === "ready" && ledSync.enabled
                        readonly property bool lightsChosen: ledSync.whiteDevices.length > 0

                        // The shortcut may have changed the state meanwhile.
                        onAboutToShow: ledSync.refresh()

                        Controls.MenuItem {
                            objectName: "whiteLightItem"
                            text: qsTr("White Light")
                            checkable: true
                            checked: ledSync.whiteLight
                            visible: moreMenu.lighting
                            height: visible ? implicitHeight : 0
                            enabled: moreMenu.lightsChosen || checked
                            Accessible.description: qsTr("Hold the selected lights white at full brightness")
                            onToggled: ledSync.setWhiteLight(checked)
                        }
                        Controls.MenuItem {
                            objectName: "fullBrightnessItem"
                            text: qsTr("Full Brightness")
                            checkable: true
                            checked: ledSync.fullBrightness
                            visible: moreMenu.lighting
                            height: visible ? implicitHeight : 0
                            enabled: moreMenu.lightsChosen || checked
                            Accessible.description: qsTr("Show the wallpaper’s colors at full brightness on the selected lights")
                            onToggled: ledSync.setFullBrightness(checked)
                        }
                        Controls.MenuItem {
                            objectName: "lightSettingsItem"
                            text: moreMenu.lightsChosen ? qsTr("Light Settings…") : qsTr("Choose Lights…")
                            icon.name: "configure-symbolic"
                            visible: moreMenu.lighting
                            height: visible ? implicitHeight : 0
                            onTriggered: galleryPage.lightSettingsRequested()
                        }
                        Controls.MenuSeparator {
                            visible: moreMenu.lighting
                            height: visible ? implicitHeight : 0
                        }
                        Controls.MenuItem {
                            text: qsTr("Rescan")
                            icon.name: "view-refresh-symbolic"
                            enabled: !galleryPage.scanning
                            Accessible.description: qsTr("Look for new, changed and removed wallpapers in the Steam Workshop folders")
                            onTriggered: catalogClient.rescan()
                        }
                        Controls.MenuItem {
                            text: qsTr("Recent Changes…")
                            icon.name: "view-history-symbolic"
                            visible: catalogClient.changeHistory.length > 0
                            height: visible ? implicitHeight : 0
                            onTriggered: historyDialog.open()
                        }
                        Controls.MenuItem {
                            readonly property bool inSafeMode: packageInstaller.state === PackageInstaller.SafeMode
                            text: inSafeMode ? qsTr("Leave Safe Mode") : qsTr("Safe Mode")
                            icon.name: "security-high-symbolic"
                            // Only a package in the user's own folder can be
                            // switched off, so there is nothing to offer for
                            // a system-wide one.
                            visible: inSafeMode
                                || (packageInstaller.state === PackageInstaller.Installed
                                    && packageInstaller.userPackagePresent)
                            height: visible ? implicitHeight : 0
                            onTriggered: inSafeMode
                                ? packageInstaller.leaveSafeMode() : packageInstaller.enterSafeMode()
                        }
                    }
                }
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
            contentItem: ColumnLayout {
                spacing: Kirigami.Units.smallSpacing

                RowLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.smallSpacing
                    Kirigami.Icon {
                        source: "document-edit-symbolic"
                        implicitWidth: Kirigami.Units.iconSizes.smallMedium
                        implicitHeight: implicitWidth
                        Accessible.ignored: true
                    }
                    Controls.Label {
                        Layout.fillWidth: true
                        wrapMode: Text.Wrap
                        textFormat: Text.PlainText
                        text: qsTr("Choosing wallpapers for “%1”: %2 in the playlist")
                            .arg(galleryPage.currentPlaylist).arg(galleryPage.playlistCount)
                    }
                    Controls.Button {
                        text: qsTr("Done")
                        icon.name: "dialog-ok-apply-symbolic"
                        highlighted: true
                        // The desktop style draws the accent from this, not from `highlighted`.
                        Accessible.defaultButton: true
                        Accessible.description: qsTr("Finish and return to the playlist")
                        onClicked: galleryPage.finishEditing()
                    }
                }

                Flow {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.largeSpacing

                    Row {
                        spacing: Kirigami.Units.smallSpacing
                        Controls.ToolButton {
                            id: selectAllButton
                            text: qsTr("Select All")
                            icon.name: "edit-select-all-symbolic"
                            display: Controls.AbstractButton.TextBesideIcon
                            enabled: galleryPage.filterModel.count > 0
                            Accessible.description: qsTr("Add every wallpaper shown to the playlist")
                            Controls.ToolTip.visible: hovered || visualFocus
                            Controls.ToolTip.text: Accessible.description
                            onClicked: playlistController.addMany(galleryPage.currentPlaylist, galleryPage.filterModel.selectableIds())
                        }
                        Controls.ToolButton {
                            text: qsTr("Deselect All")
                            icon.name: "edit-select-none-symbolic"
                            display: Controls.AbstractButton.TextBesideIcon
                            enabled: galleryPage.filterModel.count > 0 && galleryPage.playlistCount > 0
                            Accessible.description: qsTr("Remove every wallpaper shown from the playlist")
                            Controls.ToolTip.visible: hovered || visualFocus
                            Controls.ToolTip.text: Accessible.description
                            onClicked: playlistController.removeMany(galleryPage.currentPlaylist, galleryPage.filterModel.selectableIds())
                        }
                    }
                    Controls.ButtonGroup { id: membershipGroup }
                    Row {
                        spacing: Kirigami.Units.smallSpacing
                        Repeater {
                            model: [
                                { label: qsTr("All"), value: "all" },
                                { label: qsTr("In Playlist"), value: "in" },
                                { label: qsTr("Not in Playlist"), value: "out" }
                            ]
                            delegate: Controls.ToolButton {
                                required property var modelData
                                text: modelData.label
                                checkable: true
                                implicitHeight: selectAllButton.implicitHeight
                                checked: galleryPage.filterModel.playlistFilter === modelData.value
                                Controls.ButtonGroup.group: membershipGroup
                                Accessible.role: Accessible.RadioButton
                                onToggled: {
                                    if (checked)
                                        galleryPage.filterModel.playlistFilter = modelData.value
                                }
                            }
                        }
                    }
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
                    text: qsTr("Start Service")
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
                    text: qsTr("Start Service")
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

        // A light switch of the More menu that was refused.
        Kirigami.InlineMessage {
            Layout.fillWidth: true
            type: Kirigami.MessageType.Warning
            visible: ledSync.support === "ready" && ledSync.errorMessage !== ""
            text: ledSync.errorMessage
        }

        // docs/UX_DESIGN.md "Recovery": what happened in plain words, the
        // renderer's own report only on request.
        Kirigami.InlineMessage {
            id: quarantineMessage
            property bool detailShown: false
            readonly property var item: catalogStats.totalCount >= 0
                ? catalogStats.itemById(rendererStatus.wallpaperId) : ({})
            // Workshop titles are untrusted and this label detects rich
            // text; without angle brackets it cannot find any.
            readonly property string wallpaperTitle: String(item.title ?? "").replace(/[<>]/g, "")
            readonly property string rawDetail: rendererStatus.detail.replace(/[<>]/g, "")

            Layout.fillWidth: true
            visible: rendererStatus.quarantined
            type: Kirigami.MessageType.Error
            text: {
                const message = qsTr("“%1” was stopped because it kept failing. The last picture that worked stays on the desktop.")
                    .arg(wallpaperTitle)
                return detailShown && rawDetail !== "" ? message + "\n" + rawDetail : message
            }
            actions: [
                Kirigami.Action {
                    text: quarantineMessage.detailShown ? qsTr("Hide Details") : qsTr("Details")
                    icon.name: "documentinfo-symbolic"
                    visible: rendererStatus.detail !== ""
                    onTriggered: quarantineMessage.detailShown = !quarantineMessage.detailShown
                }
            ]
        }

        Kirigami.InlineMessage {
            Layout.fillWidth: true
            visible: packageInstaller.state !== PackageInstaller.Installed
            type: packageInstaller.state === PackageInstaller.Failed
                ? Kirigami.MessageType.Error : Kirigami.MessageType.Warning
            text: packageInstaller.message
            actions: [
                Kirigami.Action {
                    text: qsTr("Install Display Bridge")
                    icon.name: "install-symbolic"
                    visible: packageSource !== ""
                        && packageInstaller.state !== PackageInstaller.SafeMode
                    onTriggered: packageInstaller.installFrom(packageSource)
                },
                Kirigami.Action {
                    text: qsTr("Leave Safe Mode")
                    icon.name: "security-high-symbolic"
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
                    text: qsTr("Rescan Now")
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

        // One quiet line. "showing" appears only while something is filtered
        // out, so the numbers cannot contradict each other.
        Flow {
            Layout.fillWidth: true
            Layout.leftMargin: Kirigami.Units.largeSpacing * 2
            Layout.rightMargin: Kirigami.Units.largeSpacing * 2
            Layout.topMargin: Kirigami.Units.largeSpacing
            visible: galleryPage.viewTotal > 0
            spacing: Kirigami.Units.largeSpacing

            SecondaryLabel {
                text: {
                    const parts = [qsTr("%n wallpaper(s)", "", galleryPage.viewTotal)]
                    if (galleryPage.filtersActive)
                        parts.push(qsTr("showing %1").arg(galleryPage.filterModel.count))
                    if (catalogStats.downloadingCount > 0)
                        parts.push(qsTr("%1 downloading").arg(catalogStats.downloadingCount))
                    if (catalogStats.missingCount > 0)
                        parts.push(qsTr("%1 awaiting download").arg(catalogStats.missingCount))
                    if (galleryPage.scanning)
                        parts.push(qsTr("scanning…"))
                    return parts.join(" · ")
                }
            }
            RowLayout {
                visible: catalogStats.updateAvailableCount > 0
                spacing: Kirigami.Units.smallSpacing
                Kirigami.Icon {
                    implicitWidth: Kirigami.Units.iconSizes.small
                    implicitHeight: Kirigami.Units.iconSizes.small
                    source: "update-low-symbolic"
                    Accessible.ignored: true
                }
                SecondaryLabel {
                    text: qsTr("%n update(s) available", "", catalogStats.updateAvailableCount)
                }
            }
            RowLayout {
                // The count covers the whole catalog, so it is shown only
                // where the whole catalog is.
                visible: !galleryPage.workshopView && catalogStats.issueCount > 0
                spacing: Kirigami.Units.smallSpacing
                Kirigami.Icon {
                    implicitWidth: Kirigami.Units.iconSizes.small
                    implicitHeight: Kirigami.Units.iconSizes.small
                    source: "data-warning-symbolic"
                    Accessible.ignored: true
                }
                SecondaryLabel {
                    text: qsTr("%n need(s) attention", "", catalogStats.issueCount)
                }
            }
        }

        Controls.SplitView {
            Layout.fillWidth: true
            Layout.fillHeight: true

            // Esc in the grid or in the details closes the details.
            Keys.onEscapePressed: event => {
                event.accepted = detailsPane.visible
                if (detailsPane.visible) {
                    galleryPage.clearSelection()
                    galleryPage.focusGrid()
                }
            }

            Item {
                Controls.SplitView.fillWidth: true
                Controls.SplitView.minimumWidth: Kirigami.Units.gridUnit * 24

                CardGrid {
                    id: grid
                    anchors.fill: parent
                    anchors.margins: Kirigami.Units.largeSpacing
                    // Nothing to focus while a placeholder is showing.
                    activeFocusOnTab: count > 0
                    model: galleryPage.filterModel
                    cellWidth: Math.max(Kirigami.Units.gridUnit * 13, width / Math.max(1, Math.floor(width / (Kirigami.Units.gridUnit * 13))))
                    // 16:9 artwork plus the title and one state line.
                    cellHeight: cellWidth * 9 / 16 + Kirigami.Units.gridUnit * 3
                    reuseItems: true
                    Accessible.name: qsTr("Wallpapers")
                    // The columns change when the details open or close; keep
                    // the chosen card on screen.
                    onCellWidthChanged: Qt.callLater(keepCurrentVisible)
                    function keepCurrentVisible() {
                        if (activeFocus && currentIndex >= 0)
                            positionViewAtIndex(currentIndex, GridView.Contain)
                    }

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
                }

                Kirigami.LoadingPlaceholder {
                    anchors.centerIn: parent
                    width: Math.min(parent.width - Kirigami.Units.gridUnit * 2, Kirigami.Units.gridUnit * 28)
                    // A rescan keeps the cards on screen; the summary line
                    // says that it is running.
                    visible: galleryPage.scanning && galleryPage.viewTotal === 0
                    text: qsTr("Scanning wallpapers…")
                }

                Kirigami.PlaceholderMessage {
                    anchors.centerIn: parent
                    width: Math.min(parent.width - Kirigami.Units.gridUnit * 2, Kirigami.Units.gridUnit * 28)
                    visible: catalogClient.state === CatalogClient.Ready && grid.count === 0
                    icon.name: galleryPage.filtersActive ? "edit-find-symbolic"
                        : galleryPage.workshopView ? "folder-download-symbolic"
                        : "preferences-desktop-wallpaper-symbolic"
                    text: galleryPage.filtersActive ? qsTr("No matching wallpapers")
                        : galleryPage.workshopView ? qsTr("No subscribed wallpapers")
                        : qsTr("No wallpapers installed")
                    explanation: galleryPage.filtersActive
                        ? qsTr("The search or filters hide every wallpaper here.")
                        : galleryPage.workshopView
                            ? qsTr("Wallpapers you subscribe to in the Steam Workshop appear here.")
                            : qsTr("Subscribe to wallpapers in the Steam Workshop. If some are already installed, rescan the Steam folders.")
                    helpfulAction: galleryPage.filtersActive ? clearFiltersAction
                        : galleryPage.workshopView ? browseAction : rescanAction
                }
                Kirigami.Action {
                    id: clearFiltersAction
                    text: qsTr("Clear Filters")
                    icon.name: "edit-clear-all-symbolic"
                    onTriggered: galleryPage.clearFilters()
                }
                Kirigami.Action {
                    id: browseAction
                    text: qsTr("Browse Workshop")
                    icon.name: "internet-services-symbolic"
                    onTriggered: galleryPage.browseRequested()
                }
                Kirigami.Action {
                    id: rescanAction
                    text: qsTr("Rescan")
                    icon.name: "view-refresh-symbolic"
                    onTriggered: catalogClient.rescan()
                }
            }

            // Present only while something is selected: the artwork has the
            // full width otherwise.
            ColumnLayout {
                id: detailsPane
                Controls.SplitView.preferredWidth: Kirigami.Units.gridUnit * 20
                Controls.SplitView.minimumWidth: Kirigami.Units.gridUnit * 16
                visible: galleryPage.detailsBeside && WallpaperSelection.selectedId !== ""
                spacing: 0

                RowLayout {
                    Layout.fillWidth: true
                    Layout.leftMargin: Kirigami.Units.largeSpacing
                    Layout.rightMargin: Kirigami.Units.smallSpacing
                    Layout.topMargin: Kirigami.Units.smallSpacing
                    Kirigami.Heading {
                        Layout.fillWidth: true
                        level: 4
                        text: qsTr("Details")
                    }
                    IconButton {
                        text: qsTr("Close Details")
                        icon.name: "dialog-close-symbolic"
                        onClicked: {
                            galleryPage.clearSelection()
                            galleryPage.focusGrid()
                        }
                    }
                }
                WallpaperDetail {
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    detailsVisible: detailsPane.visible
                }
            }
        }
    }

    Kirigami.PromptDialog {
        id: historyDialog
        title: qsTr("Recent Changes")
        preferredWidth: Kirigami.Units.gridUnit * 26
        standardButtons: Controls.Dialog.Close
        customFooterActions: [
            Kirigami.Action {
                text: qsTr("Clear History")
                icon.name: "edit-clear-history-symbolic"
                onTriggered: {
                    catalogClient.clearHistory()
                    historyDialog.close()
                }
            }
        ]
        Controls.Label {
            Layout.fillWidth: true
            text: catalogClient.changeHistory.join("\n")
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
        }
    }
}
