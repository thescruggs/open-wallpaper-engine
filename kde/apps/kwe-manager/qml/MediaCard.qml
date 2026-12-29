// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import QtQuick.Window
import org.kde.kirigami as Kirigami

// Shared look of every wallpaper card (docs/UX_DESIGN.md, "Design
// philosophy"): the artwork is the card. No idle border; hover and selection
// are neutral tints of the text colour, so the title stays readable in any
// colour scheme; the accent is kept for the selection outline and the
// keyboard focus ring.
//
// Meant to be the focus item of a CardGrid delegate: it never takes Tab focus
// itself (the grid is the single Tab stop) and shows the ring only while the
// grid is being driven by keyboard (`current`).
Controls.AbstractButton {
    id: card

    property url previewUrl
    property string title
    property string fallbackIcon: "preferences-desktop-wallpaper-symbolic"
    // Chosen: shown in the details pane, or a member of the playlist being
    // edited.
    property bool selected: false
    // Keyboard-current item of a grid that is being navigated by keyboard.
    property bool current: false
    // Lines under the title.
    default property alias footer: footerColumn.data
    // Items drawn over the artwork (badges, favourite star, checkbox).
    property alias overlay: overlayItem.data

    readonly property int pixelStep: Math.max(1, Math.round(Screen.devicePixelRatio || 1))

    // Solid colour of the text colour laid over the page at `alpha`.
    function tint(alpha) {
        return Kirigami.ColorUtils.tintWithAlpha(Kirigami.Theme.backgroundColor,
                                                 Kirigami.Theme.textColor, alpha)
    }
    readonly property color surface: card.selected ? card.tint(card.down ? 0.2 : 0.14)
        : card.down ? card.tint(0.14)
        : card.hovered ? card.tint(0.07)
        : Kirigami.Theme.backgroundColor

    hoverEnabled: true
    activeFocusOnTab: false
    focusPolicy: Qt.NoFocus
    padding: Math.max(Kirigami.Units.smallSpacing, Kirigami.Units.cornerRadius)
    Accessible.selectable: true
    Accessible.selected: card.selected

    background: Rectangle {
        // Concentric with the artwork's corners.
        radius: Kirigami.Units.cornerRadius + card.padding
        color: card.surface
        border.width: card.current ? 2 : card.selected ? 1 : 0
        border.color: card.current ? Kirigami.Theme.focusColor : Kirigami.Theme.highlightColor
    }

    contentItem: ColumnLayout {
        spacing: Kirigami.Units.smallSpacing

        Item {
            Layout.fillWidth: true
            Layout.fillHeight: true
            Layout.minimumHeight: Kirigami.Units.gridUnit * 5

            // Backing while the image loads or when there is none, so the
            // grid keeps its rhythm.
            Rectangle {
                anchors.fill: parent
                radius: Kirigami.Units.cornerRadius
                color: card.tint(0.08)
            }
            Image {
                id: artwork
                anchors.fill: parent
                source: card.previewUrl
                fillMode: Image.PreserveAspectCrop
                asynchronous: true
                cache: true
                // Two fixed steps: sharp on a 2x display without reloading
                // every thumbnail while the window is resized.
                sourceSize.width: 384 * card.pixelStep
                sourceSize.height: 216 * card.pixelStep
                visible: status === Image.Ready
                Accessible.ignored: true
            }
            // Rounded corners without a shader (masking effects did not
            // draw the image here): a frame in the card's own surface colour
            // whose inner edge has the corner radius.
            Rectangle {
                anchors.fill: parent
                anchors.margins: -Kirigami.Units.cornerRadius
                radius: Kirigami.Units.cornerRadius * 2
                color: "transparent"
                border.width: Kirigami.Units.cornerRadius
                border.color: card.surface
            }
            Kirigami.Icon {
                anchors.centerIn: parent
                width: Kirigami.Units.iconSizes.huge
                height: width
                source: card.fallbackIcon
                visible: artwork.status !== Image.Ready
                Accessible.ignored: true
            }
            Item {
                id: overlayItem
                anchors.fill: parent
            }
        }

        Controls.Label {
            Layout.fillWidth: true
            text: card.title
            textFormat: Text.PlainText
            elide: Text.ElideRight
            maximumLineCount: 1
        }
        ColumnLayout {
            id: footerColumn
            Layout.fillWidth: true
            spacing: 0
        }
    }
}
