// SPDX-License-Identifier: GPL-3.0-or-later
// KWE Terminal lock screen: a green-phosphor CRT terminal, tube shape and
// all, over the live wallpaper. The greeter draws the configured wallpaper plugin (for KWE,
// org.kde.kwe.wallpaper) underneath this item; nothing here renders or
// parses wallpaper content.
//
// Greeter interface used (kscreenlocker_greet, interface version 2):
// context properties authenticator, kscreenlocker_userName, config; root
// signals clearPassword/notificationRepeated. Auth flow follows the
// documented PamAuthenticators contract: startAuthenticating() on wake,
// respond() with the secret, failed(kind 0 = interactive), succeeded()
// with hadPrompt false meaning no password was needed.
import QtQuick
import QtQuick.Effects
import Qt.labs.folderlistmodel

import org.kde.coreaddons as KCoreAddons
import org.kde.plasma.private.keyboardindicator as KeyboardIndicator
import org.kde.plasma.private.sessions

Item {
    id: lockUi

    readonly property color accent: cfg("accent", "#33ff66")
    // A monochrome tube has one phosphor: dim and hot shades of the accent
    // stand in for the secondary and danger colours.
    readonly property bool monochrome: String(cfg("monochrome", true)) === "true"
    readonly property color secondary: monochrome ? Qt.darker(accent, 1.4) : cfg("secondary", "#00e5ff")
    readonly property color danger: monochrome ? Qt.lighter(accent, 1.55) : cfg("danger", "#ff3355")
    readonly property color glassDark: "#020503"
    readonly property bool scanlines: String(cfg("scanlines", true)) === "true"
    // Barrel distortion of the text in the tube; 0 turns the shader off.
    readonly property real curvature: Math.max(0, Math.min(0.3, Number(cfg("curvature", 0.08))))
    readonly property real idleScale: Math.max(0.3, Math.min(1, Number(cfg("idleScale", 0.62))))
    readonly property string mono: cfg("font", "Hack")
    readonly property real unit: Math.max(12, Math.min(width / 110, height / 48))
    // kscreenlocker_userName is the account's full name ("Aaron Scruggs");
    // show the login name like the SDDM theme does, falling back to it.
    readonly property string user: kuser.loginName || kscreenlocker_userName
    // The greeter exposes no host name; reuse kwe-sddm-sync's marker.
    readonly property string host: cfg("hostname", "") || poolHost || "localhost"
    property string poolHost: ""

    property bool uiVisible: false
    property bool seenPositionChange: false
    // Authentication already succeeded without a prompt (e.g. no password).
    property bool noPassword: false
    property int failures: 0
    property date lockedAt: new Date()
    property bool powerFocused: false
    readonly property bool blockFade: passwordField.text.length > 0 || powerFocused

    KCoreAddons.KUser { id: kuser }

    function cfg(key, fallback) {
        const value = config[key];
        return value !== undefined && value !== null && value !== "" ? value : fallback;
    }

    function tint(c, k, a) {
        return "rgba(" + Math.round(c.r * 255 * k) + "," + Math.round(c.g * 255 * k) + ","
            + Math.round(c.b * 255 * k) + "," + a + ")";
    }

    function wake() {
        uiVisible = true;
        if (!blockFade)
            fadeTimer.restart();
    }

    function unlock() {
        if (noPassword) {
            Qt.quit();
            return;
        }
        if (graceTimer.running)
            return;
        status.show("verifying " + user + "@" + host + " ...", secondary, false);
        authenticator.respond(passwordField.text);
    }

    onUiVisibleChanged: {
        if (uiVisible) {
            Window.window.requestActivate();
            boot.replay();
            fadeTimer.restart();
        } else {
            status.show("", secondary, false);
        }
        passwordField.forceActiveFocus();
        authenticator.startAuthenticating();
    }
    onBlockFadeChanged: blockFade ? fadeTimer.stop() : fadeTimer.restart()

    Component.onCompleted: passwordField.forceActiveFocus()

    Connections {
        target: authenticator

        function onFailed(kind) {
            if (kind !== 0)
                return; // fingerprint/smartcard retries are not shown as denials
            lockUi.failures += 1;
            status.show("ACCESS DENIED :: attempt " + lockUi.failures, lockUi.danger, true);
            shake.restart();
            graceTimer.restart();
        }

        function onSucceeded() {
            if (authenticator.hadPrompt) {
                Qt.quit();
                return;
            }
            lockUi.noPassword = true;
            lockUi.wake();
            status.show("ACCESS GRANTED :: no password required — [enter] to unlock", lockUi.accent, false);
        }

        function onInfoMessageChanged() {
            if (authenticator.infoMessage)
                status.show(authenticator.infoMessage, lockUi.secondary, false);
        }

        function onErrorMessageChanged() {
            if (authenticator.errorMessage)
                status.show(authenticator.errorMessage, lockUi.danger, true);
        }

        function onPromptChanged() {
            if (authenticator.prompt && !authenticator.promptForSecret)
                status.show(authenticator.prompt, lockUi.secondary, false);
        }

        function onPromptForSecretChanged() {
            passwordField.forceActiveFocus();
        }
    }

    Connections {
        target: root

        function onClearPassword() {
            PasswordSync.password = "";
        }

        function onNotificationRepeated() {
            status.show(status.message, status.tone, true);
        }
    }

    Connections {
        target: PasswordSync

        function onPasswordChanged() {
            if (passwordField.text !== PasswordSync.password)
                passwordField.text = PasswordSync.password;
        }
    }

    SessionManagement {
        id: sessionManagement

        onAboutToSuspend: root.clearPassword()
    }

    KeyboardIndicator.KeyState {
        id: capsLock

        key: Qt.Key_CapsLock
    }

    FolderListModel {
        // "<hostname>.host": a name-only marker; nothing is read from it.
        folder: "file://" + lockUi.cfg("poolDir", "/var/lib/kwe-sddm/pool")
        nameFilters: ["*.host"]
        showDirs: false
        onCountChanged: if (count > 0) lockUi.poolHost = String(get(0, "fileBaseName"))
    }

    Timer {
        id: fadeTimer

        interval: 10000
        onTriggered: if (!lockUi.blockFade) lockUi.uiVisible = false
    }

    Timer {
        // After a denial: hold input briefly, then restart the PAM conversation.
        id: graceTimer

        interval: 3000
        onTriggered: {
            root.clearPassword();
            authenticator.startAuthenticating();
            status.show("[ .. ] awaiting credentials", lockUi.secondary, false);
        }
    }

    MouseArea {
        anchors.fill: parent
        hoverEnabled: true
        cursorShape: lockUi.uiVisible ? Qt.ArrowCursor : Qt.BlankCursor
        onPressed: lockUi.wake()
        // The first motion event can be synthetic (pointer under the new
        // surface), so only the second one wakes the UI.
        onPositionChanged: {
            if (lockUi.seenPositionChange)
                lockUi.wake();
            lockUi.seenPositionChange = true;
        }
    }

    // ---- over the live wallpaper: dim and vignette ----

    Rectangle {
        anchors.fill: parent
        color: "black"
        opacity: Number(lockUi.uiVisible ? lockUi.cfg("dim", 0.35) : lockUi.cfg("idleDim", 0.1))
        Behavior on opacity { NumberAnimation { duration: 400 } }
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
    // Idle, it is scaled down to a small clock monitor; waking scales it up
    // to the login terminal. Scaling (not resizing) keeps the canvases from
    // repainting during the transition.

    Item {
        id: crt

        readonly property real bezel: lockUi.unit * 1.3
        // How far each glass edge bows outwards, and the corner rounding.
        readonly property real bulge: lockUi.unit * 1.1
        readonly property real corner: lockUi.unit * 3
        readonly property real glassH: Math.min(lockUi.unit * 40, lockUi.height * 0.86 - 2 * bezel)
        readonly property real glassW: Math.min(glassH * 4 / 3, lockUi.width - lockUi.unit * 4)
        readonly property real targetScale: lockUi.uiVisible ? 1 : lockUi.idleScale
        property real baseX: (lockUi.width - width) / 2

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
        y: (lockUi.height - height) / 2
        scale: targetScale
        Behavior on scale { NumberAnimation { duration: 350; easing.type: Easing.OutCubic } }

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
                glass.addColorStop(0, lockUi.tint(lockUi.accent, 0.15, 0.96));
                glass.addColorStop(1, lockUi.tint(lockUi.accent, 0.02, 0.97));
                ctx.fillStyle = glass;
                ctx.fill();
                // The lip where the glass meets the housing.
                ctx.lineWidth = lockUi.unit * 0.45;
                ctx.strokeStyle = "rgba(0,0,0,0.85)";
                ctx.stroke();
                ctx.lineWidth = 1;
                ctx.strokeStyle = lockUi.tint(lockUi.accent, 0.5, 0.35);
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
                anchors.margins: crt.bezel + crt.bulge + lockUi.unit * 1.9

                // ---- idle: big clock ----

                Column {
                    anchors.centerIn: parent
                    spacing: lockUi.unit * 0.7
                    opacity: lockUi.uiVisible ? 0 : 1
                    visible: opacity > 0
                    Behavior on opacity { NumberAnimation { duration: 300 } }

                    HackerText {
                        anchors.horizontalCenter: parent.horizontalCenter
                        text: Qt.formatTime(clock.now, "HH:mm")
                        font.pixelSize: lockUi.unit * 11
                        font.bold: true
                        color: lockUi.accent
                        glow: true
                    }
                    HackerText {
                        anchors.horizontalCenter: parent.horizontalCenter
                        text: Qt.formatDate(clock.now, "yyyy-MM-dd  dddd").toLowerCase()
                        font.pixelSize: lockUi.unit * 1.9
                        glow: true
                    }
                    Item { width: 1; height: lockUi.unit * 0.6 }
                    HackerText {
                        anchors.horizontalCenter: parent.horizontalCenter
                        text: "[ session locked :: press any key ]"
                        font.pixelSize: lockUi.unit * 1.5
                        SequentialAnimation on opacity {
                            loops: Animation.Infinite
                            running: !lockUi.uiVisible
                            NumberAnimation { to: 0.25; duration: 900; easing.type: Easing.InOutSine }
                            NumberAnimation { to: 0.9; duration: 900; easing.type: Easing.InOutSine }
                        }
                    }
                }

                // ---- awake: header with the clock, login, power ----

                Item {
                    id: awake

                    anchors.fill: parent
                    opacity: lockUi.uiVisible ? 1 : 0
                    visible: opacity > 0
                    Behavior on opacity { NumberAnimation { duration: 250 } }

                    Item {
                        id: header

                        anchors { left: parent.left; right: parent.right; top: parent.top }
                        height: topClock.height

                        Column {
                            anchors.left: parent.left
                            anchors.verticalCenter: parent.verticalCenter
                            spacing: lockUi.unit * 0.2

                            HackerText {
                                text: "kwe://" + lockUi.host
                                color: lockUi.accent
                                font.pixelSize: lockUi.unit * 1.1
                                font.bold: true
                                glow: true
                            }
                            HackerText {
                                text: "locked :: " + lockUi.user + " :: since " + Qt.formatTime(lockUi.lockedAt, "HH:mm")
                            }
                        }

                        Column {
                            id: topClock

                            anchors.right: parent.right
                            spacing: lockUi.unit * 0.1

                            HackerText {
                                anchors.right: parent.right
                                text: Qt.formatTime(clock.now, "HH:mm:ss")
                                font.pixelSize: lockUi.unit * 3.2
                                font.bold: true
                                color: lockUi.accent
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

                        anchors { left: parent.left; right: parent.right; top: header.bottom; topMargin: lockUi.unit * 0.8 }
                        height: Math.max(1, lockUi.unit * 0.1)
                        color: lockUi.secondary
                    }

                    Column {
                        id: termColumn

                        anchors { left: parent.left; right: parent.right; top: rule.bottom; topMargin: lockUi.unit * 1.4 }
                        spacing: lockUi.unit * 0.45

                        HackerText {
                            text: "secure-shell :: unlock :: " + lockUi.host
                            color: lockUi.accent
                            font.bold: true
                        }

                        Item { width: 1; height: lockUi.unit * 0.2 }

                        BootLog {
                            id: boot

                            width: parent.width
                            lines: [
                                "[ OK ] session locked :: " + lockUi.user + "@" + lockUi.host,
                                "[ OK ] wallpaper engine :: live frame link",
                                "[ OK ] entropy pool seeded :: " + Math.floor(Math.random() * 0xffffffff).toString(16),
                                "[ .. ] awaiting credentials"
                            ]
                        }

                        Item { width: 1; height: lockUi.unit * 0.4 }

                        PromptRow {
                            label: "login"
                            width: parent.width
                            field: HackerText {
                                text: lockUi.user
                                color: lockUi.accent
                                font.pixelSize: lockUi.unit * 1.05
                                glow: true
                            }
                        }

                        PromptRow {
                            label: lockUi.noPassword ? "unlock" : "password"
                            width: parent.width
                            field: LineInput {
                                id: passwordField

                                // A non-secret PAM prompt (rare) is answered in clear text.
                                echoMode: authenticator.prompt && !authenticator.promptForSecret ? TextInput.Normal : TextInput.Password
                                passwordCharacter: "*"
                                readOnly: graceTimer.running || lockUi.noPassword
                                Accessible.name: qsTr("Password")
                                onTextEdited: PasswordSync.password = text
                                Keys.onPressed: (event) => {
                                    lockUi.wake();
                                    event.accepted = false;
                                }
                                Keys.onReturnPressed: lockUi.unlock()
                                Keys.onEnterPressed: lockUi.unlock()
                                Keys.onEscapePressed: {
                                    // kscreenlocker blanks the screen on Escape; drop the prompt too.
                                    if (lockUi.uiVisible) {
                                        lockUi.uiVisible = false;
                                        root.clearPassword();
                                    }
                                }
                            }
                        }

                        Item { width: 1; height: lockUi.unit * 0.3 }

                        StatusLine {
                            id: status

                            width: parent.width
                        }

                        HackerText {
                            visible: capsLock.locked
                            text: "!! CAPS LOCK ENGAGED"
                            color: lockUi.danger
                            font.bold: true
                            glow: true
                        }

                        HackerText {
                            width: parent.width
                            wrapMode: Text.WordWrap
                            text: "[enter] unlock  [tab] power  [esc] blank"
                            opacity: 0.7
                            font.pixelSize: lockUi.unit * 0.75
                        }
                    }

                    HackerText {
                        anchors { left: parent.left; bottom: parent.bottom }
                        text: "▶ live :: kde wallpaper engine"
                        opacity: 0.8
                    }

                    Row {
                        // Reached with Tab from the password field (default tab chain).
                        anchors { right: parent.right; bottom: parent.bottom }
                        spacing: lockUi.unit * 1.2

                        PowerButton { label: "suspend"; visible: sessionManagement.canSuspend; onActivated: sessionManagement.suspend() }
                        PowerButton { label: "hibernate"; visible: sessionManagement.canHibernate; onActivated: sessionManagement.hibernate() }
                        PowerButton { label: "switch-user"; visible: sessionManagement.canSwitchUser; onActivated: sessionManagement.switchUser() }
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
                property real curvature: lockUi.curvature

                anchors.fill: parent
                visible: lockUi.curvature > 0
                fragmentShader: lockUi.curvature > 0 ? Qt.resolvedUrl("barrel.frag.qsb") : ""
            }
        }

        Item {
            // Rolling refresh band, kept inside the glass.
            visible: lockUi.scanlines
            anchors.fill: parent
            anchors.margins: crt.bezel + crt.bulge * 1.2
            clip: true

            Rectangle {
                width: parent.width
                height: parent.height * 0.2
                gradient: Gradient {
                    GradientStop { position: 0; color: "transparent" }
                    GradientStop { position: 0.5; color: Qt.rgba(lockUi.accent.r, lockUi.accent.g, lockUi.accent.b, 0.045) }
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
                if (lockUi.scanlines) {
                    // Three device pixels per line at the size the tube
                    // settles at, so the scaled-down idle tube has no moiré.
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

    Loader {
        // Plasma's volume/brightness OSD (the greeter finds it by objectName
        // "onScreenDisplay"); optional, so a missing file only costs the OSD.
        z: 2
        active: root.viewVisible
        source: "file:///usr/share/plasma/shells/org.kde.plasma.desktop/contents/lockscreen/LockOsd.qml"
        anchors { horizontalCenter: parent.horizontalCenter; bottom: parent.bottom; bottomMargin: lockUi.unit }
    }

    // ---- components (shared look with sddm/kwe-terminal) ----

    component HackerText: Text {
        id: hackerText

        property bool glow: false

        color: lockUi.secondary
        font.family: lockUi.mono
        font.pixelSize: lockUi.unit * 0.95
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
        color: lockUi.accent
        font.family: lockUi.mono
        font.pixelSize: lockUi.unit * 1.05
        selectionColor: lockUi.accent
        selectedTextColor: lockUi.glassDark
        clip: true
        activeFocusOnTab: true
        cursorDelegate: Rectangle {
            width: lockUi.unit * 0.6
            color: lockUi.accent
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

        spacing: lockUi.unit * 0.5
        height: field ? field.height : lockUi.unit

        HackerText {
            id: labelText

            width: lockUi.unit * 6.5
            text: row.label + ":"
            color: row.field && row.field.activeFocus ? lockUi.accent : lockUi.secondary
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
                anchors { left: parent.left; right: parent.right; bottom: parent.bottom; bottomMargin: -lockUi.unit * 0.15 }
                height: 1
                color: lockUi.accent
                opacity: row.field && row.field.activeFocus ? 0.6 : 0.15
            }
        }
    }

    component BootLog: Column {
        id: log

        property var lines: []
        property int shownLines: 0
        property int shownChars: 0

        function replay() {
            shownLines = 0;
            shownChars = 0;
        }

        spacing: lockUi.unit * 0.25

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
                color: log.lines[index].startsWith("[ OK ]") ? lockUi.accent : lockUi.secondary
                opacity: 0.9
            }
        }

        Timer {
            // Typewriter, ~1 s; decoration only, the password field already has focus.
            interval: 10
            repeat: true
            running: log.shownLines < log.lines.length && lockUi.uiVisible
            onTriggered: {
                const line = log.lines[log.shownLines] || "";
                log.shownChars += 3;
                if (log.shownChars >= line.length) {
                    log.shownLines += 1;
                    log.shownChars = 0;
                }
            }
        }
    }

    component StatusLine: Item {
        id: line

        property string message: ""
        property color tone: lockUi.secondary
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
        readonly property bool inverse: glitch && lockUi.monochrome && message.length > 0

        Rectangle {
            visible: line.inverse
            x: -lockUi.unit * 0.3
            y: -lockUi.unit * 0.1
            width: main.contentWidth + lockUi.unit * 0.6
            height: main.height + lockUi.unit * 0.2
            color: line.tone
        }
        // Split ghosts for the failure glitch (RGB unless monochrome).
        HackerText { x: 3; text: main.text; color: lockUi.monochrome ? lockUi.accent : "#ff0044"; opacity: ghost.value; font.bold: true }
        HackerText { x: -3; text: main.text; color: lockUi.monochrome ? lockUi.accent : "#00e5ff"; opacity: ghost.value; font.bold: true }
        HackerText {
            id: main

            width: line.width
            wrapMode: Text.WordWrap
            text: line.message.length > 0 ? "> " + line.message : ""
            color: line.inverse ? lockUi.glassDark : line.tone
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
        color: activeFocus || hover.containsMouse ? lockUi.danger : lockUi.secondary
        opacity: activeFocus || hover.containsMouse ? 1 : 0.7
        activeFocusOnTab: true
        Accessible.role: Accessible.Button
        Accessible.name: label
        Accessible.onPressAction: activated()
        Keys.onReturnPressed: activated()
        Keys.onEnterPressed: activated()
        Keys.onSpacePressed: activated()
        Keys.onEscapePressed: passwordField.forceActiveFocus()
        onActiveFocusChanged: lockUi.powerFocused = activeFocus

        MouseArea {
            id: hover

            // The bend shifts the drawn text off its item near the corners.
            anchors.fill: parent
            anchors.margins: -lockUi.unit * (lockUi.curvature > 0 ? 1.6 : 0)
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: button.activated()
        }
    }
}
