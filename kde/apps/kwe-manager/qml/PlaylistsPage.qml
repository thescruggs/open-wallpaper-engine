// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.kwe

// Playlists destination: pick a playlist (a list beside it in a wide window,
// a combo box above it in a narrow one), play it and edit it. Its wallpapers
// are chosen in the Library.
Kirigami.Page {
    id: playlistsPage

    signal newPlaylistRequested()
    signal addWallpapersRequested(string name)

    property string selectedName: ""
    // Until the user picks one, the playlist that is playing is shown.
    property bool userChose: false

    readonly property bool hasPlaylists: nameModel.count > 0
    readonly property bool wide: width >= Kirigami.Units.gridUnit * 46

    function selectPlaylist(name) {
        if (playlistController.names.indexOf(name) < 0)
            return
        userChose = true
        selectedName = name
    }

    // The playlist list as a real model, so the row or combo box in use is
    // not rebuilt by the controller's periodic updates.
    function syncNames() {
        const names = playlistController.names
        const hadFocus = playlistsPage.activeFocus
        panel.syncModel(nameModel, names)
        if (names.indexOf(selectedName) < 0) {
            // First load, or the selected one was deleted.
            const active = playlistController.activeName
            selectedName = names.indexOf(active) >= 0 ? active : names.length > 0 ? names[0] : ""
        }
        syncCurrent()
        if (hadFocus && names.length === 0)
            newButton.forceActiveFocus(Qt.OtherFocusReason)
    }

    function syncCurrent() {
        let index = -1
        for (let i = 0; i < nameModel.count; ++i) {
            if (nameModel.get(i).value === selectedName)
                index = i
        }
        nameList.currentIndex = index
        nameBox.currentIndex = index
    }

    onSelectedNameChanged: syncCurrent()
    Component.onCompleted: syncNames()

    Connections {
        target: playlistController
        function onChanged() { playlistsPage.syncNames() }
        function onPlaybackChanged() {
            const active = playlistController.activeName
            if (!playlistsPage.userChose && playlistController.playing
                    && playlistController.names.indexOf(active) >= 0)
                playlistsPage.selectedName = active
        }
    }

    ListModel { id: nameModel }

    title: qsTr("Playlists")
    padding: 0

    actions: [
        Kirigami.Action {
            text: qsTr("New Playlist…")
            icon.name: "list-add-symbolic"
            // The placeholder offers it when there are none.
            visible: playlistsPage.hasPlaylists
            onTriggered: playlistsPage.newPlaylistRequested()
        }
    ]

    ColumnLayout {
        anchors.fill: parent
        spacing: 0

        Kirigami.InlineMessage {
            Layout.fillWidth: true
            type: Kirigami.MessageType.Error
            visible: playlistController.errorMessage !== ""
                && daemonActivator.state !== DaemonActivator.Failed
            text: playlistController.errorMessage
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

        RowLayout {
            Layout.fillWidth: true
            Layout.margins: Kirigami.Units.largeSpacing
            visible: playlistsPage.hasPlaylists && !playlistsPage.wide
            spacing: Kirigami.Units.smallSpacing
            Controls.Label { text: qsTr("Playlist:") }
            Controls.ComboBox {
                id: nameBox
                Layout.fillWidth: true
                model: nameModel
                textRole: "value"
                Accessible.name: qsTr("Playlist: %1").arg(displayText)
                onActivated: index => playlistsPage.selectPlaylist(nameModel.get(index).value)
            }
        }

        RowLayout {
            Layout.fillWidth: true
            Layout.fillHeight: true
            visible: playlistsPage.hasPlaylists
            spacing: 0

            // One Tab stop; the selection follows the arrow keys.
            ListView {
                id: nameList
                Layout.preferredWidth: Kirigami.Units.gridUnit * 13
                Layout.fillHeight: true
                visible: playlistsPage.wide
                clip: true
                model: nameModel
                activeFocusOnTab: true
                keyNavigationEnabled: true
                boundsBehavior: Flickable.StopAtBounds
                highlightMoveDuration: 0
                Accessible.role: Accessible.List
                Accessible.name: qsTr("Playlists")
                Controls.ScrollBar.vertical: Controls.ScrollBar {}
                onCurrentIndexChanged: {
                    if (activeFocus && currentIndex >= 0)
                        playlistsPage.selectPlaylist(nameModel.get(currentIndex).value)
                }

                delegate: Controls.ItemDelegate {
                    id: nameRow
                    required property int index
                    required property string value
                    readonly property bool playing: playlistController.playing
                        && playlistController.activeName === value

                    width: ListView.view.width
                    activeFocusOnTab: false
                    focusPolicy: Qt.NoFocus
                    highlighted: ListView.isCurrentItem
                    Accessible.role: Accessible.ListItem
                    Accessible.name: playing ? qsTr("%1, playing").arg(value) : value
                    Accessible.selectable: true
                    Accessible.selected: highlighted
                    onClicked: {
                        nameList.forceActiveFocus(Qt.MouseFocusReason)
                        playlistsPage.selectPlaylist(value)
                    }

                    contentItem: RowLayout {
                        spacing: Kirigami.Units.smallSpacing
                        Controls.Label {
                            Layout.fillWidth: true
                            text: nameRow.value
                            textFormat: Text.PlainText
                            elide: Text.ElideRight
                            color: nameRow.highlighted ? Kirigami.Theme.highlightedTextColor
                                                       : Kirigami.Theme.textColor
                        }
                        Kirigami.Icon {
                            visible: nameRow.playing
                            implicitWidth: Kirigami.Units.iconSizes.small
                            implicitHeight: Kirigami.Units.iconSizes.small
                            source: "media-playback-start-symbolic"
                            selected: nameRow.highlighted
                            Accessible.ignored: true
                        }
                    }
                }
            }
            Kirigami.Separator {
                Layout.fillHeight: true
                visible: playlistsPage.wide
            }

            // The form and the entries stay a readable column wide.
            PlaylistPanel {
                id: panel
                Layout.fillWidth: true
                Layout.fillHeight: true
                Layout.maximumWidth: Kirigami.Units.gridUnit * 38
                playlistName: playlistsPage.selectedName
                onAddWallpapersRequested: playlistsPage.addWallpapersRequested(playlistName)
            }
            Item {
                // What the capped column leaves.
                Layout.preferredWidth: Math.max(0, playlistsPage.width - panel.Layout.maximumWidth
                    - (nameList.visible ? nameList.Layout.preferredWidth : 0))
            }
        }

        Item {
            Layout.fillWidth: true
            Layout.fillHeight: true
            visible: !playlistsPage.hasPlaylists

            Kirigami.PlaceholderMessage {
                anchors.centerIn: parent
                width: Math.min(parent.width - Kirigami.Units.gridUnit * 2, Kirigami.Units.gridUnit * 28)
                icon.name: "view-media-playlist-symbolic"
                text: qsTr("No playlists yet")
                explanation: qsTr("A playlist changes the wallpaper on a schedule.")
                // Not `helpfulAction`: this is the page's one highlighted
                // button, which that property cannot express.
                Controls.Button {
                    id: newButton
                    Layout.alignment: Qt.AlignHCenter
                    text: qsTr("New Playlist…")
                    icon.name: "list-add-symbolic"
                    highlighted: true
                    // The desktop style draws the accent from this, not from `highlighted`.
                    Accessible.defaultButton: true
                    onClicked: playlistsPage.newPlaylistRequested()
                }
            }
        }
    }
}
