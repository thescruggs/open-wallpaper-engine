// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import QtQuick.Window
import org.kde.kirigami as Kirigami

// Per-renderer apply defaults. The values preselect the Apply controls in
// the details pane whenever a wallpaper of that kind is selected; each apply
// then persists its own values with the display's assignment, and playlists
// reuse that assignment on later switches.
Kirigami.ScrollablePage {
    id: settingsPage

    title: qsTr("Settings")
    // The page stack sizes the page. Following the content's height instead
    // loops (contentHeight → implicitHeight) once the column overflows.
    implicitHeight: 0

    // Whole sentences per kind: the daemon's kind value never reaches a label.
    readonly property var rendererKinds: [
        { kind: "scene", label: qsTr("Scene"),
          scalingName: qsTr("Scaling for scene wallpapers"),
          fpsName: qsTr("Frame rate limit for scene wallpapers") },
        { kind: "video", label: qsTr("Video"),
          scalingName: qsTr("Scaling for video wallpapers"),
          fpsName: qsTr("Frame rate limit for video wallpapers") },
        { kind: "web", label: qsTr("Web"),
          scalingName: qsTr("Scaling for web wallpapers"),
          fpsName: qsTr("Frame rate limit for web wallpapers") }
    ]
    // Column widths shared by the renderer defaults header and rows.
    readonly property int kindColumnWidth: Kirigami.Units.gridUnit * 6
    readonly property int scalingColumnWidth: Kirigami.Units.gridUnit * 14
    readonly property int fpsColumnWidth: Kirigami.Units.gridUnit * 9

    // Longer background behind a collapsed toggle, so each setting keeps a
    // short help line.
    component MoreAbout: ColumnLayout {
        id: more

        property string topic
        property alias text: moreText.text

        Layout.fillWidth: true
        spacing: Kirigami.Units.smallSpacing

        Controls.ToolButton {
            id: moreButton
            // Lines the chevron up with the column's left edge.
            Layout.leftMargin: -Kirigami.Units.largeSpacing
            icon.width: Kirigami.Units.iconSizes.small
            icon.height: Kirigami.Units.iconSizes.small
            checkable: true
            icon.name: checked ? "arrow-down-symbolic"
                : (mirrored ? "arrow-left-symbolic" : "arrow-right-symbolic")
            text: qsTr("More About This")
            Accessible.name: qsTr("More About This: %1").arg(more.topic)
            Accessible.expandable: true
            Accessible.expanded: checked
        }
        SecondaryLabel {
            id: moreText
            Layout.fillWidth: true
            visible: moreButton.checked
        }
    }

    // OpenRGB L4: poll led.status only while this page is shown (same
    // visibility gating as the details pane's permission refresh) and its
    // window is on screen — not while it is minimised or hidden (review
    // fixes C2). Restoring the window polls again at once.
    readonly property bool windowShown: Window.window !== null
        && Window.window.visibility !== Window.Minimized
        && Window.window.visibility !== Window.Hidden
    Timer {
        interval: 3000
        repeat: true
        triggeredOnStart: true
        running: settingsPage.visible && settingsPage.windowShown
        onTriggered: ledSync.refresh()
    }

    // Leaving the page sends a debounced slider edit right away.
    onVisibleChanged: if (!visible) ledSync.flush()

    // Brings the LED sync section into view (--start-page led).
    function showLedSync() {
        const top = ledSection.mapToItem(settingsPage.flickable.contentItem, 0, 0).y;
        settingsPage.flickable.contentY = Math.max(0, Math.min(top,
            settingsPage.flickable.contentHeight - settingsPage.flickable.height));
    }

    // Failed writes stay visible wherever the page is scrolled.
    header: ColumnLayout {
        spacing: 0

        Kirigami.InlineMessage {
            Layout.fillWidth: true
            position: Kirigami.InlineMessage.Position.Header
            type: Kirigami.MessageType.Error
            visible: settingsClient.errorMessage !== ""
            text: (settingsClient.loaded
                    ? qsTr("The setting was not saved. Details: %1")
                    : qsTr("The settings could not be loaded. Details: %1"))
                .arg(settingsClient.errorMessage)
        }
        Kirigami.InlineMessage {
            Layout.fillWidth: true
            position: Kirigami.InlineMessage.Position.Header
            type: Kirigami.MessageType.Warning
            visible: ledSync.support === "ready" && ledSync.errorMessage !== ""
            text: ledSync.errorMessage
        }
    }

    // One reading column, centred in wide windows.
    Item {
        implicitHeight: page.implicitHeight

        ColumnLayout {
            id: page

            anchors.horizontalCenter: parent.horizontalCenter
            width: Math.min(parent.width, Kirigami.Units.gridUnit * 36)
            spacing: Kirigami.Units.gridUnit

            // Sections are a gridUnit apart, settings within one
            // largeSpacing, a control and its help smallSpacing.
            ColumnLayout {
                Layout.fillWidth: true
                spacing: Kirigami.Units.largeSpacing

                Kirigami.Heading {
                    text: qsTr("Sound")
                    level: 2
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.smallSpacing

                    Controls.Switch {
                        text: qsTr("Wallpaper audio")
                        checked: settingsClient.audioOutput
                        enabled: settingsClient.loaded && !settingsClient.busy
                        Accessible.description: audioHelp.text
                        onToggled: settingsClient.setAudioOutput(checked)
                    }
                    SecondaryLabel {
                        id: audioHelp
                        Layout.fillWidth: true
                        text: qsTr("Plays sound from video and scene wallpapers on all displays. Web wallpapers are always silent.")
                    }
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.smallSpacing

                    Controls.Switch {
                        text: qsTr("Audio-reactive wallpapers")
                        checked: settingsClient.audioResponse
                        enabled: settingsClient.loaded && !settingsClient.busy
                        Accessible.description: responseHelp.text
                        onToggled: settingsClient.setAudioResponse(checked)
                    }
                    SecondaryLabel {
                        id: responseHelp
                        Layout.fillWidth: true
                        text: qsTr("Lets supporting wallpapers move with the sound the system plays. The microphone is never used.")
                    }
                    MoreAbout {
                        topic: qsTr("Audio-reactive wallpapers")
                        text: qsTr("On by default. To exclude one wallpaper, turn off the audio permission in its details; this takes effect the next time that wallpaper starts.")
                    }
                }
            }

            ColumnLayout {
                Layout.fillWidth: true
                spacing: Kirigami.Units.largeSpacing

                Kirigami.Heading {
                    text: qsTr("Performance")
                    level: 2
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.smallSpacing

                    Controls.Switch {
                        text: qsTr("Pause while an app is fullscreen")
                        checked: settingsClient.pauseWhenCovered
                        enabled: settingsClient.loaded && !settingsClient.busy
                        Accessible.description: coveredHelp.text
                        onToggled: settingsClient.setPauseWhenCovered(checked)
                    }
                    SecondaryLabel {
                        id: coveredHelp
                        Layout.fillWidth: true
                        text: qsTr("Saves CPU and GPU during fullscreen games and video. Maximized windows do not pause the wallpaper.")
                    }
                    MoreAbout {
                        topic: qsTr("Pause while an app is fullscreen")
                        text: qsTr("With several displays, the wallpaper pauses only when every display has a fullscreen app, because all displays share one renderer. Requires KWin. The last frame stays on screen while paused.")
                    }
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.smallSpacing

                    Controls.Switch {
                        text: qsTr("Pause while the displays are off")
                        checked: settingsClient.pauseWhenDisplayOff
                        enabled: settingsClient.loaded && !settingsClient.busy
                        Accessible.description: displayOffHelp.text
                        onToggled: settingsClient.setPauseWhenDisplayOff(checked)
                    }
                    SecondaryLabel {
                        id: displayOffHelp
                        Layout.fillWidth: true
                        text: qsTr("Stops rendering while every display is powered down. The last frame returns as soon as a display wakes.")
                    }
                }
            }

            LedSyncSection {
                id: ledSection
                Layout.fillWidth: true
            }

            ColumnLayout {
                Layout.fillWidth: true
                spacing: Kirigami.Units.largeSpacing

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.smallSpacing

                    Kirigami.Heading {
                        text: qsTr("Renderer Defaults")
                        level: 2
                    }
                    SecondaryLabel {
                        Layout.fillWidth: true
                        text: qsTr("Used by playlists, and preselected when applying a wallpaper by hand. Lower frame rates use less CPU and GPU.")
                    }
                }

                // The "settings loaded" gate sits on this wrapper, outside the
                // Repeater delegate. Inside the delegate (Qt 6.12), the combo boxes'
                // `enabled: settingsClient.loaded` was evaluated during the delegate's
                // incubation with only the delegate's own ids in scope: root context
                // properties (and JS globals) read as undefined, every start logged
                // "Cannot read property 'loaded' of undefined", and the gate never
                // applied. Ids and functions in the delegate are unaffected.
                // Children inherit `enabled`.
                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.smallSpacing
                    enabled: settingsClient.loaded

                    RowLayout {
                        spacing: Kirigami.Units.largeSpacing

                        Item {
                            Layout.preferredWidth: settingsPage.kindColumnWidth
                        }
                        Controls.Label {
                            Layout.preferredWidth: settingsPage.scalingColumnWidth
                            text: qsTr("Scaling")
                            Accessible.ignored: true
                        }
                        Controls.Label {
                            Layout.preferredWidth: settingsPage.fpsColumnWidth
                            text: qsTr("Frame Rate Limit")
                            Accessible.ignored: true
                        }
                    }

                    Repeater {
                        model: settingsPage.rendererKinds

                        delegate: RowLayout {
                            id: kindRow

                            required property var modelData

                            spacing: Kirigami.Units.largeSpacing

                            Controls.Label {
                                Layout.preferredWidth: settingsPage.kindColumnWidth
                                text: kindRow.modelData.label
                                wrapMode: Text.Wrap
                            }
                            Controls.ComboBox {
                                id: scalingBox

                                Layout.preferredWidth: settingsPage.scalingColumnWidth
                                textRole: "text"
                                valueRole: "value"
                                model: [
                                    { text: qsTr("Aspect (fit, letterbox)"), value: "aspect" },
                                    { text: qsTr("Fill (crop to cover)"), value: "fill" },
                                    { text: qsTr("Stretch (ignore aspect)"), value: "stretch" }
                                ]
                                Accessible.name: kindRow.modelData.scalingName
                                // The daemon record arrives after construction and can
                                // change underneath (another client, migration), so the
                                // selection is re-synced on every change.
                                function sync() {
                                    currentIndex = indexOfValue(rendererDefaults.scaling(kindRow.modelData.kind));
                                }
                                Component.onCompleted: sync()
                                Connections {
                                    target: rendererDefaults
                                    function onChanged() { scalingBox.sync(); }
                                }
                                onActivated: rendererDefaults.setScaling(kindRow.modelData.kind, currentValue)
                            }
                            Controls.ComboBox {
                                id: fpsBox

                                Layout.preferredWidth: settingsPage.fpsColumnWidth
                                textRole: "text"
                                valueRole: "value"
                                model: [
                                    { text: qsTr("15 fps"), value: 15 },
                                    { text: qsTr("24 fps"), value: 24 },
                                    { text: qsTr("30 fps"), value: 30 },
                                    { text: qsTr("60 fps"), value: 60 }
                                ]
                                Accessible.name: kindRow.modelData.fpsName
                                function sync() {
                                    const index = indexOfValue(rendererDefaults.fps(kindRow.modelData.kind));
                                    currentIndex = index >= 0 ? index : indexOfValue(30);
                                }
                                Component.onCompleted: sync()
                                Connections {
                                    target: rendererDefaults
                                    function onChanged() { fpsBox.sync(); }
                                }
                                onActivated: rendererDefaults.setFps(kindRow.modelData.kind, currentValue)
                            }
                        }
                    }
                }

                SecondaryLabel {
                    Layout.fillWidth: true
                    text: qsTr("All renderers use the same graphics card as the desktop.")
                }
            }
        }
    }
}
