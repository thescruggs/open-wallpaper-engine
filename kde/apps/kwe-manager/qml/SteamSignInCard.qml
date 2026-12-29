// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.kwe

// Steam account card for the Browse tab. Every state carries an icon and
// text (never color alone). Sign-in is a QR code scanned with the Steam
// mobile app; the manager never handles the password or a token.
Kirigami.AbstractCard {
    id: card

    readonly property int authState: workshopClient.authState
    readonly property bool pending: authState === WorkshopClient.Starting
        || authState === WorkshopClient.AwaitingScan
        || authState === WorkshopClient.AwaitingConfirmation
    readonly property bool busy: authState === WorkshopClient.Unknown
        || authState === WorkshopClient.Starting

    function focusPrimaryAction() {
        actionButton.forceActiveFocus(Qt.TabFocusReason)
    }

    contentItem: ColumnLayout {
        spacing: Kirigami.Units.largeSpacing

        RowLayout {
            Layout.fillWidth: true
            spacing: Kirigami.Units.largeSpacing

            Item {
                Layout.alignment: Qt.AlignTop
                implicitWidth: Kirigami.Units.iconSizes.large
                implicitHeight: implicitWidth

                Kirigami.Icon {
                    anchors.fill: parent
                    visible: !card.busy
                    source: card.authState === WorkshopClient.SignedIn ? "user-online-symbolic"
                          : card.authState === WorkshopClient.WorkerUnavailable ? "dialog-warning-symbolic"
                          : card.authState === WorkshopClient.Failed ? "dialog-error-symbolic"
                          : card.authState === WorkshopClient.AwaitingConfirmation ? "smartphone-symbolic"
                          : card.authState === WorkshopClient.AwaitingScan ? "view-barcode-qr-symbolic"
                          : "user-offline-symbolic"
                    Accessible.ignored: true
                }
                Controls.BusyIndicator {
                    anchors.fill: parent
                    visible: card.busy
                    running: visible
                    // The heading beside it says what is being waited for.
                    Accessible.ignored: true
                }
            }

            ColumnLayout {
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing

                Kirigami.Heading {
                    Layout.fillWidth: true
                    level: 3
                    wrapMode: Text.WordWrap
                    textFormat: Text.PlainText
                    text: {
                        switch (card.authState) {
                        case WorkshopClient.Starting: return qsTr("Starting Steam sign-in…")
                        case WorkshopClient.AwaitingScan: return qsTr("Scan the code with Steam")
                        case WorkshopClient.AwaitingConfirmation: return qsTr("Approve the sign-in on your phone")
                        case WorkshopClient.SignedIn: return qsTr("Signed in as %1").arg(workshopClient.accountName)
                        case WorkshopClient.WorkerUnavailable: return qsTr("Steam browsing is unavailable")
                        case WorkshopClient.Failed: return qsTr("Steam sign-in did not work")
                        case WorkshopClient.Unknown: return qsTr("Checking Steam account…")
                        default: return qsTr("Sign in to Steam to browse and subscribe")
                        }
                    }
                }

                Controls.Label {
                    Layout.fillWidth: true
                    wrapMode: Text.WordWrap
                    visible: text !== ""
                    textFormat: Text.PlainText
                    text: {
                        switch (card.authState) {
                        case WorkshopClient.AwaitingScan:
                            return qsTr("Open the Steam mobile app, tap the shield/QR icon and scan this code.")
                        case WorkshopClient.AwaitingConfirmation:
                            return qsTr("The code was scanned. Confirm the request in the Steam mobile app.")
                        case WorkshopClient.WorkerUnavailable:
                        case WorkshopClient.Failed:
                            return workshopClient.authError
                        case WorkshopClient.SignedOut:
                            return qsTr("Items you open in Steam still work without signing in.")
                        default: return ""
                        }
                    }
                }
            }
        }

        QrCodeItem {
            Layout.alignment: Qt.AlignHCenter
            implicitWidth: Kirigami.Units.gridUnit * 13
            implicitHeight: implicitWidth
            visible: card.authState === WorkshopClient.AwaitingScan
                && workshopClient.challengeUrl !== ""
            text: card.authState === WorkshopClient.AwaitingScan ? workshopClient.challengeUrl : ""
            Accessible.role: Accessible.Graphic
            Accessible.name: qsTr("QR code for Steam sign-in")
            Accessible.description: qsTr("Scan with the Steam mobile app to sign in")
        }

        // One button whose label and action follow the state, so keyboard
        // focus is not lost when the state changes.
        Controls.Button {
            id: actionButton
            objectName: "signInActionButton"
            readonly property bool offersSignIn: card.authState === WorkshopClient.SignedOut
                || card.authState === WorkshopClient.Unknown
                || card.authState === WorkshopClient.Failed
            // Disabled only while checking; the heading says so.
            enabled: card.authState !== WorkshopClient.Unknown
            highlighted: offersSignIn
            // The desktop style draws the accent from this, not from `highlighted`.
            Accessible.defaultButton: offersSignIn
            text: card.pending ? qsTr("Cancel")
                : card.authState === WorkshopClient.Failed ? qsTr("Try Again")
                : card.authState === WorkshopClient.WorkerUnavailable ? qsTr("Check Again")
                : card.authState === WorkshopClient.SignedIn ? qsTr("Sign Out")
                : qsTr("Sign In with QR Code")
            icon.name: card.pending ? "dialog-cancel-symbolic"
                : card.authState === WorkshopClient.Failed
                    || card.authState === WorkshopClient.WorkerUnavailable ? "view-refresh-symbolic"
                : card.authState === WorkshopClient.SignedIn ? "system-log-out-symbolic"
                : "view-barcode-qr-symbolic"
            onClicked: {
                if (card.pending)
                    workshopClient.cancelSignIn()
                else if (card.authState === WorkshopClient.WorkerUnavailable)
                    workshopClient.refreshAuthStatus()
                else if (card.authState === WorkshopClient.SignedIn)
                    workshopClient.signOut()
                else
                    workshopClient.beginSignIn()
            }
        }

        SecondaryLabel {
            Layout.fillWidth: true
            text: qsTr("You can revoke this sign-in at any time from Steam’s authorized-devices page (Steam account settings).")
        }
    }
}
