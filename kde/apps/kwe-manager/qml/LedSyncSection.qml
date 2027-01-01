// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

// OpenRGB L4: the "LED Sync" section of the Settings page. Everything comes
// from the `ledSync` client (led.status / led.reprobe / settings.set {led});
// the daemon is the source of truth. OpenRGB is optional: with no SDK server
// running this section is calm information, never an error.
//
// The enable switch covers "off"; the mode picker therefore lists only the
// three lighting modes. A daemon whose stored mode is "off" (set outside the
// manager) shows "Off" in the picker until another mode is chosen.
ColumnLayout {
    id: section

    spacing: Kirigami.Units.largeSpacing

    readonly property bool ready: ledSync.support === "ready"
    readonly property var modes: [
        { value: "ambient", text: qsTr("Ambient"),
          description: qsTr("Each device takes the colors of the matching part of the wallpaper.") },
        { value: "spectrum", text: qsTr("Spectrum"),
          description: qsTr("Devices show the sound the system is playing as a moving spectrum. Needs audio.") },
        { value: "ambient+pulse", text: qsTr("Ambient + pulse"),
          description: qsTr("Wallpaper colors that brighten with the bass. Needs audio.") }
    ]
    readonly property var info: stateInfo()
    // Controllers OpenRGB reported minus the listed ones the user excluded
    // (ids of devices that are not connected right now do not count).
    readonly property int syncedCount: {
        // Exact count from the worker; the estimate below only serves an
        // older worker that does not report it.
        if (ledSync.drivenCount >= 0)
            return ledSync.drivenCount;
        const disabled = ledSync.disabledDevices;
        let excluded = 0;
        for (const device of ledSync.devices) {
            if (disabled.indexOf(device.id) >= 0)
                ++excluded;
        }
        return Math.max(0, Math.max(ledSync.deviceCount, ledSync.devices.length) - excluded);
    }

    function degradedText(reason) {
        switch (reason) {
        case "timeout": return qsTr("OpenRGB stopped answering in time.");
        case "disconnected": return qsTr("The connection to OpenRGB was lost.");
        case "io_error": return qsTr("A connection error occurred while talking to OpenRGB.");
        case "protocol_error": return qsTr("OpenRGB sent an answer LED sync could not understand.");
        case "unsupported_version": return qsTr("This OpenRGB version uses an SDK protocol LED sync does not support.");
        case "device_error": return qsTr("A device did not accept a color update.");
        case "worker_unresponsive": return qsTr("The LED sync helper stopped responding and will be restarted.");
        case "error": return qsTr("An unexpected error occurred.");
        default: return reason === "" ? qsTr("No reason was given.") : qsTr("Reason: %1.").arg(reason);
        }
    }

    // {icon, title, detail, busy, checkAgain} for the daemon state. Every
    // state has text and an icon, never color alone.
    function stateInfo() {
        const reason = ledSync.reason;
        switch (ledSync.state) {
        case "disabled":
            return { icon: "media-playback-stopped-symbolic", busy: false, checkAgain: false,
                     title: qsTr("LED sync is off"),
                     detail: qsTr("Turn it on to light up OpenRGB devices with the wallpaper.") };
        case "worker_unavailable":
            if (reason === "not_installed")
                return { icon: "state-warning-symbolic", busy: false, checkAgain: true,
                         title: qsTr("The LED sync helper is missing"),
                         detail: qsTr("kwe-led-worker was not found next to the wallpaper service. Reinstalling KDE Wallpaper Engine restores it.") };
            if (reason === "not_executable")
                return { icon: "state-warning-symbolic", busy: false, checkAgain: true,
                         title: qsTr("The LED sync helper cannot be started"),
                         detail: qsTr("kwe-led-worker next to the wallpaper service is not executable. Reinstalling KDE Wallpaper Engine restores it.") };
            if (reason === "restart_budget_exhausted")
                return { icon: "state-warning-symbolic", busy: false, checkAgain: true,
                         title: qsTr("The LED sync helper kept stopping"),
                         detail: qsTr("It stopped unexpectedly several times in a few minutes and was paused. “Check Again” starts it once more.") };
            return { icon: "state-information-symbolic", busy: false, checkAgain: false,
                     title: qsTr("LED sync is not available in this session"),
                     detail: qsTr("The wallpaper service was started without its LED sync helper (--no-led-worker).") };
        case "starting":
            return { icon: "", busy: true, checkAgain: false,
                     title: reason === "restarting" ? qsTr("Restarting the LED sync helper…")
                          : reason === "worker_stopping" ? qsTr("Restoring the previous lighting before starting again…")
                          : qsTr("Starting LED sync…"),
                     detail: "" };
        case "connecting":
            return { icon: "", busy: true, checkAgain: false,
                     title: qsTr("Looking for OpenRGB…"), detail: "" };
        case "server_absent":
            return { icon: "state-information-symbolic", busy: false, checkAgain: true,
                     title: qsTr("OpenRGB's SDK server is not running"),
                     detail: qsTr("LED sync is optional. To use it, open OpenRGB and choose SDK Server → Start Server, or start OpenRGB with “openrgb --server”. LED sync connects by itself once the server is running.") };
        case "active":
            if (reason === "display_off")
                return { icon: "media-playback-paused-symbolic", busy: false, checkAgain: false,
                         title: qsTr("Lights off while the displays are off"),
                         detail: qsTr("Devices are dark and light up again when a display wakes.") };
            if (reason === "waiting_for_source")
                return { icon: "state-information-symbolic", busy: false, checkAgain: false,
                         title: ledSync.mode === "spectrum" ? qsTr("Connected to OpenRGB — waiting for audio")
                                                            : qsTr("Connected to OpenRGB — waiting for a wallpaper"),
                         detail: (ledSync.mode === "spectrum"
                                  ? qsTr("Spectrum mode lights the devices once audio arrives.")
                                  : qsTr("Devices keep their own lighting until a wallpaper is showing."))
                             + " " + qsTr("%n device(s) found.", "", ledSync.deviceCount) };
            if (ledSync.deviceCount === 0)
                return { icon: "state-information-symbolic", busy: false, checkAgain: false,
                         title: qsTr("Connected to OpenRGB, but it reports no devices"),
                         detail: qsTr("Check that the Devices tab in OpenRGB lists them.") };
            return { icon: "state-ok-symbolic", busy: false, checkAgain: false,
                     title: qsTr("Syncing %n device(s) with OpenRGB", "", section.syncedCount),
                     detail: qsTr("%n device(s) found.", "", ledSync.deviceCount)
                         + (ledSync.protocolVersion > 0
                              ? " " + qsTr("OpenRGB SDK protocol version %1.").arg(ledSync.protocolVersion)
                              : "") };
        case "off":
            // R7: follow the documented state/reason only; `off` with no
            // reason is the user's own mode Off even while the raw pause
            // verdict holds.
            if (ledSync.showsPaused)
                return { icon: "media-playback-paused-symbolic", busy: false, checkAgain: false,
                         title: qsTr("Paused"),
                         detail: qsTr("Paused while a fullscreen app covers the desktop or the displays are off. Devices show their own lighting until the wallpaper resumes.") };
            return { icon: "media-playback-stopped-symbolic", busy: false, checkAgain: false,
                     title: qsTr("Mode is Off"),
                     detail: qsTr("Connected to OpenRGB; devices keep their own lighting. Choose a mode to sync them.") };
        case "degraded":
            return { icon: "state-warning-symbolic", busy: false, checkAgain: true,
                     title: qsTr("LED sync is having trouble"),
                     detail: qsTr("%1 It keeps retrying by itself.").arg(degradedText(reason)) };
        default:
            return { icon: "help-contextual-symbolic", busy: false, checkAgain: false,
                     title: qsTr("LED sync reported an unfamiliar state"),
                     detail: qsTr("State “%1”. A newer version of this app may describe it.").arg(ledSync.state) };
        }
    }

    ColumnLayout {
        Layout.fillWidth: true
        spacing: Kirigami.Units.smallSpacing

        Kirigami.Heading {
            text: qsTr("LED Sync")
            level: 2
        }
        SecondaryLabel {
            Layout.fillWidth: true
            text: qsTr("Lights keyboards, fans and LED strips with the wallpaper’s colors through OpenRGB. Optional: nothing changes unless OpenRGB’s SDK server is running.")
        }
    }

    // Daemon-level availability (loading / older daemon / no answer).
    RowLayout {
        Layout.fillWidth: true
        visible: !section.ready
        spacing: Kirigami.Units.smallSpacing

        Controls.BusyIndicator {
            visible: ledSync.support === "loading"
            running: visible
            Layout.preferredWidth: Kirigami.Units.iconSizes.smallMedium
            Layout.preferredHeight: Kirigami.Units.iconSizes.smallMedium
            Accessible.name: qsTr("Checking LED sync")
        }
        Kirigami.Icon {
            visible: ledSync.support !== "loading"
            source: ledSync.support === "unreachable" ? "state-warning-symbolic" : "state-information-symbolic"
            Layout.preferredWidth: Kirigami.Units.iconSizes.smallMedium
            Layout.preferredHeight: Kirigami.Units.iconSizes.smallMedium
            Accessible.ignored: true
        }
        Controls.Label {
            Layout.fillWidth: true
            wrapMode: Text.Wrap
            text: {
                switch (ledSync.support) {
                case "loading": return qsTr("Checking LED sync…");
                case "unsupported": return qsTr("LED sync needs a newer wallpaper service. Update KDE Wallpaper Engine and restart its service to use it.");
                case "unavailable": return qsTr("LED sync is unavailable because the wallpaper service is running without its supervisor.");
                default: return qsTr("The wallpaper service is not responding, so the LED sync state is unknown. It is checked again every few seconds while this page is open.");
                }
            }
        }
    }

    ColumnLayout {
        Layout.fillWidth: true
        visible: section.ready
        spacing: Kirigami.Units.smallSpacing

        Controls.Switch {
            text: qsTr("Sync OpenRGB lighting with the wallpaper")
            checked: ledSync.enabled
            Accessible.description: enableHelp.text
            onToggled: ledSync.setEnabled(checked)
        }
        SecondaryLabel {
            id: enableHelp
            Layout.fillWidth: true
            text: qsTr("Uses OpenRGB whenever its SDK server is running. When off, devices keep their own lighting.")
        }
    }

    // State line: icon + title + detail, and "Check Again" where it helps.
    RowLayout {
        Layout.fillWidth: true
        visible: section.ready
        spacing: Kirigami.Units.largeSpacing

        Item {
            Layout.alignment: Qt.AlignTop
            Layout.preferredWidth: Kirigami.Units.iconSizes.medium
            Layout.preferredHeight: Kirigami.Units.iconSizes.medium

            Controls.BusyIndicator {
                anchors.fill: parent
                visible: section.info.busy
                running: visible
                Accessible.name: section.info.title
            }
            Kirigami.Icon {
                anchors.fill: parent
                visible: !section.info.busy
                source: section.info.icon
                Accessible.ignored: true
            }
        }

        ColumnLayout {
            Layout.fillWidth: true
            spacing: 0

            Controls.Label {
                id: stateTitle
                Layout.fillWidth: true
                text: section.info.title
                font.bold: true
                wrapMode: Text.Wrap
                Accessible.role: Accessible.StaticText
                Accessible.name: qsTr("LED sync status: %1").arg(text)
                // Only real changes reach this: a poll with the same state
                // leaves the text as it is.
                onTextChanged: if (section.ready && section.visible
                                   && stateTitle.Accessible.announce)
                    stateTitle.Accessible.announce(stateTitle.text)
            }
            Controls.Label {
                Layout.fillWidth: true
                visible: text !== ""
                text: section.info.detail
                wrapMode: Text.Wrap
            }
        }

        Controls.Button {
            Layout.alignment: Qt.AlignTop
            visible: section.info.checkAgain
            enabled: ledSync.canReprobe
            icon.name: "view-refresh-symbolic"
            text: qsTr("Check Again")
            Accessible.description: qsTr("Looks for OpenRGB’s SDK server now, or starts the helper again")
            Controls.ToolTip.visible: hovered || visualFocus
            Controls.ToolTip.text: Accessible.description
            onClicked: ledSync.reprobe()
        }
    }

    // Audio hint (review fixes C2): capture runs while LED sync is connected
    // to OpenRGB in an audio mode, so "active" without audio means either
    // nothing is playing or capture is not reaching LED sync.
    Kirigami.InlineMessage {
        Layout.fillWidth: true
        type: Kirigami.MessageType.Information
        visible: section.ready && ledSync.audioHint !== ""
        text: ledSync.audioHint === "nothing_playing"
            ? (ledSync.mode === "spectrum"
               ? qsTr("Nothing is playing right now. Spectrum lights the devices as soon as sound plays.")
               : qsTr("Nothing is playing right now, so Ambient + pulse shows steady wallpaper colors until sound plays."))
            : qsTr("No audio is reaching LED sync right now. System audio capture starts automatically while LED sync is connected in this mode; it may still be starting, or it could not capture the audio output. Until audio arrives, Spectrum stays dark and Ambient + pulse shows steady wallpaper colors.")
    }

    ColumnLayout {
        Layout.fillWidth: true
        visible: section.ready
        enabled: ledSync.enabled
        spacing: Kirigami.Units.largeSpacing

        ColumnLayout {
            Layout.fillWidth: true
            spacing: Kirigami.Units.smallSpacing

            Controls.Label {
                text: qsTr("Mode")
            }
            Controls.ComboBox {
                id: modeBox
                Layout.preferredWidth: Kirigami.Units.gridUnit * 14
                textRole: "text"
                valueRole: "value"
                model: section.modes
                currentIndex: indexOfValue(ledSync.mode)
                displayText: currentIndex < 0 ? qsTr("Off") : currentText
                Accessible.name: qsTr("Mode")
                Accessible.description: modeHelp.text
                onActivated: ledSync.setMode(currentValue)
            }
            SecondaryLabel {
                id: modeHelp
                Layout.fillWidth: true
                text: modeBox.currentIndex < 0
                    ? qsTr("Off: devices keep their own lighting. Choose a mode to sync them.")
                    : section.modes[modeBox.currentIndex].description
            }
        }

        ColumnLayout {
            Layout.fillWidth: true
            spacing: Kirigami.Units.smallSpacing

            Controls.Label {
                text: qsTr("Brightness")
            }
            RowLayout {
                spacing: Kirigami.Units.smallSpacing

                Controls.Slider {
                    id: brightnessSlider
                    from: 0
                    to: 100
                    stepSize: 5
                    snapMode: Controls.Slider.SnapAlways
                    value: ledSync.brightness
                    Layout.preferredWidth: Kirigami.Units.gridUnit * 14
                    Accessible.name: qsTr("Brightness")
                    Accessible.description: brightnessHelp.text
                    onMoved: ledSync.setBrightness(Math.round(value))
                }
                Controls.Label {
                    text: qsTr("%1 %").arg(Math.round(brightnessSlider.value))
                    Layout.minimumWidth: Kirigami.Units.gridUnit * 3
                    Accessible.ignored: true
                }
            }
            SecondaryLabel {
                id: brightnessHelp
                Layout.fillWidth: true
                text: qsTr("Upper limit for LED brightness.")
            }
        }

        ColumnLayout {
            Layout.fillWidth: true
            spacing: Kirigami.Units.smallSpacing

            Controls.Label {
                text: qsTr("Update Rate")
            }
            Controls.SpinBox {
                from: 1
                to: 20
                value: ledSync.rateHz
                editable: true
                textFromValue: function(value) { return qsTr("%1 Hz").arg(value); }
                valueFromText: function(text) { return parseInt(text, 10); }
                Accessible.name: qsTr("Update Rate")
                Accessible.description: rateHelp.text
                onValueModified: ledSync.setRateHz(value)
            }
            SecondaryLabel {
                id: rateHelp
                Layout.fillWidth: true
                text: qsTr("Light changes per second, from 1 to 20. Some devices stutter at high rates; 10 is a good default.")
            }
        }

        ColumnLayout {
            Layout.fillWidth: true
            spacing: Kirigami.Units.smallSpacing

            Controls.Switch {
                text: qsTr("Turn the lights off while the displays are off")
                checked: ledSync.offWhenDisplayOff
                Accessible.description: offHelp.text
                onToggled: ledSync.setOffWhenDisplayOff(checked)
            }
            SecondaryLabel {
                id: offHelp
                Layout.fillWidth: true
                text: qsTr("Synced devices go dark and light up again when a display wakes.")
            }
        }

        ColumnLayout {
            Layout.fillWidth: true
            spacing: Kirigami.Units.smallSpacing

            Controls.Switch {
                text: qsTr("Game mode: follow the screen while an app is fullscreen")
                checked: ledSync.gameMode
                Accessible.description: gameHelp.text
                onToggled: ledSync.setGameMode(checked)
            }
            SecondaryLabel {
                id: gameHelp
                Layout.fillWidth: true
                text: qsTr("While a game or video fills every display, the lights take the screen’s colors in the same layout. When off, devices return to their own lighting during that time.")
            }
        }

        ColumnLayout {
            Layout.fillWidth: true
            spacing: Kirigami.Units.smallSpacing

            Controls.Switch {
                id: whiteSwitch
                text: qsTr("Hold selected lights white")
                checked: ledSync.whiteLight
                Accessible.description: whiteHelp.text
                onToggled: ledSync.setWhiteLight(checked)
            }
            SecondaryLabel {
                id: whiteHelp
                Layout.fillWidth: true
                text: qsTr("Selected lights leave sync and stay white at full brightness until this is switched off. Change the shortcut (by default Meta+Ctrl+Alt+L) in System Settings → Shortcuts → KDE Wallpaper Engine → “Toggle White Light”.")
            }
            RowLayout {
                Layout.fillWidth: true
                visible: ledSync.whiteDevices.length === 0
                spacing: Kirigami.Units.smallSpacing

                Kirigami.Icon {
                    source: ledSync.whiteLight ? "state-warning-symbolic" : "state-information-symbolic"
                    Layout.alignment: Qt.AlignTop
                    Layout.preferredWidth: Kirigami.Units.iconSizes.small
                    Layout.preferredHeight: Kirigami.Units.iconSizes.small
                    Accessible.ignored: true
                }
                Controls.Label {
                    Layout.fillWidth: true
                    wrapMode: Text.Wrap
                    text: !deviceList.visible ? qsTr("No lights selected.")
                        : ledSync.whiteLight
                            ? qsTr("No lights selected, so nothing is held white. Check “White light” for a device under Devices.")
                            : qsTr("No lights selected. Check “White light” for a device under Devices.")
                }
            }
        }

        ColumnLayout {
            Layout.fillWidth: true
            spacing: Kirigami.Units.smallSpacing

            Controls.Label {
                text: qsTr("White Temperature")
            }
            RowLayout {
                spacing: Kirigami.Units.smallSpacing

                SecondaryLabel {
                    text: qsTr("Warm")
                    Accessible.ignored: true
                }
                Controls.Slider {
                    id: temperatureSlider
                    from: 2200
                    to: 6500
                    stepSize: 100
                    snapMode: Controls.Slider.SnapAlways
                    value: ledSync.whiteTemperature
                    Layout.preferredWidth: Kirigami.Units.gridUnit * 14
                    Accessible.name: qsTr("White Temperature")
                    Accessible.description: temperatureHelp.text
                    onMoved: ledSync.setWhiteTemperature(Math.round(value))
                }
                SecondaryLabel {
                    text: qsTr("Cool")
                    Accessible.ignored: true
                }
                Controls.Label {
                    text: qsTr("%1 K").arg(Math.round(temperatureSlider.value))
                    Layout.leftMargin: Kirigami.Units.smallSpacing
                    Layout.minimumWidth: Kirigami.Units.gridUnit * 3
                    Accessible.ignored: true
                }
            }
            SecondaryLabel {
                id: temperatureHelp
                Layout.fillWidth: true
                text: qsTr("How warm or cool the white light is. Lights already held white change too.")
            }
        }

        ColumnLayout {
            Layout.fillWidth: true
            spacing: Kirigami.Units.smallSpacing

            Controls.Switch {
                text: qsTr("Show wallpaper colors at full brightness")
                checked: ledSync.fullBrightness
                Accessible.description: fullHelp.text
                onToggled: ledSync.setFullBrightness(checked)
            }
            SecondaryLabel {
                id: fullHelp
                Layout.fillWidth: true
                text: qsTr("The lights selected for white light follow the wallpaper at full brightness instead, whatever the brightness limit. Turning this on turns white light off, and the other way round. Both are also in the Library’s More menu.")
            }
        }
    }

    ColumnLayout {
        id: deviceList
        Layout.fillWidth: true
        visible: section.ready && ledSync.hasWorkerStatus && ledSync.devices.length > 0
        enabled: ledSync.enabled
        spacing: Kirigami.Units.largeSpacing

        ColumnLayout {
            Layout.fillWidth: true
            spacing: Kirigami.Units.smallSpacing

            Kirigami.Heading {
                text: qsTr("Devices")
                level: 3
            }
            SecondaryLabel {
                Layout.fillWidth: true
                text: qsTr("“Sync” makes a device follow the wallpaper; unchecked devices are left alone. “White light” picks the devices for white light and full brightness.")
            }
        }

        Repeater {
            // Keyed on the count, so a status poll that changes a device does
            // not rebuild the rows under a focused check box.
            model: ledSync.devices.length

            delegate: RowLayout {
                id: deviceRow

                required property int index
                // Empty for the instant the list shrinks before the count does.
                readonly property var device: ledSync.devices[index]
                    ?? ({ id: "", name: "", vendor: "", leds: 0, whiteActive: false })
                readonly property bool synced: ledSync.disabledDevices.indexOf(device.id) < 0
                readonly property bool holdingWhite: synced && ledSync.enabled
                    && ledSync.whiteLight && device.whiteActive
                readonly property string details: {
                    const leds = qsTr("%n LED(s)", "", device.leds);
                    return device.vendor !== ""
                        ? qsTr("%1 · %2").arg(device.vendor).arg(leds)
                        : leds;
                }

                spacing: Kirigami.Units.largeSpacing

                ColumnLayout {
                    Layout.preferredWidth: Kirigami.Units.gridUnit * 18
                    Layout.maximumWidth: Kirigami.Units.gridUnit * 18
                    spacing: 0

                    Controls.Label {
                        Layout.fillWidth: true
                        text: deviceRow.device.name
                        textFormat: Text.PlainText
                        wrapMode: Text.Wrap
                    }
                    SecondaryLabel {
                        Layout.fillWidth: true
                        text: deviceRow.details
                    }
                    RowLayout {
                        visible: deviceRow.holdingWhite
                        spacing: Kirigami.Units.smallSpacing

                        Kirigami.Icon {
                            source: "brightness-high-symbolic"
                            Layout.preferredWidth: Kirigami.Units.iconSizes.small
                            Layout.preferredHeight: Kirigami.Units.iconSizes.small
                            Accessible.ignored: true
                        }
                        SecondaryLabel {
                            text: qsTr("Holding white")
                            Accessible.name: qsTr("%1: holding white").arg(deviceRow.device.name)
                        }
                    }
                    SecondaryLabel {
                        Layout.fillWidth: true
                        visible: !deviceRow.synced
                        text: qsTr("Not synced, so white light leaves this device alone too.")
                    }
                }

                Controls.CheckBox {
                    text: qsTr("Sync")
                    checked: deviceRow.synced
                    Accessible.name: qsTr("Sync %1").arg(deviceRow.device.name)
                    Accessible.description: deviceRow.details
                    onToggled: ledSync.setDeviceEnabled(deviceRow.device.id, checked)
                }

                Controls.CheckBox {
                    text: qsTr("White light")
                    enabled: deviceRow.synced
                    checked: ledSync.whiteDevices.indexOf(deviceRow.device.id) >= 0
                    Accessible.name: qsTr("White light for %1").arg(deviceRow.device.name)
                    onToggled: ledSync.setWhiteDevice(deviceRow.device.id, checked)
                }
            }
        }

        SecondaryLabel {
            Layout.fillWidth: true
            visible: ledSync.devicesTruncated
            text: qsTr("Only the first %1 of %n device(s) are listed. Devices not shown here stay synced.",
                       "", Math.max(ledSync.deviceCount, ledSync.devices.length))
                .arg(ledSync.devices.length)
        }
    }
}
