// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

// Browse-grid card for a remote Workshop item; a CardGrid delegate with the
// same look as WallpaperCard. The model roles are required properties.
FocusScope {
    id: cardRoot

    required property int index
    required property real cellWidth
    required property real cellHeight

    required property string workshopId
    required property string title
    required property string shortDescription
    required property url previewUrl
    required property string kind
    required property var tags
    required property real fileSize
    required property real subscriptions
    required property bool subscribed
    required property bool subscriptionPending

    signal opened(string workshopId)

    readonly property string subscriptionText: subscriptionPending
            ? (subscribed ? qsTr("Unsubscribing…") : qsTr("Subscribing…"))
        : subscribed ? qsTr("Subscribed") : ""

    // CardGrid contract.
    function activate(extendRange) {
        opened(workshopId)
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
        current: cardRoot.GridView.isCurrentItem && cardRoot.GridView.view.activeFocus
            && cardRoot.GridView.view.keyboardNavigation === true

        Accessible.name: qsTr("%1, %2").arg(cardRoot.title).arg(WallpaperSelection.kindLabel(cardRoot.kind))
        Accessible.description: {
            const parts = [qsTr("%n subscriber(s)", "", cardRoot.subscriptions)]
            if (cardRoot.subscriptionText !== "")
                parts.push(cardRoot.subscriptionText)
            return parts.join(", ")
        }

        onClicked: {
            cardRoot.GridView.view.pointerSelect(cardRoot.index)
            cardRoot.activate(false)
        }
        Keys.onSpacePressed: cardRoot.activate(false)
        Keys.onReturnPressed: cardRoot.activate(false)
        Keys.onEnterPressed: cardRoot.activate(false)

        overlay: [
            // Subscription badge over the artwork: icon and text on a solid
            // backing, so it reads on any image and costs no extra row.
            Rectangle {
                visible: cardRoot.subscriptionText !== ""
                anchors.top: parent.top
                anchors.left: parent.left
                anchors.margins: Kirigami.Units.smallSpacing
                width: Math.min(badgeRow.implicitWidth + Kirigami.Units.smallSpacing * 2,
                                parent.width - Kirigami.Units.smallSpacing * 2)
                height: badgeRow.implicitHeight + Kirigami.Units.smallSpacing
                radius: Kirigami.Units.cornerRadius
                color: Kirigami.Theme.backgroundColor
                RowLayout {
                    id: badgeRow
                    anchors.fill: parent
                    anchors.leftMargin: Kirigami.Units.smallSpacing
                    anchors.rightMargin: Kirigami.Units.smallSpacing
                    spacing: Kirigami.Units.smallSpacing
                    Kirigami.Icon {
                        implicitWidth: Kirigami.Units.iconSizes.small
                        implicitHeight: implicitWidth
                        source: cardRoot.subscriptionPending ? "view-refresh-symbolic" : "emblem-ok-symbolic"
                        Accessible.ignored: true
                    }
                    SecondaryLabel {
                        Layout.fillWidth: true
                        wrapMode: Text.NoWrap
                        elide: Text.ElideRight
                        text: cardRoot.subscriptionText
                    }
                }
            }
        ]

        RowLayout {
            Layout.fillWidth: true
            spacing: Kirigami.Units.smallSpacing

            SecondaryLabel {
                Layout.fillWidth: true
                wrapMode: Text.NoWrap
                elide: Text.ElideRight
                text: {
                    const extra = cardRoot.tags.filter(t => t.toLowerCase() !== cardRoot.kind)
                    const kindLabel = cardRoot.kind === "" ? "" : WallpaperSelection.kindLabel(cardRoot.kind)
                    return [kindLabel].concat(extra.slice(0, 2)).filter(t => t !== "").join(" · ")
                }
            }
            SecondaryLabel {
                wrapMode: Text.NoWrap
                text: qsTr("%1 subscribers").arg(Number(cardRoot.subscriptions).toLocaleString(Qt.locale(), "f", 0))
            }
        }
    }
}
