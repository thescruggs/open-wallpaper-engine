// SPDX-License-Identifier: GPL-3.0-or-later
// KWE Terminal: SDDM greeter that plays a random clip from the KDE
// Wallpaper Engine login pool (filled by kwe-sddm-sync) behind a
// green-phosphor CRT terminal, tube shape and all. The greeter only lists a directory and plays H.264;
// no wallpaper content is parsed or rendered here.
import QtQuick
import QtQuick.Effects
import QtMultimedia
import QtQml.Models
import Qt.labs.folderlistmodel

Rectangle {
    id: root

    width: 1920
    height: 1080
    color: cfg("fallbackColor", "#05070a")

    // SDDM sets primaryScreen per view; the login lives on the primary only.
    readonly property bool isPrimary: typeof primaryScreen === "undefined" || primaryScreen
    readonly property color accent: cfg("accent", "#33ff66")
    // A monochrome tube has one phosphor: dim and hot shades of the accent
    // stand in for the secondary and danger colours.
    readonly property bool monochrome: String(cfg("monochrome", "true")) === "true"
    readonly property color secondary: monochrome ? Qt.darker(accent, 1.4) : cfg("secondary", "#00e5ff")
    readonly property color danger: monochrome ? Qt.lighter(accent, 1.55) : cfg("danger", "#ff3355")
    readonly property color glassDark: "#020503"
    readonly property bool scanlines: String(cfg("scanlines", "true")) === "true"
    // Barrel distortion of the text in the tube; 0 turns the shader off.
    readonly property real curvature: Math.max(0, Math.min(0.3, Number(cfg("curvature", "0.08"))))
    // Size of the clock-only tube on the other screens.
    readonly property real idleScale: Math.max(0.3, Math.min(1, Number(cfg("idleScale", "0.62"))))
    readonly property string mono: cfg("font", "Hack")
    readonly property real unit: Math.max(12, Math.min(width / 110, height / 48))
    // The daemon supplies sddm.hostName; preview (--test-mode) has none, so
    // fall back to the marker kwe-sddm-sync writes, then theme.conf.
    readonly property string host: sddm.hostName || poolHost || cfg("hostname", "localhost")
    property string poolHost: ""

    // Picked pool entry, parsed from "<kind>-<id>--<Title-Slug>.mp4".
    property url clipUrl: ""
    property url posterUrl: ""
    property string clipKind: ""
    property string clipId: ""
    property string clipTitle: ""

    property int userIndex: Math.max(0, userModel.lastIndex)
    property int sessionIndex: Math.max(0, sessionModel.lastIndex)
    // Filled as the Instantiators create rows; objectAt() alone is not a
    // notifiable dependency, so bindings read these instead.
    property var userNames: []
    property var sessionNames: []
    property int failures: 0
    property bool busy: false

    function cfg(key, fallback) {
        const value = config.stringValue ? config.stringValue(key) : config[key];
        return value !== undefined && value !== null && value !== "" ? value : fallback;
    }

    function tint(c, k, a) {
        return "rgba(" + Math.round(c.r * 255 * k) + "," + Math.round(c.g * 255 * k) + ","
            + Math.round(c.b * 255 * k) + "," + a + ")";
    }

    function pickClip() {
        if (pool.count === 0)
            return;
        const index = Math.floor(Math.random() * pool.count);
        const base = String(pool.get(index, "fileBaseName"));
        clipUrl = pool.get(index, "fileUrl");
        posterUrl = String(clipUrl).replace(/\.mp4$/, ".jpg");
        const split = base.indexOf("--");
        const head = split >= 0 ? base.slice(0, split) : base;
        const dash = head.indexOf("-");
        clipKind = dash >= 0 ? head.slice(0, dash) : "wallpaper";
        clipId = dash >= 0 ? head.slice(dash + 1) : "";
        clipTitle = split >= 0 ? base.slice(split + 2).replace(/-/g, " ") : base;
    }

    function userName(i) {
        return userNames[i] || "";
    }

    function sessionName(i) {
        return sessionNames[i] || "default";
    }

    function cycleUser(step) {
        if (userModel.count === 0)
            return;
        userIndex = (userIndex + step + userModel.count) % userModel.count;
        loginField.text = userName(userIndex);
        passwordField.text = "";
    }

    function cycleSession(step) {
        if (sessionModel.count === 0)
            return;
        sessionIndex = (sessionIndex + step + sessionModel.count) % sessionModel.count;
    }

    function authenticate() {
        if (busy || loginField.text.length === 0)
            return;
        busy = true;
        status.show("authenticating " + loginField.text + "@" + host + " ...", secondary, false);
        sddm.login(loginField.text, passwordField.text, sessionIndex);
    }

    FolderListModel {
        id: pool

        folder: "file://" + root.cfg("poolDir", "/var/lib/kwe-sddm/pool")
        nameFilters: ["*.mp4"]
        showDirs: false
        showHidden: false
        // Ready can arrive before the rows do; pick on the first non-empty count.
        onCountChanged: if (count > 0 && root.clipUrl == "") root.pickClip()
    }

    FolderListModel {
        // "<hostname>.host": a name-only marker; nothing is read from it.
        folder: pool.folder
        nameFilters: ["*.host"]
        showDirs: false
        onCountChanged: if (count > 0) root.poolHost = String(get(0, "fileBaseName"))
    }

    Instantiator {
        id: users

        model: userModel
        delegate: QtObject {
            required property string name
        }
        onObjectAdded: (index, object) => {
            const names = root.userNames.slice();
            names[index] = object.name;
            root.userNames = names;
        }
    }

    Instantiator {
        id: sessions

        model: sessionModel
        delegate: QtObject {
            required property string name
        }
        onObjectAdded: (index, object) => {
            const names = root.sessionNames.slice();
            names[index] = object.name;
            root.sessionNames = names;
        }
    }

    Connections {
        target: sddm

        function onLoginSucceeded() {
            status.show("ACCESS GRANTED :: spawning session", root.accent, false);
        }

        function onLoginFailed() {
            root.busy = false;
            root.failures += 1;
            passwordField.text = "";
            passwordField.forceActiveFocus();
            status.show("ACCESS DENIED :: attempt " + root.failures, root.danger, true);
            shake.restart();
        }
    }

    // ---- background: poster, then the looping clip over it ----

    Image {
        anchors.fill: parent
        source: root.posterUrl
        fillMode: Image.PreserveAspectCrop
        asynchronous: true
        visible: status === Image.Ready
    }

    Video {
        id: clip

        anchors.fill: parent
        source: root.clipUrl
        fillMode: VideoOutput.PreserveAspectCrop
        loops: MediaPlayer.Infinite
        muted: true
        autoPlay: true
        opacity: playbackState === MediaPlayer.PlayingState ? 1 : 0
        Behavior on opacity { NumberAnimation { duration: 600 } }
    }

    // Fallback when the pool is empty: a slowly scrolling grid. Painted
    // once and moved, since repainting a full-screen Canvas every frame
    // starves the UI thread (the boot log's typewriter timer stalls).
    Item {
        anchors.fill: parent
        clip: true
        visible: root.clipUrl == ""

        Canvas {
            id: grid

            width: parent.width
            height: parent.height + 48
            onWidthChanged: requestPaint()
            onHeightChanged: requestPaint()
            NumberAnimation on y { from: -48; to: 0; duration: 4000; loops: Animation.Infinite; running: grid.parent.visible }
            onPaint: {
                const ctx = getContext("2d");
                ctx.clearRect(0, 0, width, height);
                ctx.strokeStyle = Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.08);
                ctx.lineWidth = 1;
                ctx.beginPath();
                for (let x = 0; x < width; x += 48) {
                    ctx.moveTo(x + 0.5, 0); ctx.lineTo(x + 0.5, height);
                }
                for (let y = 0; y < height; y += 48) {
                    ctx.moveTo(0, y + 0.5); ctx.lineTo(width, y + 0.5);
                }
                ctx.stroke();
            }
        }
    }

    // ---- over the clip: dim and vignette ----

    Rectangle {
        anchors.fill: parent
        color: "black"
        opacity: Number(root.cfg("dim", "0.35"))
    }

    Canvas {
        // Vignette, painted once per resize.
        anchors.fill: parent
        onWidthChanged: requestPaint()
        onHeightChanged: requestPaint()
        onPaint: {
            const ctx = getContext("2d");
            ctx.reset();
            const r = Math.max(width, height) * 0.75;
            const g = ctx.createRadialGradient(width / 2, height / 2, r * 0.35, width / 2, height / 2, r);
            g.addColorStop(0, "rgba(0,0,0,0)");
            g.addColorStop(1, "rgba(0,0,0,0.85)");
            ctx.fillStyle = g;
            ctx.fillRect(0, 0, width, height);
        }
    }

    QtObject {
        id: clock

        property date now: new Date()
        property Timer tick: Timer { interval: 1000; running: true; repeat: true; onTriggered: clock.now = new Date() }
    }

    // ---- the tube: a 4:3 phosphor CRT holding the clock and the login ----
    //
    // Same look as lockscreen/ (LockScreenUi.qml). The primary screen gets
    // the login terminal; the others get a scaled-down tube with the clock.

    Item {
        id: crt

        readonly property real bezel: root.unit * 1.3
        // How far each glass edge bows outwards, and the corner rounding.
        readonly property real bulge: root.unit * 1.1
        readonly property real corner: root.unit * 3
        readonly property real glassH: Math.min(root.unit * 40, root.height * 0.86 - 2 * bezel)
        readonly property real glassW: Math.min(glassH * 4 / 3, root.width - root.unit * 4)
        readonly property real targetScale: root.isPrimary ? 1 : root.idleScale
        property real baseX: (root.width - width) / 2

        // The glass outline: a rectangle whose four sides bow outwards.
        function glassPath(ctx) {
            const b = bulge, r = corner;
            const l = bezel + b, t = bezel + b;
            const rt = bezel + glassW - b, bt = bezel + glassH - b;
            const cx = bezel + glassW / 2, cy = bezel + glassH / 2;
            ctx.beginPath();
            ctx.moveTo(l + r, t);
            ctx.quadraticCurveTo(cx, t - 2 * b, rt - r, t);
            ctx.quadraticCurveTo(rt, t, rt, t + r);
            ctx.quadraticCurveTo(rt + 2 * b, cy, rt, bt - r);
            ctx.quadraticCurveTo(rt, bt, rt - r, bt);
            ctx.quadraticCurveTo(cx, bt + 2 * b, l + r, bt);
            ctx.quadraticCurveTo(l, bt, l, bt - r);
            ctx.quadraticCurveTo(l - 2 * b, cy, l, t + r);
            ctx.quadraticCurveTo(l, t, l + r, t);
            ctx.closePath();
        }

        width: glassW + 2 * bezel
        height: glassH + 2 * bezel
        x: baseX
        y: (root.height - height) / 2
        scale: targetScale

        SequentialAnimation {
            id: shake

            NumberAnimation { target: crt; property: "x"; to: crt.baseX - 14; duration: 40 }
            NumberAnimation { target: crt; property: "x"; to: crt.baseX + 12; duration: 50 }
            NumberAnimation { target: crt; property: "x"; to: crt.baseX - 8; duration: 50 }
            NumberAnimation { target: crt; property: "x"; to: crt.baseX + 4; duration: 50 }
            NumberAnimation { target: crt; property: "x"; to: crt.baseX; duration: 40 }
        }

        Canvas {
            // Housing and the unlit glass, under the text.
            anchors.fill: parent
            onWidthChanged: requestPaint()
            onHeightChanged: requestPaint()
            onPaint: {
                const ctx = getContext("2d");
                ctx.reset();
                const housing = ctx.createLinearGradient(0, 0, 0, height);
                housing.addColorStop(0, "#3a3b33");
                housing.addColorStop(1, "#15160f");
                ctx.fillStyle = housing;
                ctx.beginPath();
                ctx.roundedRect(0.5, 0.5, width - 1, height - 1, crt.bezel * 1.9, crt.bezel * 1.9);
                ctx.fill();
                ctx.lineWidth = 1;
                ctx.strokeStyle = "rgba(255,255,255,0.10)";
                ctx.stroke();

                // Phosphor never goes fully black: a faint glow, brightest
                // in the middle of the tube.
                crt.glassPath(ctx);
                const cx = width / 2, cy = height / 2;
                const glass = ctx.createRadialGradient(cx, cy, 0, cx, cy, Math.max(width, height) * 0.62);
                glass.addColorStop(0, root.tint(root.accent, 0.15, 0.96));
                glass.addColorStop(1, root.tint(root.accent, 0.02, 0.97));
                ctx.fillStyle = glass;
                ctx.fill();
                // The lip where the glass meets the housing.
                ctx.lineWidth = root.unit * 0.45;
                ctx.strokeStyle = "rgba(0,0,0,0.85)";
                ctx.stroke();
                ctx.lineWidth = 1;
                ctx.strokeStyle = root.tint(root.accent, 0.5, 0.35);
                ctx.stroke();
            }
        }

        Item {
            id: picture

            anchors.fill: parent

            SequentialAnimation on opacity {
                // Mains flicker.
                loops: Animation.Infinite
                NumberAnimation { to: 0.93; duration: 60 }
                NumberAnimation { to: 1; duration: 90 }
                PauseAnimation { duration: 2300 }
                NumberAnimation { to: 0.96; duration: 40 }
                NumberAnimation { to: 1; duration: 70 }
                PauseAnimation { duration: 4100 }
            }

            Item {
                id: screen

                // Inside the bowed, rounded glass outline.
                anchors.fill: parent
                anchors.margins: crt.bezel + crt.bulge + root.unit * 1.9

                // ---- other screens: big clock ----

                Column {
                    anchors.centerIn: parent
                    spacing: root.unit * 0.7
                    visible: !root.isPrimary

                    HackerText {
                        anchors.horizontalCenter: parent.horizontalCenter
                        text: Qt.formatTime(clock.now, "HH:mm")
                        font.pixelSize: root.unit * 11
                        font.bold: true
                        color: root.accent
                        glow: true
                    }
                    HackerText {
                        anchors.horizontalCenter: parent.horizontalCenter
                        text: Qt.formatDate(clock.now, "yyyy-MM-dd  dddd").toLowerCase()
                        font.pixelSize: root.unit * 1.9
                        glow: true
                    }
                    Item { width: 1; height: root.unit * 0.6 }
                    HackerText {
                        anchors.horizontalCenter: parent.horizontalCenter
                        text: "kwe://" + root.host
                        font.pixelSize: root.unit * 1.5
                    }
                }

                // ---- primary screen: header with the clock, login, power ----

                Item {
                    anchors.fill: parent
                    visible: root.isPrimary

                    Item {
                        id: header

                        anchors { left: parent.left; right: parent.right; top: parent.top }
                        height: topClock.height

                        Column {
                            anchors.left: parent.left
                            anchors.verticalCenter: parent.verticalCenter
                            spacing: root.unit * 0.2

                            HackerText {
                                text: "kwe://" + root.host
                                color: root.accent
                                font.pixelSize: root.unit * 1.1
                                font.bold: true
                                glow: true
                            }
                            HackerText {
                                text: "tty1 :: " + root.sessionName(root.sessionIndex).toLowerCase()
                                      + (keyboard.layouts.length > 1 ? " :: kbd " + keyboard.layouts[keyboard.currentLayout].shortName : "")
                            }
                        }

                        Column {
                            id: topClock

                            anchors.right: parent.right
                            spacing: root.unit * 0.1

                            HackerText {
                                anchors.right: parent.right
                                text: Qt.formatTime(clock.now, "HH:mm:ss")
                                font.pixelSize: root.unit * 3.2
                                font.bold: true
                                color: root.accent
                                glow: true
                            }
                            HackerText {
                                anchors.right: parent.right
                                text: Qt.formatDate(clock.now, "yyyy-MM-dd  dddd").toLowerCase()
                            }
                        }
                    }

                    Rectangle {
                        id: rule

                        anchors { left: parent.left; right: parent.right; top: header.bottom; topMargin: root.unit * 0.8 }
                        height: Math.max(1, root.unit * 0.1)
                        color: root.secondary
                    }

                    Column {
                        id: termColumn

                        anchors { left: parent.left; right: parent.right; top: rule.bottom; topMargin: root.unit * 1.2 }
                        spacing: root.unit * 0.45

                        HackerText {
                            text: "secure-shell :: auth :: " + root.host
                            color: root.accent
                            font.bold: true
                        }

                        Item { width: 1; height: root.unit * 0.1 }

                        BootLog {
                            id: boot

                            width: parent.width
                            lines: [
                                "[ OK ] link established :: " + root.host,
                                "[ OK ] wallpaper engine :: " + (root.clipUrl != ""
                                    ? (root.cfg("showWallpaperTitle", "true") === "true" ? root.clipTitle : "clip")
                                      + "  <" + root.clipKind + (root.clipId ? " #" + root.clipId : "") + ">"
                                    : "login pool empty — run kwe-sddm-sync"),
                                "[ OK ] entropy pool seeded :: " + Math.floor(Math.random() * 0xffffffff).toString(16),
                                "[ .. ] awaiting credentials"
                            ]
                            onFinished: loginField.forceActiveFocus()
                        }

                        Item { width: 1; height: root.unit * 0.3 }

                        PromptRow {
                            label: "login"
                            width: parent.width
                            field: LineInput {
                                id: loginField

                                text: root.userName(root.userIndex) || userModel.lastUser
                                Accessible.name: qsTr("User name")
                                KeyNavigation.tab: passwordField
                                Keys.onUpPressed: root.cycleUser(-1)
                                Keys.onDownPressed: root.cycleUser(1)
                                Keys.onReturnPressed: passwordField.forceActiveFocus()
                                Keys.onEnterPressed: passwordField.forceActiveFocus()
                            }
                        }

                        PromptRow {
                            label: "password"
                            width: parent.width
                            field: LineInput {
                                id: passwordField

                                echoMode: TextInput.Password
                                passwordCharacter: "*"
                                Accessible.name: qsTr("Password")
                                KeyNavigation.tab: sessionPicker
                                KeyNavigation.backtab: loginField
                                Keys.onReturnPressed: root.authenticate()
                                Keys.onEnterPressed: root.authenticate()
                            }
                        }

                        PromptRow {
                            label: "session"
                            width: parent.width
                            field: FocusScope {
                                id: sessionPicker

                                height: sessionText.height
                                activeFocusOnTab: true
                                Accessible.role: Accessible.ComboBox
                                Accessible.name: qsTr("Session: %1").arg(root.sessionName(root.sessionIndex))
                                KeyNavigation.tab: loginField
                                KeyNavigation.backtab: passwordField
                                Keys.onLeftPressed: root.cycleSession(-1)
                                Keys.onRightPressed: root.cycleSession(1)
                                Keys.onSpacePressed: root.cycleSession(1)
                                Keys.onReturnPressed: root.authenticate()
                                Keys.onEnterPressed: root.authenticate()

                                HackerText {
                                    id: sessionText

                                    text: "< " + root.sessionName(root.sessionIndex) + " >"
                                    color: sessionPicker.activeFocus ? root.accent : root.secondary
                                }
                                MouseArea {
                                    anchors.fill: sessionText
                                    acceptedButtons: Qt.LeftButton | Qt.RightButton
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: (mouse) => root.cycleSession(mouse.button === Qt.RightButton ? -1 : 1)
                                }
                            }
                        }

                        Item { width: 1; height: root.unit * 0.2 }

                        StatusLine {
                            id: status

                            width: parent.width
                        }

                        HackerText {
                            visible: keyboard.capsLock
                            text: "!! CAPS LOCK ENGAGED"
                            color: root.danger
                            font.bold: true
                            glow: true
                        }

                        HackerText {
                            width: parent.width
                            wrapMode: Text.WordWrap
                            text: "[enter] auth  [tab] next  [↑↓] user  [←→] session  [f10] power"
                            opacity: 0.7
                            font.pixelSize: root.unit * 0.75
                        }
                    }

                    HackerText {
                        anchors { left: parent.left; right: parent.right; bottom: power.top; bottomMargin: root.unit * 0.5 }
                        visible: root.clipUrl != "" && root.cfg("showWallpaperTitle", "true") === "true"
                        elide: Text.ElideRight
                        text: "▶ " + root.clipTitle.toLowerCase()
                        opacity: 0.8
                    }

                    Row {
                        id: power

                        anchors { right: parent.right; bottom: parent.bottom }
                        spacing: root.unit * 1.2

                        PowerButton { label: "suspend"; visible: sddm.canSuspend; onActivated: sddm.suspend() }
                        PowerButton { label: "hibernate"; visible: sddm.canHibernate; onActivated: sddm.hibernate() }
                        PowerButton { label: "reboot"; visible: sddm.canReboot; onActivated: sddm.reboot() }
                        PowerButton { id: powerOff; label: "poweroff"; visible: sddm.canPowerOff; onActivated: sddm.powerOff() }
                    }
                }
            }

            // The text, bent like an image on bulged glass. If the shader
            // cannot run (software rendering, missing .qsb) it never reaches
            // Compiled, the flat text above stays visible and unlock works
            // as before.
            ShaderEffectSource {
                id: pictureTexture

                sourceItem: screen
                // The whole tube, so the bend is centred on the glass.
                sourceRect: Qt.rect(-screen.x, -screen.y, crt.width, crt.height)
                hideSource: bend.status === ShaderEffect.Compiled
                visible: false
            }

            ShaderEffect {
                id: bend

                property var source: pictureTexture
                property real curvature: root.curvature

                anchors.fill: parent
                visible: root.curvature > 0
                fragmentShader: root.curvature > 0 ? Qt.resolvedUrl("barrel.frag.qsb") : ""
            }
        }

        Item {
            // Rolling refresh band, kept inside the glass.
            visible: root.scanlines
            anchors.fill: parent
            anchors.margins: crt.bezel + crt.bulge * 1.2
            clip: true

            Rectangle {
                width: parent.width
                height: parent.height * 0.2
                gradient: Gradient {
                    GradientStop { position: 0; color: "transparent" }
                    GradientStop { position: 0.5; color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.045) }
                    GradientStop { position: 1; color: "transparent" }
                }
                NumberAnimation on y { from: -crt.height * 0.2; to: crt.height; duration: 7000; loops: Animation.Infinite }
            }
        }

        Canvas {
            // Over the text: scanlines, the darkening towards the curved
            // edge, and the reflection on the glass.
            id: glassOverlay

            anchors.fill: parent
            onWidthChanged: requestPaint()
            onHeightChanged: requestPaint()
            onPaint: {
                const ctx = getContext("2d");
                ctx.reset();
                ctx.save();
                crt.glassPath(ctx);
                ctx.clip();
                if (root.scanlines) {
                    // Three device pixels per line at the size the tube
                    // is shown at, so the scaled-down clock tube has no moiré.
                    const step = 3 / crt.targetScale;
                    ctx.fillStyle = "rgba(0,0,0,0.30)";
                    for (let y = crt.bezel - crt.bulge; y < height; y += step)
                        ctx.fillRect(0, y, width, step / 3);
                }
                const cx = width / 2, cy = height / 2;
                const r = Math.sqrt(cx * cx + cy * cy);
                const edge = ctx.createRadialGradient(cx, cy, r * 0.5, cx, cy, r);
                edge.addColorStop(0, "rgba(0,0,0,0)");
                edge.addColorStop(1, "rgba(0,0,0,0.75)");
                ctx.fillStyle = edge;
                ctx.fillRect(0, 0, width, height);
                const glare = ctx.createRadialGradient(width * 0.28, height * 0.2, 0, width * 0.28, height * 0.2, width * 0.5);
                glare.addColorStop(0, "rgba(255,255,255,0.09)");
                glare.addColorStop(1, "rgba(255,255,255,0)");
                ctx.fillStyle = glare;
                ctx.fillRect(0, 0, width, height);
                ctx.restore();
            }

            Connections {
                target: crt

                function onTargetScaleChanged() {
                    glassOverlay.requestPaint();
                }
            }
        }
    }

    Shortcut {
        sequence: "F10"
        onActivated: powerOff.forceActiveFocus()
    }

    Component.onCompleted: if (root.isPrimary) loginField.forceActiveFocus()

    // ---- components ----

    component HackerText: Text {
        id: hackerText

        property bool glow: false

        color: root.secondary
        font.family: root.mono
        font.pixelSize: root.unit * 0.95
        // Not native rendering: the tube is scaled while idle.
        renderType: Text.QtRendering

        // The glow is a sibling effect behind the text, not the text's own
        // layer: if the shader cannot run (software rendering), only the
        // glow is lost and the text stays readable.
        Text {
            id: glowSource

            visible: false
            // Same line breaks as the text when it wraps; otherwise its own
            // size, because a field may be wider than its text.
            width: hackerText.wrapMode !== Text.NoWrap ? hackerText.width : implicitWidth
            wrapMode: hackerText.wrapMode
            text: hackerText.text
            color: hackerText.color
            font: hackerText.font
        }
        MultiEffect {
            z: -1
            width: glowSource.width
            height: glowSource.height
            visible: hackerText.glow
            source: glowSource
            shadowEnabled: true
            shadowColor: hackerText.color
            shadowBlur: 0.8
            shadowHorizontalOffset: 0
            shadowVerticalOffset: 0
        }
    }

    component LineInput: TextInput {
        color: root.accent
        font.family: root.mono
        font.pixelSize: root.unit * 1.05
        selectionColor: root.accent
        selectedTextColor: root.glassDark
        clip: true
        activeFocusOnTab: true
        cursorDelegate: Rectangle {
            width: root.unit * 0.6
            color: root.accent
            visible: parent.activeFocus
            SequentialAnimation on opacity {
                loops: Animation.Infinite
                NumberAnimation { to: 0; duration: 0 }
                PauseAnimation { duration: 530 }
                NumberAnimation { to: 1; duration: 0 }
                PauseAnimation { duration: 530 }
            }
        }
    }

    component PromptRow: Row {
        id: row

        property string label
        property Item field

        spacing: root.unit * 0.5
        height: field ? field.height : root.unit

        HackerText {
            id: labelText

            width: root.unit * 6.5
            text: row.label + ":"
            color: row.field && row.field.activeFocus ? root.accent : root.secondary
            font.bold: row.field && row.field.activeFocus
        }
        Item {
            width: row.width - labelText.width - row.spacing
            height: row.field ? row.field.height : 0
            Component.onCompleted: if (row.field) {
                row.field.parent = this;
                row.field.width = Qt.binding(() => width);
            }
            Rectangle {
                anchors { left: parent.left; right: parent.right; bottom: parent.bottom; bottomMargin: -root.unit * 0.15 }
                height: 1
                color: root.accent
                opacity: row.field && row.field.activeFocus ? 0.6 : 0.15
            }
        }
    }

    component BootLog: Column {
        id: log

        property var lines: []
        property int shownLines: 0
        property int shownChars: 0
        signal finished

        spacing: root.unit * 0.25

        Repeater {
            model: log.lines.length
            delegate: HackerText {
                required property int index
                width: log.width
                elide: Text.ElideRight
                visible: index <= log.shownLines
                text: {
                    const full = log.lines[index];
                    return index < log.shownLines ? full : full.slice(0, log.shownChars);
                }
                color: log.lines[index].startsWith("[ OK ]") ? root.accent : root.secondary
                opacity: 0.9
            }
        }

        Timer {
            // Typewriter: ~2 s for the whole log, then focus moves to login.
            interval: 14
            repeat: true
            running: log.shownLines < log.lines.length
            onTriggered: {
                const line = log.lines[log.shownLines] || "";
                log.shownChars += 2;
                if (log.shownChars >= line.length) {
                    log.shownLines += 1;
                    log.shownChars = 0;
                    if (log.shownLines >= log.lines.length)
                        log.finished();
                }
            }
        }
    }

    component StatusLine: Item {
        id: line

        property string message: ""
        property color tone: root.secondary
        property bool glitch: false

        function show(text, color, glitchy) {
            message = text;
            tone = color;
            glitch = glitchy;
            if (glitchy)
                glitchAnim.restart();
        }

        height: main.height
        Accessible.role: Accessible.StaticText
        Accessible.name: message

        // One phosphor cannot turn red: a denial is shown in inverse video.
        readonly property bool inverse: glitch && root.monochrome && message.length > 0

        Rectangle {
            visible: line.inverse
            x: -root.unit * 0.3
            y: -root.unit * 0.1
            width: main.contentWidth + root.unit * 0.6
            height: main.height + root.unit * 0.2
            color: line.tone
        }
        // Split ghosts for the failure glitch (RGB unless monochrome).
        HackerText { x: 3; text: main.text; color: root.monochrome ? root.accent : "#ff0044"; opacity: ghost.value; font.bold: true }
        HackerText { x: -3; text: main.text; color: root.monochrome ? root.accent : "#00e5ff"; opacity: ghost.value; font.bold: true }
        HackerText {
            id: main

            width: line.width
            wrapMode: Text.WordWrap
            text: line.message.length > 0 ? "> " + line.message : ""
            color: line.inverse ? root.glassDark : line.tone
            font.bold: true
            glow: line.glitch && !line.inverse
        }

        QtObject { id: ghost; property real value: 0 }
        SequentialAnimation {
            id: glitchAnim

            loops: 3
            NumberAnimation { target: ghost; property: "value"; to: 0.8; duration: 40 }
            NumberAnimation { target: ghost; property: "value"; to: 0; duration: 90 }
            PauseAnimation { duration: 60 }
        }
    }

    component PowerButton: HackerText {
        id: button

        property string label
        signal activated

        text: "[ " + label + " ]"
        color: activeFocus || hover.containsMouse ? root.danger : root.secondary
        opacity: activeFocus || hover.containsMouse ? 1 : 0.7
        activeFocusOnTab: true
        Accessible.role: Accessible.Button
        Accessible.name: label
        Accessible.onPressAction: activated()
        Keys.onReturnPressed: activated()
        Keys.onEnterPressed: activated()
        Keys.onSpacePressed: activated()

        MouseArea {
            id: hover

            // The bend shifts the drawn text off its item near the corners.
            anchors.fill: parent
            anchors.margins: -root.unit * (root.curvature > 0 ? 1.6 : 0)
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: button.activated()
        }
    }
}
