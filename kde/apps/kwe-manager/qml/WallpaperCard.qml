// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

// Gallery card shared by the Library and Workshop views; a CardGrid
// delegate. Consumes the CatalogModel roles directly; selection goes through
// WallpaperSelection so both views present the same details.
FocusScope {
    id: cardRoot

    required property int index
    required property real cellWidth
    required property real cellHeight
    required property bool workshopView

    required property string title
    required property string workshopId
    required property string kind
    required property string compatibility
    required property string compatibilityDetail
    required property url previewUrl
    required property int diagnosticCount
    required property string workshopState
    required property int workshopProgress
    // W5: Steam lists a newer version than the installed one (display only).
    required property bool workshopUpdateAvailable
    required property bool favorite
    required property var tags
    required property url entryUrl
    required property url contentRoot
    required property string diagnosticSummary
    required property var requestedPermissions

    // Playlist edit mode (GalleryPage): the card shows a checkbox and
    // activating it adds the wallpaper to, or removes it from, the playlist
    // being edited.
    property bool selectionMode: false
    property var playlistMembers: ({})
    readonly property bool inPlaylist: playlistMembers[workshopId] === true
    // Same rule the daemon uses for what a playlist can play.
    readonly property bool playlistSelectable: (workshopState === "local" || workshopState === "subscribed_installed")
        && kind !== "invalid"
    signal playlistToggleRequested(string workshopId, bool extendRange)

    // One state line under the title, most urgent first. Icon and text,
    // never colour alone (UX_DESIGN.md).
    readonly property string stateText: workshopState === "downloading"
            ? (workshopProgress >= 0 ? qsTr("Downloading · %1%").arg(workshopProgress) : qsTr("Downloading"))
        : workshopState === "subscribed_missing" ? qsTr("Awaiting Steam download")
        : workshopUpdateAvailable ? qsTr("Update available")
        : WallpaperSelection.compatibilityNeedsAttention(compatibility)
            ? WallpaperSelection.compatibilityLabel(compatibility)
        : diagnosticCount > 0 ? qsTr("%n issue(s)", "", diagnosticCount)
        : ""
    readonly property string stateIcon: workshopState === "downloading" ? "download-symbolic"
        : workshopState === "subscribed_missing" ? "download-later-symbolic"
        : workshopUpdateAvailable ? "update-low-symbolic"
        : WallpaperSelection.compatibilityNeedsAttention(compatibility)
            ? WallpaperSelection.compatibilityIcon(compatibility)
        : diagnosticCount > 0 ? "data-warning-symbolic"
        : ""

    // CardGrid contract.
    function activate(extendRange) {
        if (selectionMode) {
            if (playlistSelectable)
                playlistToggleRequested(workshopId, extendRange)
            return
        }
        WallpaperSelection.select(title, workshopId, kind, compatibility, compatibilityDetail, previewUrl, tags, entryUrl, contentRoot, diagnosticSummary, requestedPermissions)
    }
    function secondaryAction() {
        if (!selectionMode)
            catalogStats.toggleFavorite(workshopId)
    }

    width: cardRoot.cellWidth
    height: cardRoot.cellHeight

    MediaCard {
        id: card
        anchors.fill: parent
        anchors.margins: Kirigami.Units.smallSpacing
        focus: true
        title: cardRoot.title
        previewUrl: cardRoot.previewUrl
        fallbackIcon: WallpaperSelection.kindIcon(cardRoot.kind)
        selected: cardRoot.selectionMode ? cardRoot.inPlaylist
                                         : WallpaperSelection.selectedId === cardRoot.workshopId
        current: cardRoot.GridView.isCurrentItem && cardRoot.GridView.view.activeFocus
            && cardRoot.GridView.view.keyboardNavigation === true

        // Qt 6.11: multi-argument String.arg() throws; chain single-arg calls.
        Accessible.name: qsTr("%1, %2").arg(cardRoot.title).arg(WallpaperSelection.kindLabel(cardRoot.kind))
        Accessible.description: {
            const parts = [WallpaperSelection.compatibilityLabel(cardRoot.compatibility)]
            if (cardRoot.stateText !== "" && cardRoot.stateText !== parts[0])
                parts.push(cardRoot.stateText)
            if (cardRoot.favorite)
                parts.push(qsTr("Favorite"))
            if (cardRoot.selectionMode)
                parts.push(!cardRoot.playlistSelectable ? qsTr("Cannot be added to a playlist")
                    : cardRoot.inPlaylist ? qsTr("In the playlist") : qsTr("Not in the playlist"))
            return parts.join(", ")
        }
        Accessible.checkable: cardRoot.selectionMode
        Accessible.checked: cardRoot.selectionMode && cardRoot.inPlaylist

        onClicked: {
            cardRoot.GridView.view.pointerSelect(cardRoot.index)
            cardRoot.activate(false)
        }
        Keys.onSpacePressed: event => cardRoot.activate((event.modifiers & Qt.ShiftModifier) !== 0)
        Keys.onReturnPressed: event => cardRoot.activate((event.modifiers & Qt.ShiftModifier) !== 0)
        Keys.onEnterPressed: event => cardRoot.activate((event.modifiers & Qt.ShiftModifier) !== 0)

        overlay: [
            // Membership marker. Display only: the overlay MouseArea below
            // takes the click for the whole card.
            Rectangle {
                visible: cardRoot.selectionMode
                anchors.top: parent.top
                anchors.left: parent.left
                anchors.margins: Kirigami.Units.smallSpacing
                width: membershipBox.implicitWidth + Kirigami.Units.smallSpacing
                height: membershipBox.implicitHeight + Kirigami.Units.smallSpacing
                radius: Kirigami.Units.cornerRadius
                color: Kirigami.Theme.backgroundColor
                Controls.CheckBox {
                    id: membershipBox
                    anchors.centerIn: parent
                    checked: cardRoot.inPlaylist
                    enabled: cardRoot.playlistSelectable
                    focusPolicy: Qt.NoFocus
                    Accessible.ignored: true
                }
            },
            // Favourite: always shown when set, otherwise on hover or while
            // the card is the keyboard-current one. Solid backing so it reads
            // on any artwork. Keyboard: F on the current card.
            Rectangle {
                visible: !cardRoot.selectionMode
                    && (cardRoot.favorite || card.hovered || card.current)
                anchors.top: parent.top
                anchors.right: parent.right
                anchors.margins: Kirigami.Units.smallSpacing
                width: favoriteButton.implicitWidth
                height: favoriteButton.implicitHeight
                radius: Kirigami.Units.cornerRadius
                color: Kirigami.Theme.backgroundColor
                IconButton {
                    id: favoriteButton
                    anchors.centerIn: parent
                    focusPolicy: Qt.NoFocus
                    icon.name: cardRoot.favorite ? "starred-symbolic" : "non-starred-symbolic"
                    text: cardRoot.favorite ? qsTr("Remove from Favorites (F)") : qsTr("Add to Favorites (F)")
                    // The card's description already says "Favorite".
                    Accessible.ignored: true
                    onClicked: cardRoot.secondaryAction()
                }
            }
        ]

        RowLayout {
            Layout.fillWidth: true
            spacing: Kirigami.Units.smallSpacing
            Kirigami.Icon {
                visible: cardRoot.stateIcon !== ""
                implicitWidth: Kirigami.Units.iconSizes.small
                implicitHeight: Kirigami.Units.iconSizes.small
                source: cardRoot.stateIcon
                Accessible.ignored: true
            }
            SecondaryLabel {
                Layout.fillWidth: true
                wrapMode: Text.NoWrap
                elide: Text.ElideRight
                text: cardRoot.stateText !== "" ? cardRoot.stateText
                                                : WallpaperSelection.kindLabel(cardRoot.kind)
            }
        }
    }
    MouseArea {
        anchors.fill: card
        enabled: cardRoot.selectionMode
        visible: enabled
        cursorShape: cardRoot.playlistSelectable ? Qt.PointingHandCursor : Qt.ForbiddenCursor
        onClicked: mouse => {
            cardRoot.GridView.view.pointerSelect(cardRoot.index)
            if (cardRoot.playlistSelectable)
                cardRoot.playlistToggleRequested(cardRoot.workshopId, (mouse.modifiers & Qt.ShiftModifier) !== 0)
        }
    }
}
