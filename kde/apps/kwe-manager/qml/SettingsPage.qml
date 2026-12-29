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

    readonly property var rendererKinds: [
        { kind: "scene", label: qsTr("Scene renderer") },
        { kind: "video", label: qsTr("Video renderer") },
        { kind: "web", label: qsTr("Web renderer") }
    ]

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
        settingsPage.flickable.contentY = Math.max(0, Math.min(ledSection.y,
            settingsPage.flickable.contentHeight - settingsPage.flickable.height));
    }

    ColumnLayout {
        spacing: Kirigami.Units.largeSpacing

        Kirigami.Heading {
            text: qsTr("Sound")
            level: 2
        }

        Controls.Switch {
            text: qsTr("Wallpaper audio")
            checked: settingsClient.audioOutput
            enabled: settingsClient.loaded && !settingsClient.busy
            Accessible.description: qsTr("Whether wallpapers may play sound. Turning this off silences video and scene wallpapers immediately.")
            Controls.ToolTip.visible: hovered
            Controls.ToolTip.text: Accessible.description
            onToggled: settingsClient.setAudioOutput(checked)
        }

        Controls.Label {
            Layout.fillWidth: true
            text: qsTr("Applies to all wallpapers on all displays. Web wallpapers are always silent.")
            wrapMode: Text.Wrap
            opacity: 0.8
        }

        Controls.Switch {
            text: qsTr("Audio-reactive wallpapers")
            checked: settingsClient.audioResponse
            enabled: settingsClient.loaded && !settingsClient.busy
            Accessible.description: qsTr("Whether wallpapers may listen to the sound your computer is playing so they can move with it. Turning this off stops every wallpaper from hearing system audio.")
            Controls.ToolTip.visible: hovered
            Controls.ToolTip.text: Accessible.description
            onToggled: settingsClient.setAudioResponse(checked)
        }

        Controls.Label {
            Layout.fillWidth: true
            text: qsTr("Lets wallpapers that support it visualize what you are playing. Only the sound your computer plays is used, never the microphone. On by default; a single wallpaper can be excluded with its audio permission on the wallpaper's detail page, which takes effect the next time that wallpaper starts.")
            wrapMode: Text.Wrap
            opacity: 0.8
        }

        Kirigami.Heading {
            text: qsTr("Performance")
            level: 2
        }

        Controls.Switch {
            text: qsTr("Pause while an app is fullscreen")
            checked: settingsClient.pauseWhenCovered
            enabled: settingsClient.loaded && !settingsClient.busy
            Accessible.description: qsTr("Pauses the wallpaper while a fullscreen application, such as a game, is on every display, and resumes when it leaves fullscreen.")
            Controls.ToolTip.visible: hovered
            Controls.ToolTip.text: Accessible.description
            onToggled: settingsClient.setPauseWhenCovered(checked)
        }

        Controls.Label {
            Layout.fillWidth: true
            text: qsTr("Saves CPU and GPU while you play a game or watch a video fullscreen. Maximized windows do not pause. With more than one display the wallpaper pauses only when every display has a fullscreen app, because all displays share one renderer. Needs KWin; the last frame stays on screen while paused.")
            wrapMode: Text.Wrap
            opacity: 0.8
        }

        Controls.Switch {
            text: qsTr("Pause while the displays are off")
            checked: settingsClient.pauseWhenDisplayOff
            enabled: settingsClient.loaded && !settingsClient.busy
            Accessible.description: qsTr("Pauses the wallpaper while every display is powered down by screen energy saving, and resumes when a display wakes.")
            Controls.ToolTip.visible: hovered
            Controls.ToolTip.text: Accessible.description
            onToggled: settingsClient.setPauseWhenDisplayOff(checked)
        }

        Controls.Label {
            Layout.fillWidth: true
            text: qsTr("Stops rendering while nothing is being shown. With more than one display the wallpaper pauses only when every display is off. The last frame is kept and shown again as soon as a display wakes.")
            wrapMode: Text.Wrap
            opacity: 0.8
        }

        Kirigami.InlineMessage {
            Layout.fillWidth: true
            type: Kirigami.MessageType.Error
            visible: settingsClient.errorMessage !== ""
            text: settingsClient.errorMessage
        }

        LedSyncSection {
            id: ledSection
            Layout.fillWidth: true
        }

        Kirigami.Heading {
            text: qsTr("Renderer defaults")
            level: 2
        }

        Controls.Label {
            Layout.fillWidth: true
            text: qsTr("Playlists apply every wallpaper of each type with these settings, and they preselect the scaling and frame-rate controls when you apply a wallpaper yourself. Lower frame rates use less CPU and GPU.")
            wrapMode: Text.Wrap
            opacity: 0.8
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
            spacing: Kirigami.Units.largeSpacing
            enabled: settingsClient.loaded

            Repeater {
                model: settingsPage.rendererKinds

                delegate: Controls.GroupBox {
                    id: kindBox

                    required property var modelData

                    Layout.fillWidth: true
                    title: kindBox.modelData.label

                    contentItem: Kirigami.FormLayout {
                        Controls.ComboBox {
                            id: scalingBox

                            Kirigami.FormData.label: qsTr("Scaling:")
                            textRole: "text"
                            valueRole: "value"
                            model: [
                                { text: qsTr("Aspect (fit, letterbox)"), value: "aspect" },
                                { text: qsTr("Fill (crop to cover)"), value: "fill" },
                                { text: qsTr("Stretch (ignore aspect)"), value: "stretch" }
                            ]
                            Accessible.name: qsTr("Default scaling mode for %1 wallpapers").arg(kindBox.modelData.kind)
                            // The daemon record arrives after construction and can
                            // change underneath (another client, migration), so the
                            // selection is re-synced on every change.
                            function sync() {
                                currentIndex = indexOfValue(rendererDefaults.scaling(kindBox.modelData.kind));
                            }
                            Component.onCompleted: sync()
                            Connections {
                                target: rendererDefaults
                                function onChanged() { scalingBox.sync(); }
                            }
                            onActivated: rendererDefaults.setScaling(kindBox.modelData.kind, currentValue)
                        }
                        Controls.ComboBox {
                            id: fpsBox

                            Kirigami.FormData.label: qsTr("Frame rate limit:")
                            textRole: "text"
                            valueRole: "value"
                            model: [
                                { text: qsTr("15 fps"), value: 15 },
                                { text: qsTr("24 fps"), value: 24 },
                                { text: qsTr("30 fps"), value: 30 },
                                { text: qsTr("60 fps"), value: 60 }
                            ]
                            Accessible.name: qsTr("Default frame rate limit for %1 wallpapers").arg(kindBox.modelData.kind)
                            Accessible.description: qsTr("Lower values use less CPU and GPU")
                            function sync() {
                                const index = indexOfValue(rendererDefaults.fps(kindBox.modelData.kind));
                                currentIndex = index >= 0 ? index : indexOfValue(30);
                            }
                            Component.onCompleted: sync()
                            Connections {
                                target: rendererDefaults
                                function onChanged() { fpsBox.sync(); }
                            }
                            onActivated: rendererDefaults.setFps(kindBox.modelData.kind, currentValue)
                        }
                    }
                }
            }
        }

        Controls.Label {
            Layout.fillWidth: true
            text: qsTr("All rendering runs on the system's active GPU; renderers inherit the compositor's device.")
            wrapMode: Text.Wrap
            opacity: 0.6
        }
    }
}
