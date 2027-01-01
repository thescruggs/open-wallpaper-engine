// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import QtQuick.Window
import org.kde.kirigami as Kirigami

// Playback control, settings and entries of one playlist (Playlists page).
// The daemon owns the playback session (playlist.activate/status); edits go
// through playlistController, which persists them via playlist.put and
// re-syncs from the daemon's authoritative list.
Flickable {
    id: panel

    required property string playlistName

    signal addWallpapersRequested()

    // The controller's getters are plain invokables, so their values are
    // re-read explicitly on every controller change instead of relying on a
    // binding dependency that does not exist.
    property var entryIds: []
    property bool shuffleOn: false
    property bool repeatOn: true
    property int durationSeconds: 300
    property string transition: "none"
    property int transitionSeconds: 0
    // The daemon's "All" playlist: its entries follow the library, so only
    // the playback settings can be changed here.
    property bool builtIn: false

    // Set while an entry is dragged: the list on screen is ahead of the
    // controller until the entry is dropped.
    property bool dragging: false

    readonly property bool hasEntries: entryIds.length > 0
    readonly property bool isActive: playlistController.playing
        && playlistController.activeName === panel.playlistName

    // Entries that will be skipped. The daemon says so for the playlist it
    // is playing; for any other the catalog tells what it can in advance.
    readonly property int skippedCount: {
        if (panel.isActive)
            return playlistController.unavailableIds.length
        if (catalogStats.totalCount === 0)
            return 0
        return panel.entryIds.filter(id => !panel.playable(catalogStats.itemById(id))).length
    }

    // The daemon's rule for what a playlist can play.
    function playable(item) {
        return item.found && item.kind !== "invalid"
            && (item.workshopState === "local" || item.workshopState === "subscribed_installed")
    }

    function reload() {
        const name = panel.playlistName
        panel.entryIds = name !== "" ? playlistController.entries(name) : []
        panel.builtIn = name !== "" && playlistController.isBuiltIn(name)
        panel.shuffleOn = playlistController.shuffle(name)
        panel.repeatOn = playlistController.repeat(name)
        panel.durationSeconds = playlistController.durationSeconds(name)
        panel.transition = playlistController.transition(name)
        panel.transitionSeconds = playlistController.transitionSeconds(name)
        if (!panel.dragging)
            panel.syncModel(entryModel, panel.entryIds)
    }

    // Brings a ListModel to `values` with the fewest removes, moves and
    // inserts, so rows that stay keep their delegate and with it the
    // keyboard focus. (Assigning a new array would rebuild every row.)
    function syncModel(model, values) {
        const wanted = {}
        for (const value of values)
            wanted[value] = true
        for (let i = model.count - 1; i >= 0; --i) {
            if (wanted[model.get(i).value] !== true)
                model.remove(i)
        }
        for (let i = 0; i < values.length; ++i) {
            if (i < model.count && model.get(i).value === values[i])
                continue
            let from = i + 1
            while (from < model.count && model.get(from).value !== values[i])
                ++from
            if (from < model.count)
                model.move(from, i, 1)
            else
                model.insert(i, { value: values[i] })
        }
    }

    function moveEntry(from, to) {
        if (panel.builtIn || to < 0 || to >= entryModel.count)
            return
        entryList.currentIndex = from
        playlistController.moveEntry(panel.playlistName, from, to)
        // The list's current row follows the moved entry.
        entryList.currentIndex = to
        entryList.positionViewAtIndex(to, ListView.Contain)
    }

    function removeEntry(index) {
        if (panel.builtIn)
            return
        const id = entryModel.get(index).value
        playlistController.removeEntry(panel.playlistName, id)
        if (entryModel.count > 0) {
            entryList.currentIndex = Math.min(index, entryModel.count - 1)
            entryList.forceActiveFocus(Qt.OtherFocusReason)
        } else {
            addButton.forceActiveFocus(Qt.OtherFocusReason)
        }
    }

    // One daemon write per drag, whatever the number of rows it crossed.
    function commitDrag() {
        panel.dragging = false
        const to = entryList.currentIndex
        const from = to >= 0 ? panel.entryIds.indexOf(entryModel.get(to).value) : -1
        if (from >= 0 && from !== to)
            playlistController.moveEntry(panel.playlistName, from, to)
        else
            panel.reload()
        entryList.forceActiveFocus(Qt.MouseFocusReason)
    }

    function formatRemaining(seconds) {
        const minutes = Math.floor(seconds / 60)
        return minutes > 0 ? qsTr("%1 min %2 s").arg(minutes).arg(seconds % 60)
                           : qsTr("%1 s").arg(seconds)
    }

    onPlaylistNameChanged: {
        panel.reload()
        entryList.currentIndex = entryModel.count > 0 ? 0 : -1
        panel.contentY = 0
    }
    Component.onCompleted: panel.reload()

    Connections {
        target: playlistController
        function onChanged() { panel.reload() }
    }

    ListModel { id: entryModel }

    clip: true
    boundsBehavior: Flickable.StopAtBounds
    contentWidth: width
    // The entry list takes the height that is left and scrolls by itself;
    // the panel scrolls as a whole only when the window is too short.
    contentHeight: Math.max(height, column.implicitHeight + column.anchors.margins * 2)
    interactive: contentHeight > height
    Controls.ScrollBar.vertical: Controls.ScrollBar { id: panelScrollBar }

    // A control reached by Tab below the fold is scrolled into view.
    Connections {
        target: panel.Window.window
        function onActiveFocusItemChanged() {
            const item = panel.Window.activeFocusItem
            for (let parent = item; parent; parent = parent.parent) {
                if (parent !== column)
                    continue
                // A list row counts as the list's visible part.
                const shown = entryList.activeFocus ? entryList : item
                const top = shown.mapToItem(panel.contentItem, 0, 0).y
                const margin = Kirigami.Units.largeSpacing
                if (top - margin < panel.contentY)
                    panel.contentY = Math.max(0, top - margin)
                else if (top + shown.height + margin > panel.contentY + panel.height)
                    panel.contentY = Math.min(top - margin,
                        panel.contentHeight - panel.height, top + shown.height + margin - panel.height)
                return
            }
        }
    }

    ColumnLayout {
        id: column
        anchors.fill: parent
        anchors.margins: Kirigami.Units.largeSpacing
        anchors.rightMargin: Kirigami.Units.largeSpacing
            + (panel.interactive ? panelScrollBar.width : 0)
        spacing: Kirigami.Units.largeSpacing

        ColumnLayout {
            Layout.fillWidth: true
            spacing: Kirigami.Units.smallSpacing

            Kirigami.Heading {
                Layout.fillWidth: true
                level: 2
                text: panel.playlistName
                textFormat: Text.PlainText
                wrapMode: Text.Wrap
            }
            Controls.Label {
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                textFormat: Text.PlainText
                text: {
                    if (!panel.isActive)
                        return playlistController.playing
                            ? qsTr("Not playing. “%1” is playing now.").arg(playlistController.activeName)
                            : qsTr("Not playing")
                    if (playlistController.playbackState === "no_eligible")
                        return qsTr("Playing, but none of its wallpapers can be shown.")
                    if (playlistController.playbackState === "exhausted")
                        return qsTr("Finished. Repeat is off.")
                    const current = catalogStats.totalCount >= 0
                        ? catalogStats.itemById(playlistController.nowPlayingId).title : ""
                    if (playlistController.playbackState === "paused")
                        return qsTr("Paused on “%1”").arg(current)
                    return playlistController.remainingSeconds >= 0
                        ? qsTr("Showing “%1”. Next change in %2.").arg(current)
                            .arg(panel.formatRemaining(playlistController.remainingSeconds))
                        : qsTr("Showing “%1”").arg(current)
                }
            }
            RowLayout {
                Layout.fillWidth: true
                Layout.topMargin: Kirigami.Units.smallSpacing
                spacing: Kirigami.Units.smallSpacing

                // One control, so the focus stays when the state flips.
                Controls.Button {
                    objectName: "playButton"
                    text: panel.isActive ? qsTr("Stop") : qsTr("Play")
                    icon.name: panel.isActive ? "media-playback-stop-symbolic"
                                              : "media-playback-start-symbolic"
                    // Nothing to play: the placeholder below says so, and its
                    // button is the action to take.
                    enabled: panel.isActive || panel.hasEntries
                    highlighted: enabled
                    // The desktop style draws the accent from this, not from `highlighted`.
                    Accessible.defaultButton: enabled
                    onClicked: panel.isActive ? playlistController.stop()
                                              : playlistController.play(panel.playlistName)
                }
                Controls.Button {
                    id: addButton
                    visible: !panel.builtIn
                    text: qsTr("Add Wallpapers…")
                    icon.name: "list-add-symbolic"
                    highlighted: !panel.hasEntries && !panel.isActive
                    // The desktop style draws the accent from this, not from `highlighted`.
                    Accessible.defaultButton: !panel.hasEntries && !panel.isActive
                    onClicked: panel.addWallpapersRequested()
                }
                Item { Layout.fillWidth: true }
                Controls.ToolButton {
                    visible: !panel.builtIn
                    text: qsTr("Delete Playlist…")
                    icon.name: "edit-delete-symbolic"
                    display: panel.width < Kirigami.Units.gridUnit * 30
                        ? Controls.AbstractButton.IconOnly : Controls.AbstractButton.TextBesideIcon
                    Controls.ToolTip.visible: display === Controls.AbstractButton.IconOnly
                        && (hovered || visualFocus)
                    Controls.ToolTip.text: text
                    onClicked: confirmDeleteDialog.open()
                }
            }
        }

        Kirigami.FormLayout {
            Layout.fillWidth: true

            Controls.CheckBox {
                Kirigami.FormData.label: qsTr("Order:")
                text: qsTr("Shuffle")
                checked: panel.shuffleOn
                onToggled: playlistController.setShuffle(panel.playlistName, checked)
            }
            Controls.CheckBox {
                text: qsTr("Repeat")
                checked: panel.repeatOn
                onToggled: playlistController.setRepeat(panel.playlistName, checked)
            }
            RowLayout {
                Kirigami.FormData.label: qsTr("Duration:")
                spacing: Kirigami.Units.smallSpacing
                Controls.SpinBox {
                    from: 10
                    to: 86400
                    stepSize: 10
                    value: panel.durationSeconds
                    editable: true
                    Accessible.name: qsTr("Duration in seconds")
                    Accessible.description: qsTr("Time before the playlist shows the next wallpaper")
                    onValueModified: playlistController.setDurationSeconds(panel.playlistName, value)
                }
                Controls.Label {
                    text: qsTr("seconds per wallpaper")
                    Accessible.ignored: true
                }
            }
            Controls.ComboBox {
                id: transitionBox
                Kirigami.FormData.label: qsTr("Transition:")
                textRole: "label"
                valueRole: "value"
                model: [
                    { label: qsTr("None"), value: "none" },
                    { label: qsTr("Crossfade"), value: "crossfade" }
                ]
                currentIndex: panel.transition === "crossfade" ? 1 : 0
                Accessible.name: qsTr("Transition")
                onActivated: playlistController.setTransition(panel.playlistName, currentValue)
            }
            RowLayout {
                Kirigami.FormData.label: qsTr("Transition duration:")
                // Without a transition there is no duration to set.
                visible: panel.transition === "crossfade"
                spacing: Kirigami.Units.smallSpacing
                Controls.SpinBox {
                    from: 0
                    to: 10
                    value: panel.transitionSeconds
                    editable: true
                    Accessible.name: qsTr("Transition duration in seconds")
                    onValueModified: playlistController.setTransitionSeconds(panel.playlistName, value)
                }
                Controls.Label {
                    text: qsTr("seconds")
                    Accessible.ignored: true
                }
            }
        }

        ColumnLayout {
            Layout.fillWidth: true
            visible: panel.hasEntries
            spacing: Kirigami.Units.smallSpacing

            Kirigami.Heading {
                Layout.fillWidth: true
                level: 3
                text: qsTr("%n wallpaper(s)", "", panel.entryIds.length)
            }
            RowLayout {
                Layout.fillWidth: true
                visible: panel.skippedCount > 0
                spacing: Kirigami.Units.smallSpacing
                Kirigami.Icon {
                    implicitWidth: Kirigami.Units.iconSizes.small
                    implicitHeight: Kirigami.Units.iconSizes.small
                    source: "data-warning-symbolic"
                    Accessible.ignored: true
                }
                SecondaryLabel {
                    Layout.fillWidth: true
                    text: qsTr("Playback skips %n wallpaper(s) that cannot be shown.", "", panel.skippedCount)
                }
            }
            SecondaryLabel {
                Layout.fillWidth: true
                visible: panel.shuffleOn && panel.entryIds.length > 1
                text: qsTr("Shuffle is on, so this order is not used.")
            }
            SecondaryLabel {
                Layout.fillWidth: true
                visible: panel.builtIn
                text: qsTr("Built in: always holds every installed wallpaper.")
            }
            SecondaryLabel {
                Layout.fillWidth: true
                visible: !panel.builtIn
                text: qsTr("Alt+Up and Alt+Down move the current wallpaper, Delete removes it from the playlist.")
            }
        }

        // One Tab stop: arrows, Home and End move the current row; the row
        // buttons are for the pointer, their keys are named above.
        ListView {
            id: entryList
            objectName: "entryList"

            Layout.fillWidth: true
            Layout.fillHeight: true
            Layout.minimumHeight: Kirigami.Units.gridUnit * 12
            visible: panel.hasEntries
            clip: true
            model: entryModel
            activeFocusOnTab: true
            keyNavigationEnabled: true
            boundsBehavior: Flickable.StopAtBounds
            highlightMoveDuration: Kirigami.Units.shortDuration
            Accessible.role: Accessible.List
            Accessible.name: qsTr("Playlist wallpapers in playback order")

            Controls.ScrollBar.vertical: Controls.ScrollBar { id: entryScrollBar }

            onActiveFocusChanged: {
                if (activeFocus && currentIndex < 0 && count > 0)
                    currentIndex = 0
            }
            Keys.onPressed: event => {
                if (currentIndex < 0)
                    return
                const alt = event.modifiers === Qt.AltModifier
                if (alt && event.key === Qt.Key_Up)
                    panel.moveEntry(currentIndex, currentIndex - 1)
                else if (alt && event.key === Qt.Key_Down)
                    panel.moveEntry(currentIndex, currentIndex + 1)
                else if (event.key === Qt.Key_Delete)
                    panel.removeEntry(currentIndex)
                else if (event.key === Qt.Key_Home)
                    currentIndex = 0
                else if (event.key === Qt.Key_End)
                    currentIndex = count - 1
                else
                    return
                event.accepted = true
            }

            delegate: FocusScope {
                id: entryRow

                required property int index
                required property string value

                readonly property var item: catalogStats.totalCount >= 0
                    ? catalogStats.itemById(entryRow.value) : ({})
                readonly property string itemTitle: item.title ?? ""
                readonly property bool nowPlaying: panel.isActive
                    && playlistController.nowPlayingId === entryRow.value
                readonly property bool current: ListView.isCurrentItem && entryList.activeFocus
                // Known problems first, before anything is played.
                readonly property string problem: !item.found ? qsTr("Not installed")
                    : item.workshopState === "downloading" ? qsTr("Downloading")
                    : item.workshopState === "subscribed_missing" ? qsTr("Awaiting Steam download")
                    : item.kind === "invalid" ? qsTr("Cannot be read")
                    : panel.isActive && playlistController.unavailableIds.indexOf(value) >= 0
                        ? qsTr("Skipped, cannot be shown on this system")
                    : ""
                readonly property string stateText: problem !== "" ? problem
                    : nowPlaying ? qsTr("Showing now")
                    : WallpaperSelection.kindLabel(item.kind)

                width: ListView.view.width
                height: rowItem.implicitHeight

                Controls.ItemDelegate {
                    id: rowItem
                    width: parent.width
                    rightPadding: Kirigami.Units.smallSpacing
                        + (entryScrollBar.visible ? entryScrollBar.width : 0)
                    focus: true
                    activeFocusOnTab: false
                    focusPolicy: Qt.NoFocus
                    Accessible.name: qsTr("%1, %2").arg(entryRow.itemTitle).arg(entryRow.stateText)
                    Accessible.role: Accessible.ListItem
                    onClicked: {
                        entryList.currentIndex = entryRow.index
                        entryList.forceActiveFocus(Qt.MouseFocusReason)
                    }

                    // Neutral tint and focus outline, as on the cards.
                    background: Rectangle {
                        radius: Kirigami.Units.cornerRadius
                        color: Qt.alpha(Kirigami.Theme.textColor,
                            entryRow.current ? 0.14 : rowItem.hovered ? 0.07 : 0)
                        border.width: entryRow.current ? 2 : 0
                        border.color: Kirigami.Theme.focusColor
                    }

                    contentItem: RowLayout {
                        spacing: Kirigami.Units.smallSpacing

                        Kirigami.ListItemDragHandle {
                            objectName: "dragHandle"
                            visible: !panel.builtIn
                            listItem: rowItem
                            listView: entryList
                            // The keyboard way is Alt+Up and Alt+Down.
                            focusPolicy: Qt.NoFocus
                            Accessible.ignored: true
                            onMoveRequested: (oldIndex, newIndex) => {
                                panel.dragging = true
                                entryModel.move(oldIndex, newIndex, 1)
                                entryList.currentIndex = newIndex
                            }
                            onDropped: {
                                if (panel.dragging)
                                    panel.commitDrag()
                            }
                        }
                        Item {
                            implicitWidth: Kirigami.Units.gridUnit * 3.5
                            implicitHeight: Kirigami.Units.gridUnit * 2
                            Image {
                                id: thumbnail
                                anchors.fill: parent
                                source: entryRow.item.previewUrl ?? ""
                                sourceSize.width: 128
                                sourceSize.height: 72
                                fillMode: Image.PreserveAspectCrop
                                asynchronous: true
                                Accessible.ignored: true
                            }
                            Kirigami.Icon {
                                anchors.centerIn: parent
                                visible: thumbnail.status !== Image.Ready
                                width: Kirigami.Units.iconSizes.smallMedium
                                height: width
                                source: WallpaperSelection.kindIcon(entryRow.item.kind)
                                Accessible.ignored: true
                            }
                        }
                        ColumnLayout {
                            Layout.fillWidth: true
                            spacing: 0
                            Controls.Label {
                                Layout.fillWidth: true
                                text: entryRow.itemTitle
                                textFormat: Text.PlainText
                                elide: Text.ElideRight
                            }
                            RowLayout {
                                spacing: Kirigami.Units.smallSpacing
                                Kirigami.Icon {
                                    visible: entryRow.problem !== "" || entryRow.nowPlaying
                                    implicitWidth: Kirigami.Units.iconSizes.small
                                    implicitHeight: Kirigami.Units.iconSizes.small
                                    source: entryRow.problem !== "" ? "data-warning-symbolic"
                                                                    : "media-playback-start-symbolic"
                                    Accessible.ignored: true
                                }
                                SecondaryLabel {
                                    Layout.fillWidth: true
                                    wrapMode: Text.NoWrap
                                    elide: Text.ElideRight
                                    text: entryRow.stateText
                                }
                            }
                        }
                        IconButton {
                            objectName: "moveUpButton"
                            visible: !panel.builtIn
                            text: qsTr("Move Up")
                            icon.name: "go-up-symbolic"
                            focusPolicy: Qt.NoFocus
                            enabled: entryRow.index > 0
                            Accessible.name: qsTr("Move Up: %1").arg(entryRow.itemTitle)
                            onClicked: {
                                panel.moveEntry(entryRow.index, entryRow.index - 1)
                                entryList.forceActiveFocus(Qt.MouseFocusReason)
                            }
                        }
                        IconButton {
                            text: qsTr("Move Down")
                            visible: !panel.builtIn
                            icon.name: "go-down-symbolic"
                            focusPolicy: Qt.NoFocus
                            enabled: entryRow.index < entryList.count - 1
                            Accessible.name: qsTr("Move Down: %1").arg(entryRow.itemTitle)
                            onClicked: {
                                panel.moveEntry(entryRow.index, entryRow.index + 1)
                                entryList.forceActiveFocus(Qt.MouseFocusReason)
                            }
                        }
                        IconButton {
                            text: qsTr("Remove")
                            visible: !panel.builtIn
                            icon.name: "list-remove-symbolic"
                            focusPolicy: Qt.NoFocus
                            Accessible.name: qsTr("Remove: %1").arg(entryRow.itemTitle)
                            onClicked: panel.removeEntry(entryRow.index)
                        }
                    }
                }
            }
        }

        Kirigami.PlaceholderMessage {
            Layout.fillWidth: true
            Layout.fillHeight: true
            visible: !panel.hasEntries
            icon.name: "view-media-playlist-symbolic"
            text: panel.builtIn ? qsTr("No wallpapers installed") : qsTr("This playlist is empty")
            explanation: panel.builtIn
                ? qsTr("Wallpapers you subscribe to in the Workshop appear here once Steam has downloaded them.")
                : qsTr("Use “Add Wallpapers…” to choose what it plays.")
        }
    }

    Kirigami.PromptDialog {
        id: confirmDeleteDialog

        title: qsTr("Delete Playlist")
        preferredWidth: Kirigami.Units.gridUnit * 22
        // Cancel is the default.
        onOpened: cancelDeleteButton.forceActiveFocus(Qt.TabFocusReason)
        onAccepted: playlistController.remove(panel.playlistName)

        Controls.Label {
            Layout.fillWidth: true
            text: qsTr("Delete “%1”? The wallpapers themselves are not removed.")
                .arg(panel.playlistName)
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
        }

        footer: Controls.DialogButtonBox {
            Controls.Button {
                id: cancelDeleteButton
                text: qsTr("Cancel")
                icon.name: "dialog-cancel-symbolic"
                Controls.DialogButtonBox.buttonRole: Controls.DialogButtonBox.RejectRole
            }
            Controls.Button {
                text: qsTr("Delete Playlist")
                icon.name: "edit-delete-symbolic"
                Controls.DialogButtonBox.buttonRole: Controls.DialogButtonBox.AcceptRole
            }
        }
    }
}
