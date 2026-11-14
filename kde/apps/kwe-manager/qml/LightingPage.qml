// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import QtQuick.Window
import org.kde.kirigami as Kirigami

// Lighting canvas (docs/backlog/OPENRGB_CANVAS.md slice C3): place each
// OpenRGB zone on a rectangle of the wallpaper frame. Everything comes from
// the `ledSync` client (led.status, led.canvas.get/set, led.identify); the
// daemon owns the canvas. A zone without a placement keeps sampling the
// whole frame, so an empty canvas changes nothing.
Kirigami.Page {
    id: lightingPage

    title: qsTr("Lighting")

    // Asks Main.qml to show Settings (per-device enable lives there).
    signal openSettingsRequested()

    // Binding dependencies on the client's revision counters. Every helper
    // below that asks ledSync something reads them through fresh() inside
    // the expression it returns, so the read is part of the result and can
    // never be dropped as an unused statement.
    readonly property int canvasRevision: ledSync.canvasRevision
    readonly property int devicesRevision: ledSync.devicesRevision
    function fresh() {
        return lightingPage.canvasRevision >= 0 && lightingPage.devicesRevision >= 0;
    }

    // Selection: device id + zone index + the part's first LED (zero-based;
    // 0 for a whole zone). selectedFirst -1 selects a split zone itself
    // (its strips summary). selectedDevice "" when nothing is selected.
    property string selectedDevice: ""
    property int selectedZone: -1
    property int selectedFirst: 0
    // The selected row's properties are shown nested under it in the list;
    // its toggle collapses them without deselecting. Selecting expands.
    property bool selectionExpanded: true
    // Bumped by select(): the selected row scrolls itself into view.
    property int revealSerial: 0
    readonly property var selectedPlacement: fresh() && selectedDevice !== "" && selectedFirst >= 0
        ? ledSync.placement(selectedDevice, selectedZone, selectedFirst) : ({})
    readonly property bool selectedPlaced: selectedPlacement.device !== undefined
    readonly property var selectedZoneInfo: zoneInfo(selectedDevice, selectedZone)
    readonly property bool selectedSplit: fresh() && selectedDevice !== ""
        && ledSync.isZoneSplit(selectedDevice, selectedZone)
    readonly property var selectedParts: fresh() && selectedDevice !== ""
        ? ledSync.zoneParts(selectedDevice, selectedZone) : []
    // The worker lights the whole rect for these whatever the layout.
    readonly property bool selectedIsBlock: isBlockZone(selectedZoneInfo)
        || (selectedPlaced && partLeds(selectedPlacement) === 1)
    readonly property bool selectedDeviceSynced: selectedDevice !== ""
        && ledSync.disabledDevices.indexOf(selectedDevice) < 0
    readonly property bool selectedStale: fresh() && selectedPlaced
        && ledSync.isPlacementStale(selectedDevice, selectedZone, selectedFirst)
    readonly property bool selectedClamped: fresh() && selectedPlaced
        && ledSync.isPartClamped(selectedDevice, selectedZone, selectedFirst)
    // The part starts beyond the zone's current LEDs (the name still
    // matches): its own stale explanation.
    readonly property bool selectedBeyondZone: selectedStale && selectedZoneInfo !== null
        && selectedPlacement.zoneName !== undefined
        && (selectedPlacement.zoneName === "" || !selectedZoneInfo.hasName
            || selectedPlacement.zoneName === selectedZoneInfo.name)
        && selectedPlacement.first >= selectedZoneInfo.leds
    // A line whose rectangle runs the other way than its rotation's axis:
    // the LEDs are spread across the short side (frame pixels compared).
    readonly property bool selectedAxisMismatch: {
        const p = selectedPlacement;
        if (p.device === undefined || shapeOf(p) !== "line")
            return false;
        const widthPx = p.w * frameAspect;
        const heightPx = p.h;
        const horizontal = p.rotation === 0 || p.rotation === 180;
        return horizontal ? heightPx > widthPx * 1.2 : widthPx > heightPx * 1.2;
    }
    // Placements the worker ignores that are not explained by a device
    // that is simply not connected (those are counted in their own note).
    readonly property int unlistedPlacements: {
        if (!fresh())
            return 0;
        let count = 0;
        for (const p of ledSync.placements) {
            if (deviceInfo(p.device) === null)
                ++count;
        }
        return count;
    }
    readonly property int unmatchedPlacements: Math.max(0, ledSync.canvasStale - unlistedPlacements)

    readonly property bool ready: ledSync.support === "ready"
    readonly property bool canvasReady: ready && ledSync.canvasState === "ready"
    readonly property bool hasDevices: ledSync.hasWorkerStatus && ledSync.devices.length > 0
    readonly property bool showsCanvas: canvasReady && hasDevices
    readonly property bool wide: width >= Kirigami.Units.gridUnit * 44

    // ---- Current wallpaper (background + frame aspect) --------------------
    // The most recently applied assignment; its frame size gives the aspect
    // ratio and the catalog its preview image. No new daemon call.
    readonly property var activeAssignment: {
        const records = applyClient.assignments;
        let best = null;
        for (const output in records) {
            const record = records[output];
            if (record === null || typeof record !== "object")
                continue;
            if (best === null || (record.applied_at_unix_seconds || 0) > (best.applied_at_unix_seconds || 0))
                best = record;
        }
        return best;
    }
    readonly property real frameAspect: {
        const a = activeAssignment;
        if (a !== null && a.width > 0 && a.height > 0)
            return Math.max(0.25, Math.min(4, a.width / a.height));
        return 16 / 9;
    }
    readonly property url backgroundUrl: {
        const a = activeAssignment;
        if (a === null || !a.wallpaper_id)
            return "";
        const item = catalogStats.itemById(a.wallpaper_id);
        return item.found ? item.previewUrl : "";
    }

    // Poll led.status only while this page is shown and its window is on
    // screen (same rule as SettingsPage.qml).
    readonly property bool windowShown: Window.window !== null
        && Window.window.visibility !== Window.Minimized
        && Window.window.visibility !== Window.Hidden
    Timer {
        interval: 3000
        repeat: true
        triggeredOnStart: true
        running: lightingPage.visible && lightingPage.windowShown
        onTriggered: {
            ledSync.refresh();
            if (ledSync.canvasState !== "ready" && ledSync.canvasState !== "unsupported")
                ledSync.loadCanvas();
        }
    }

    onVisibleChanged: {
        if (visible) {
            ledSync.loadCanvas();
            applyClient.refreshAssignments();
            canvasArea.forceActiveFocus();
        } else {
            ledSync.flush();
        }
    }

    // ---- Helpers ------------------------------------------------------------
    function deviceInfo(id) {
        for (const device of ledSync.devices) {
            if (device.id === id)
                return device;
        }
        return null;
    }

    function zoneInfo(id, zone) {
        const device = deviceInfo(id);
        if (device === null || zone < 0 || zone >= device.zones.length)
            return null;
        return device.zones[zone];
    }

    // The user's name of the channel (zone), "" for none or a stale entry.
    function channelName(id, zone) {
        return fresh() && id !== "" ? ledSync.channelName(id, zone) : "";
    }

    // The zone's OpenRGB name ("Zone N" when not listed).
    function openRgbZoneName(id, zone) {
        const info = zoneInfo(id, zone);
        return info !== null ? info.name : qsTr("Zone %1").arg(zone + 1);
    }

    // What the channel is called: the user's name, else OpenRGB's.
    function channelTitle(id, zone) {
        const name = channelName(id, zone);
        return name !== "" ? name : openRgbZoneName(id, zone);
    }

    function zoneLabel(id, zone) {
        const device = deviceInfo(id);
        if (device === null) {
            const name = channelName(id, zone);
            return name !== "" ? qsTr("%1 (device not connected)").arg(name)
                               : qsTr("Zone %1 of a device that is not connected").arg(zone + 1);
        }
        return qsTr("%1 — %2").arg(device.name).arg(channelTitle(id, zone));
    }

    function kindText(info) {
        if (info === null)
            return "";
        const leds = info.leds === 1 ? qsTr("1 LED") : qsTr("%1 LEDs").arg(info.leds);
        switch (info.kind) {
        case "single": return qsTr("Single · %1").arg(leds);
        case "linear": return qsTr("Strip · %1").arg(leds);
        case "matrix": return qsTr("Grid %1 × %2 · %3").arg(info.matrixWidth).arg(info.matrixHeight).arg(leds);
        default: return leds;
        }
    }

    // Selects a zone or strip and expands its properties under its row in
    // the list (scrolled into view). From the canvas, the canvas keeps the
    // keyboard focus (arrow keys move the selection); from the list, the
    // row keeps it.
    function select(id, zone, first, fromList) {
        selectedDevice = id;
        selectedZone = zone;
        selectedFirst = first;
        selectionExpanded = true;
        ++revealSerial;
        if (!fromList)
            canvasArea.forceActiveFocus();
    }

    function clearSelection() {
        selectedDevice = "";
        selectedZone = -1;
        selectedFirst = 0;
    }

    // A zone row: a split zone selects itself (its strips summary), any
    // other zone its whole-zone placement (placed or not).
    function selectZone(id, zone) {
        select(id, zone, ledSync.isZoneSplit(id, zone) ? -1 : 0, true);
    }

    // The row of (id, zone, first) is the selected one.
    function isSelected(id, zone, first) {
        return selectedDevice === id && selectedZone === zone && selectedFirst === first;
    }

    function removeSelected() {
        const p = selectedPlacement;
        if (p.device === undefined)
            return;
        ledSync.removePlacement(p.device, p.zone, p.first);
        selectedFirst = ledSync.isZoneSplit(p.device, p.zone) ? -1 : 0;
    }

    // ---- Parts (strips) ------------------------------------------------------
    // LED numbers are shown 1-based and inclusive ("1–7", "8–19"), the way
    // people count LEDs; the client and the daemon use zero-based first.
    function zoneLeds(id, zone) {
        const info = zoneInfo(id, zone);
        return info !== null ? info.leds : -1;
    }

    // "" for a whole zone; "1–7"; "8–end" when the zone is not listed.
    function rangeText(first, count, leds) {
        if (first === 0 && count === 0)
            return "";
        if (count === 1)
            return qsTr("LED %1").arg(first + 1);
        const last = count > 0 ? first + count : leds;
        if (last < 0)
            return qsTr("LEDs %1–end").arg(first + 1);
        return qsTr("LEDs %1–%2").arg(first + 1).arg(last);
    }

    function placementRange(p) {
        return rangeText(p.first, p.count, zoneLeds(p.device, p.zone));
    }

    // The LEDs the worker draws for the part (n), or -1 when not listed.
    function partLeds(p) {
        return fresh() && p.device !== undefined ? ledSync.partLedCount(p.device, p.zone, p.first) : -1;
    }

    // Side list title of a part: its label, else the channel's name (the
    // user's, else OpenRGB's) and its range.
    function partTitle(p) {
        if (p.label !== "")
            return p.label;
        const name = channelTitle(p.device, p.zone);
        const range = placementRange(p);
        return range === "" ? name : qsTr("%1 %2").arg(name).arg(range);
    }

    // Canvas label (and accessible name): the strip's label, else the
    // channel's user name (with its LED range for a part), else "Device —
    // Zone" with the range.
    function canvasLabel(p) {
        if (p.device === undefined)
            return "";
        if (p.label !== "")
            return p.label;
        const range = placementRange(p);
        const channel = channelName(p.device, p.zone);
        const zone = channel !== "" ? channel : zoneLabel(p.device, p.zone);
        return range === "" ? zone : qsTr("%1 · %2").arg(zone).arg(range);
    }

    // LED ranges of the zone covered by no part, as 1-based text.
    function uncoveredRanges(id, zone) {
        if (!fresh())
            return [];
        const leds = zoneLeds(id, zone);
        if (leds <= 0)
            return [];
        const parts = ledSync.zoneParts(id, zone);
        if (parts.length === 0)
            return [];
        const out = [];
        let next = 0;
        for (const p of parts) {
            if (p.first > next)
                out.push(rangeText(next, Math.min(p.first, leds) - next, leds));
            next = Math.max(next, p.count === 0 ? leds : p.first + p.count);
            if (next >= leds)
                break;
        }
        if (next < leds)
            out.push(rangeText(next, leds - next, leds));
        return out;
    }

    function canSplit(info) {
        return info !== null && info.kind === "linear" && info.leds > 1;
    }

    // Where the first LED sits and which way the LEDs run, in words (also
    // the accessible description): mirrors the worker's mapping.
    function directionText(p, shape) {
        if (p.device === undefined)
            return "";
        if (shape === "ring") {
            const at = [qsTr("top"), qsTr("right"), qsTr("bottom"), qsTr("left")][Math.round(p.rotation / 90) % 4];
            return p.reverse ? qsTr("First LED at the %1, then counter-clockwise.").arg(at)
                             : qsTr("First LED at the %1, then clockwise.").arg(at);
        }
        if (shape === "line") {
            const ends = [qsTr("left"), qsTr("top"), qsTr("right"), qsTr("bottom")];
            const index = Math.round(p.rotation / 90) % 4;
            const start = ends[p.reverse ? (index + 2) % 4 : index];
            const end = ends[p.reverse ? index : (index + 2) % 4];
            return qsTr("First LED at the %1, last at the %2.").arg(start).arg(end);
        }
        return "";
    }

    // A sensible first rectangle for the zone's shape, staggered so new
    // placements do not stack exactly on top of each other.
    function place(id, zone) {
        const info = zoneInfo(id, zone);
        const kind = info !== null ? info.kind : "linear";
        const offset = (ledSync.placements.length % 6) * 0.08;
        let w = 0.5, h = 0.08;
        if (kind === "single") {
            w = 0.12; h = Math.min(0.9, 0.12 * frameAspect);
        } else if (kind === "matrix" && info.matrixWidth > 0 && info.matrixHeight > 0) {
            w = 0.4;
            h = Math.max(0.05, Math.min(0.9, w * frameAspect * info.matrixHeight / info.matrixWidth));
        }
        ledSync.setPlacement(id, zone, 0, (1 - w) / 2, Math.min(1 - h, 0.1 + offset), w, h, 0, false, "auto");
        select(id, zone, 0, true);
    }

    function updateSelected(changes) {
        // Read fresh from the client, never a cached binding value.
        const p = selectedDevice === "" || selectedFirst < 0
            ? ({}) : ledSync.placement(selectedDevice, selectedZone, selectedFirst);
        if (p.device === undefined)
            return;
        const next = {
            x: p.x, y: p.y, w: p.w, h: p.h,
            rotation: p.rotation, reverse: p.reverse, layout: p.layout
        };
        for (const key in changes)
            next[key] = changes[key];
        ledSync.setPlacement(p.device, p.zone, p.first, next.x, next.y, next.w, next.h,
                             next.rotation, next.reverse, next.layout);
    }

    // ---- Rectangle follows rotation and shape (UI geometry only) -----------
    // The worker's mapping is unchanged: the rotation still only picks the
    // axis and the first LED's end inside the rectangle. These turn the
    // rectangle on screen so a strip keeps its on-screen length and
    // thickness, and give a ring a square. Units: frame heights on both
    // axes (an on-screen width of w × frameAspect).

    // A rect of on-screen size (sw, sh) centred on (cx, cy), clamped inside.
    function fittedRect(cx, cy, sw, sh) {
        const w = Math.max(0.01, Math.min(1, sw / frameAspect));
        const h = Math.max(0.01, Math.min(1, sh));
        return {
            x: Math.max(0, Math.min(1 - w, cx - w / 2)),
            y: Math.max(0, Math.min(1 - h, cy - h / 2)),
            w: w,
            h: h
        };
    }

    // New rotation: a rectangle that runs along the old axis is turned
    // with it (on-screen width and height swapped about its centre). One
    // that already runs along the new axis (resized by hand) or is about
    // square stays as it is; so does a ring or a single block.
    function rectForRotation(p, rotation) {
        const shape = shapeOf(p);
        if (shape === "ring" || shape === "single")
            return {};
        const wasVertical = p.rotation === 90 || p.rotation === 270;
        const vertical = rotation === 90 || rotation === 270;
        if (wasVertical === vertical)
            return {};
        const sw = p.w * frameAspect;
        const sh = p.h;
        const alongOld = wasVertical ? sh > sw * 1.2 : sw > sh * 1.2;
        if (!alongOld)
            return {};
        return fittedRect(p.x + p.w / 2, p.y + p.h / 2, sh, sw);
    }

    // New layout: to a ring, the rectangle becomes a square whose
    // circumference is about the strip's on-screen length (side = length /
    // π, at least 8 % of the frame height, at most what fits); from a ring
    // back to a line, a strip about as long as the ring's circumference
    // along the rotation's axis. A rect already about the target shape is
    // kept.
    function rectForLayout(p, layout) {
        const before = shapeOf(p);
        const after = shapeOf({ device: p.device, zone: p.zone, first: p.first, layout: layout });
        const sw = p.w * frameAspect;
        const sh = p.h;
        const cx = p.x + p.w / 2;
        const cy = p.y + p.h / 2;
        const square = Math.max(sw, sh) <= Math.min(sw, sh) * 1.2;
        if (after === "ring" && before !== "ring") {
            if (square)
                return {};
            const side = Math.min(Math.min(1, frameAspect), Math.max(0.08, Math.max(sw, sh) / Math.PI));
            return fittedRect(cx, cy, side, side);
        }
        if (before === "ring" && after === "line") {
            if (!square)
                return {};
            const side = (sw + sh) / 2;
            const thickness = Math.max(0.02, Math.min(0.06, side));
            const vertical = p.rotation === 90 || p.rotation === 270;
            const length = Math.max(thickness * 2, side * Math.PI);
            return vertical ? fittedRect(cx, cy, thickness, Math.min(1, length))
                            : fittedRect(cx, cy, Math.min(frameAspect, length), thickness);
        }
        return {};
    }

    // The Rotation and Shape choices of the properties panel.
    function setSelectedRotation(rotation) {
        const p = selectedPlacement;
        if (p.device === undefined || p.rotation === rotation)
            return;
        const changes = rectForRotation(p, rotation);
        changes.rotation = rotation;
        updateSelected(changes);
    }

    function setSelectedLayout(layout) {
        const p = selectedPlacement;
        if (p.device === undefined || p.layout === layout)
            return;
        const changes = rectForLayout(p, layout);
        changes.layout = layout;
        updateSelected(changes);
    }

    // A single-type or 1-LED zone: the worker lights the whole rectangle
    // with one colour, whatever its layout (mapping.rs `plan_zone`).
    function isBlockZone(info) {
        return info !== null && (info.kind === "single" || info.leds === 1);
    }

    // The drawn shape: "single", "line", "ring" or "matrix".
    function shapeOf(placement) {
        const info = zoneInfo(placement.device, placement.zone);
        if (isBlockZone(info) || partLeds(placement) === 1)
            return "single";
        if (placement.layout === "line" || placement.layout === "ring")
            return placement.layout;
        if (info === null)
            return "line";
        switch (info.kind) {
        case "single": return "single";
        case "matrix": return "matrix";
        default: return "line";
        }
    }

    // ---- Placeholder states ----------------------------------------------
    readonly property var placeholder: {
        switch (ledSync.support) {
        case "loading":
            return { busy: true, icon: "", text: qsTr("Checking LED sync…"), explanation: "", action: "" };
        case "unsupported":
            return { busy: false, icon: "dialog-information", text: qsTr("LED sync needs a newer wallpaper service"),
                     explanation: qsTr("Update KDE Wallpaper Engine and restart its service to use it."), action: "" };
        case "unavailable":
            return { busy: false, icon: "dialog-information", text: qsTr("LED sync is unavailable"),
                     explanation: qsTr("The wallpaper service is running without its supervisor."), action: "" };
        case "unreachable":
            return { busy: false, icon: "dialog-warning", text: qsTr("The wallpaper service is not responding"),
                     explanation: qsTr("The LED sync state is unknown. It is checked again every few seconds while this page is open."), action: "" };
        }
        if (ledSync.canvasState === "unsupported")
            return { busy: false, icon: "dialog-information", text: qsTr("The lighting layout needs a newer wallpaper service"),
                     explanation: qsTr("Until then every device takes the colours of the whole wallpaper. Update KDE Wallpaper Engine and restart its service to place devices."), action: "" };
        if (ledSync.canvasState === "failed")
            return { busy: false, icon: "dialog-warning", text: qsTr("The lighting layout could not be read"),
                     explanation: ledSync.canvasError, action: "retry" };
        if (ledSync.canvasState !== "ready")
            return { busy: true, icon: "", text: qsTr("Loading the lighting layout…"), explanation: "", action: "" };
        if (hasDevices)
            return null;
        switch (ledSync.state) {
        case "server_absent":
            return { busy: false, icon: "dialog-information", text: qsTr("OpenRGB's SDK server is not running"),
                     explanation: qsTr("LED sync is optional. To use it, open OpenRGB and choose SDK Server → Start Server, or start OpenRGB with “openrgb --server”. Your devices appear here once LED sync is connected."),
                     action: "reprobe" };
        case "starting":
        case "connecting":
            return { busy: true, icon: "", text: qsTr("Looking for OpenRGB…"), explanation: "", action: "" };
        case "off":
            if (ledSync.showsPaused)
                return { busy: false, icon: "media-playback-pause", text: qsTr("Paused"),
                         explanation: qsTr("Paused while a fullscreen app covers the desktop or the displays are off. Devices appear here when LED sync resumes."), action: "" };
            break;
        case "active":
            if (ledSync.deviceCount === 0)
                return { busy: false, icon: "dialog-information", text: qsTr("Connected to OpenRGB, but it reports no devices"),
                         explanation: qsTr("Check that OpenRGB lists your devices on its Devices tab."), action: "" };
            break;
        case "degraded":
            return { busy: false, icon: "dialog-warning", text: qsTr("LED sync is having trouble"),
                     explanation: qsTr("It keeps retrying by itself. Settings shows the details."), action: "reprobe" };
        }
        return { busy: false, icon: "dialog-information", text: qsTr("No devices to place yet"),
                 explanation: qsTr("Devices appear here while LED sync is connected to OpenRGB. Settings shows the LED sync state."), action: "settings" };
    }

    Kirigami.PromptDialog {
        id: resetDialog
        title: qsTr("Reset the lighting layout?")
        subtitle: qsTr("Every zone is taken off the canvas and takes the colours of the whole wallpaper again, including zones of devices that are not connected right now.")
        standardButtons: Controls.Dialog.NoButton
        customFooterActions: [
            Kirigami.Action {
                text: qsTr("Reset all")
                icon.name: "edit-reset"
                onTriggered: {
                    ledSync.resetCanvas();
                    resetDialog.close();
                }
            },
            Kirigami.Action {
                text: qsTr("Cancel")
                icon.name: "dialog-cancel"
                onTriggered: resetDialog.close()
            }
        ]
    }

    // "Split into strips…": the parts of one linear zone. LED numbers are
    // 1-based and inclusive here ("1–7"); Apply turns them into the
    // zero-based first/count of the canvas. A row whose first LED is
    // unchanged keeps its place on the canvas.
    Kirigami.Dialog {
        id: splitDialog

        property string device: ""
        property int zone: -1
        property int leds: 0
        property string zoneName: ""
        // Bumped on every row edit: the ListModel's own changes do not
        // re-run the validation bindings.
        property int revision: 0
        property string applyError: ""

        title: qsTr("Strips on %1").arg(zoneName)
        preferredWidth: Kirigami.Units.gridUnit * 32
        standardButtons: Controls.Dialog.NoButton
        padding: Kirigami.Units.largeSpacing

        ListModel { id: stripRows }

        function openFor(device, zone) {
            const info = lightingPage.zoneInfo(device, zone);
            if (info === null)
                return;
            splitDialog.device = device;
            splitDialog.zone = zone;
            splitDialog.leds = info.leds;
            splitDialog.zoneName = lightingPage.channelTitle(device, zone);
            splitDialog.applyError = "";
            stripRows.clear();
            for (const p of ledSync.zoneParts(device, zone)) {
                const last = p.count === 0 ? info.leds : p.first + p.count;
                stripRows.append({ label: p.label, first: p.first + 1, last: last, toEnd: p.count === 0 });
            }
            if (stripRows.count === 0)
                stripRows.append({ label: "", first: 1, last: info.leds, toEnd: true });
            ++splitDialog.revision;
            open();
        }

        function rowAt(i) {
            return stripRows.get(i);
        }

        function edit(i, role, value) {
            stripRows.setProperty(i, role, value);
            splitDialog.applyError = "";
            ++splitDialog.revision;
        }

        function addRow() {
            let next = 1;
            for (let i = 0; i < stripRows.count; ++i)
                next = Math.max(next, rowAt(i).last + 1);
            next = Math.min(next, Math.max(1, leds));
            stripRows.append({ label: "", first: next, last: leds, toEnd: true });
            splitDialog.applyError = "";
            ++splitDialog.revision;
        }

        function rowName(row, i) {
            return row.label !== "" ? qsTr("“%1”").arg(row.label) : qsTr("strip %1").arg(i + 1);
        }

        // Per-row problems ("" = fine), mirroring the daemon's rules plus
        // the zone's LED count.
        readonly property var rowErrors: {
            revision;
            const out = [];
            for (let i = 0; i < stripRows.count; ++i) {
                const row = rowAt(i);
                let error = "";
                if (row.first < 1)
                    error = qsTr("LEDs are counted from 1.");
                else if (row.last < row.first)
                    error = qsTr("The last LED comes before the first.");
                else if (row.first > leds)
                    error = qsTr("The zone has only %1 LEDs.").arg(leds);
                else if (row.last > leds)
                    error = qsTr("Ends after the zone's last LED (%1).").arg(leds);
                else {
                    for (let j = 0; j < stripRows.count; ++j) {
                        const other = rowAt(j);
                        if (j !== i && row.first <= other.last && other.first <= row.last) {
                            error = qsTr("Overlaps %1 (LEDs %2–%3).").arg(rowName(other, j)).arg(other.first).arg(other.last);
                            break;
                        }
                    }
                }
                out.push(error);
            }
            return out;
        }
        readonly property bool rowsValid: {
            for (const error of rowErrors) {
                if (error !== "")
                    return false;
            }
            return stripRows.count > 0;
        }
        // LEDs in no row, as "LEDs 20–28".
        readonly property string uncoveredText: {
            revision;
            if (!rowsValid)
                return "";
            const rows = [];
            for (let i = 0; i < stripRows.count; ++i)
                rows.push(rowAt(i));
            rows.sort((a, b) => a.first - b.first);
            const gaps = [];
            let next = 1;
            for (const row of rows) {
                if (row.first > next)
                    gaps.push(row.first - 1 === next ? qsTr("LED %1").arg(next) : qsTr("LEDs %1–%2").arg(next).arg(row.first - 1));
                next = Math.max(next, row.last + 1);
            }
            if (next <= leds)
                gaps.push(next === leds ? qsTr("LED %1").arg(next) : qsTr("LEDs %1–%2").arg(next).arg(leds));
            return gaps.join(", ");
        }

        // [{label, first, count}] for the client. A row reaching the last
        // LED that ran "to the end" before keeps count 0; one row covering
        // every LED is the whole zone again.
        function parts() {
            const out = [];
            for (let i = 0; i < stripRows.count; ++i) {
                const row = rowAt(i);
                const toEnd = row.toEnd && row.last === leds;
                out.push({ label: row.label.trim(), first: row.first - 1, count: toEnd ? 0 : row.last - row.first + 1 });
            }
            if (out.length === 1 && out[0].first === 0 && out[0].count === leds)
                out[0].count = 0;
            return out;
        }

        function apply() {
            const parts = splitDialog.parts();
            const error = ledSync.splitZone(device, zone, parts);
            if (error !== "") {
                splitDialog.applyError = error;
                return;
            }
            const split = ledSync.isZoneSplit(device, zone);
            lightingPage.select(device, zone, split ? -1 : 0, true);
            close();
        }

        customFooterActions: [
            Kirigami.Action {
                text: qsTr("Apply")
                icon.name: "dialog-ok-apply"
                enabled: splitDialog.rowsValid
                onTriggered: splitDialog.apply()
            },
            Kirigami.Action {
                text: qsTr("Cancel")
                icon.name: "dialog-cancel"
                onTriggered: splitDialog.close()
            }
        ]

        ColumnLayout {
            spacing: Kirigami.Units.smallSpacing

            Controls.Label {
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                text: qsTr("One channel can feed several strips chained together. Give each strip its LEDs (counted from 1 at the connector, %1 in this zone) and a name; each is then placed and rotated on its own.").arg(splitDialog.leds)
            }

            Repeater {
                model: stripRows
                delegate: ColumnLayout {
                    id: stripRow
                    required property int index
                    required property string label
                    required property int first
                    required property int last
                    readonly property string error: splitDialog.rowErrors[index] !== undefined ? splitDialog.rowErrors[index] : ""
                    Layout.fillWidth: true
                    spacing: 0

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: Kirigami.Units.smallSpacing
                        Controls.TextField {
                            Layout.fillWidth: true
                            text: stripRow.label
                            maximumLength: 160
                            placeholderText: qsTr("Name, e.g. Front Panel")
                            Accessible.name: qsTr("Name of strip %1").arg(stripRow.index + 1)
                            onTextEdited: splitDialog.edit(stripRow.index, "label", text)
                        }
                        Controls.Label {
                            text: qsTr("LEDs")
                            Accessible.ignored: true
                        }
                        Controls.SpinBox {
                            from: 1
                            to: 8192
                            editable: true
                            value: stripRow.first
                            Accessible.name: qsTr("First LED of strip %1").arg(stripRow.index + 1)
                            onValueModified: splitDialog.edit(stripRow.index, "first", value)
                        }
                        Controls.Label {
                            text: "–"
                            Accessible.ignored: true
                        }
                        Controls.SpinBox {
                            from: 1
                            to: 8192
                            editable: true
                            value: stripRow.last
                            Accessible.name: qsTr("Last LED of strip %1").arg(stripRow.index + 1)
                            onValueModified: splitDialog.edit(stripRow.index, "last", value)
                        }
                        Controls.ToolButton {
                            icon.name: "list-remove"
                            enabled: stripRows.count > 1
                            Accessible.name: qsTr("Remove strip %1").arg(stripRow.index + 1)
                            Controls.ToolTip.visible: hovered
                            Controls.ToolTip.text: Accessible.name
                            onClicked: {
                                stripRows.remove(stripRow.index);
                                splitDialog.applyError = "";
                                ++splitDialog.revision;
                            }
                        }
                    }
                    RowLayout {
                        Layout.fillWidth: true
                        visible: stripRow.error !== ""
                        spacing: Kirigami.Units.smallSpacing
                        Kirigami.Icon {
                            source: "dialog-error"
                            Layout.preferredWidth: Kirigami.Units.iconSizes.small
                            Layout.preferredHeight: Kirigami.Units.iconSizes.small
                            Accessible.ignored: true
                        }
                        Controls.Label {
                            Layout.fillWidth: true
                            wrapMode: Text.Wrap
                            font: Kirigami.Theme.smallFont
                            color: Kirigami.Theme.negativeTextColor
                            text: stripRow.error
                            Accessible.role: Accessible.AlertMessage
                        }
                    }
                }
            }

            Controls.Button {
                text: qsTr("Add strip")
                icon.name: "list-add"
                enabled: stripRows.count < 64
                Accessible.name: qsTr("Add a strip to this zone")
                onClicked: splitDialog.addRow()
            }

            Controls.Label {
                Layout.fillWidth: true
                visible: splitDialog.uncoveredText !== ""
                wrapMode: Text.Wrap
                opacity: 0.8
                text: qsTr("Rest of the zone: %1 are in no strip and take the colours of the whole wallpaper.").arg(splitDialog.uncoveredText)
            }

            Kirigami.InlineMessage {
                Layout.fillWidth: true
                type: Kirigami.MessageType.Error
                visible: splitDialog.applyError !== ""
                text: splitDialog.applyError
            }
        }
    }

    // The expand / collapse toggle of the selected row.
    component ExpandToggle: Controls.ToolButton {
        property bool expanded: false
        property string rowName: ""
        objectName: "expandToggle"
        display: Controls.AbstractButton.IconOnly
        icon.name: expanded ? "arrow-down" : (mirrored ? "arrow-left" : "arrow-right")
        text: expanded ? qsTr("Hide the properties of %1").arg(rowName)
                       : qsTr("Show the properties of %1").arg(rowName)
        Accessible.name: text
        Accessible.expandable: true
        Accessible.expanded: expanded
        Controls.ToolTip.visible: hovered
        Controls.ToolTip.text: text
    }

    // Scrolls the list so the row (and its nested properties) is visible;
    // after the layout settled.
    function reveal(row) {
        revealTimer.row = row;
        revealTimer.restart();
    }
    Timer {
        id: revealTimer
        property Item row: null
        interval: 0
        onTriggered: {
            if (row === null)
                return;
            const flick = listScroll.contentItem;
            const top = row.mapToItem(listColumn, 0, 0).y;
            const bottom = top + row.height;
            const viewTop = flick.contentY;
            const viewBottom = viewTop + flick.height;
            let target = viewTop;
            if (top < viewTop)
                target = top;
            else if (bottom > viewBottom)
                target = Math.min(top, bottom - flick.height);
            const maxY = Math.max(0, flick.contentHeight - flick.height);
            flick.contentY = Math.max(0, Math.min(maxY, target));
            row = null;
        }
    }

    // "Rename channel…": the user's name of one zone (canvas zone_names),
    // whether it is placed, split or neither.
    Kirigami.Dialog {
        id: renameDialog

        property string device: ""
        property int zone: -1
        readonly property string openRgbName: lightingPage.openRgbZoneName(device, zone)
        readonly property bool hasName: lightingPage.fresh() && device !== ""
            && (ledSync.channelName(device, zone) !== "" || ledSync.isChannelNameStale(device, zone))

        title: qsTr("Rename channel")
        preferredWidth: Kirigami.Units.gridUnit * 24
        standardButtons: Controls.Dialog.NoButton
        padding: Kirigami.Units.largeSpacing

        function openFor(device, zone) {
            renameDialog.device = device;
            renameDialog.zone = zone;
            channelNameField.text = ledSync.channelName(device, zone);
            open();
            channelNameField.forceActiveFocus();
            channelNameField.selectAll();
        }

        function accept() {
            if (channelNameField.text.trim() === "")
                return;
            ledSync.setChannelName(device, zone, channelNameField.text);
            close();
        }

        customFooterActions: [
            Kirigami.Action {
                text: qsTr("Rename")
                icon.name: "dialog-ok-apply"
                enabled: channelNameField.text.trim() !== ""
                onTriggered: renameDialog.accept()
            },
            Kirigami.Action {
                text: qsTr("Reset name")
                icon.name: "edit-reset"
                visible: renameDialog.hasName
                tooltip: qsTr("Show this channel under its OpenRGB name again")
                onTriggered: {
                    ledSync.clearChannelName(renameDialog.device, renameDialog.zone);
                    renameDialog.close();
                }
            },
            Kirigami.Action {
                text: qsTr("Cancel")
                icon.name: "dialog-cancel"
                onTriggered: renameDialog.close()
            }
        ]

        ColumnLayout {
            spacing: Kirigami.Units.smallSpacing
            Controls.Label {
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                text: qsTr("OpenRGB calls this channel “%1”. Your name is shown in this list and on the canvas; LED sync itself is not affected.")
                    .arg(renameDialog.openRgbName)
            }
            Controls.TextField {
                id: channelNameField
                objectName: "channelNameField"
                Layout.fillWidth: true
                maximumLength: 160 // UTF-16 units; the client cuts to 80 code points
                placeholderText: renameDialog.openRgbName
                Accessible.name: qsTr("Name of channel %1").arg(renameDialog.openRgbName)
                onAccepted: renameDialog.accept()
            }
        }
    }

    // A note while a name was given to a zone OpenRGB now lists under
    // another name: the entry is kept, the OpenRGB name shown.
    readonly property bool selectedChannelNameStale: fresh() && selectedDevice !== ""
        && ledSync.isChannelNameStale(selectedDevice, selectedZone)

    // Properties of the selected zone or strip that is placed: nested under
    // its row in the list. The controls are set from the placement whenever
    // it changes (never left on a broken binding).
    Component {
        id: stripPanelComponent

        ColumnLayout {
            id: stripPanel
            spacing: Kirigami.Units.smallSpacing

            function sync() {
                const p = lightingPage.selectedPlacement;
                if (p.device === undefined)
                    return;
                rotationCombo.currentIndex = Math.max(0, rotationCombo.indexOfValue(p.rotation));
                shapeCombo.currentIndex = Math.max(0, shapeCombo.indexOfValue(p.layout));
                reverseCheck.checked = p.reverse;
                if (!labelField.activeFocus)
                    labelField.text = p.label;
            }
            Component.onCompleted: sync()
            Connections {
                target: lightingPage
                function onSelectedPlacementChanged() { stripPanel.sync(); }
            }

            Kirigami.FormLayout {
                Layout.fillWidth: true

                Controls.TextField {
                    id: labelField
                    objectName: "stripNameField"
                    Kirigami.FormData.label: qsTr("Name:")
                    Layout.fillWidth: true
                    maximumLength: 160 // UTF-16 units; the client cuts to 80 code points
                    placeholderText: lightingPage.channelTitle(lightingPage.selectedDevice, lightingPage.selectedZone)
                    Accessible.name: qsTr("Name of the selected strip")
                    Accessible.description: qsTr("Shown on the canvas and in the list, for example “Front Panel”. Leave empty to use the channel name.")
                    onEditingFinished: {
                        const p = lightingPage.selectedPlacement;
                        if (p.device !== undefined && text !== p.label)
                            ledSync.setPartLabel(p.device, p.zone, p.first, text);
                    }
                }
                RowLayout {
                    Kirigami.FormData.label: qsTr("LEDs:")
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.smallSpacing
                    Controls.Label {
                        id: rangeSummary
                        Layout.fillWidth: true
                        wrapMode: Text.Wrap
                        text: {
                            const p = lightingPage.selectedPlacement;
                            if (p.device === undefined)
                                return "";
                            const info = lightingPage.selectedZoneInfo;
                            const range = lightingPage.placementRange(p);
                            if (info === null)
                                return range === "" ? qsTr("The whole zone") : range;
                            return range === "" ? qsTr("All %1 of the zone").arg(info.leds)
                                                : qsTr("%1 of %2").arg(range).arg(info.leds);
                        }
                    }
                    Controls.Button {
                        visible: lightingPage.canSplit(lightingPage.selectedZoneInfo)
                        text: lightingPage.selectedSplit ? qsTr("Edit strips…") : qsTr("Split…")
                        icon.name: "view-split-left-right"
                        Accessible.name: lightingPage.selectedSplit
                            ? qsTr("Edit the strips of this channel") : qsTr("Split this channel into strips")
                        Accessible.description: rangeSummary.text
                        onClicked: splitDialog.openFor(lightingPage.selectedDevice, lightingPage.selectedZone)
                    }
                }
                Controls.ComboBox {
                    id: rotationCombo
                    objectName: "rotationCombo"
                    Kirigami.FormData.label: qsTr("Rotation:")
                    textRole: "text"
                    valueRole: "value"
                    model: [
                        { text: qsTr("0°"), value: 0 },
                        { text: qsTr("90°"), value: 90 },
                        { text: qsTr("180°"), value: 180 },
                        { text: qsTr("270°"), value: 270 }
                    ]
                    // A wheel over the list must scroll it, not rotate.
                    wheelEnabled: false
                    Accessible.name: qsTr("Rotation of the selected strip")
                    Accessible.description: directionLabel.text
                    onActivated: function(index) { lightingPage.setSelectedRotation(valueAt(index)); }
                }
                // Single-type and 1-LED zones are one block of colour
                // whatever the layout: no choice to offer.
                Controls.Label {
                    Kirigami.FormData.label: qsTr("Shape:")
                    visible: lightingPage.selectedIsBlock
                    text: qsTr("One block (the whole rectangle shows one colour)")
                    wrapMode: Text.Wrap
                    Layout.fillWidth: true
                }
                Controls.ComboBox {
                    id: shapeCombo
                    objectName: "shapeCombo"
                    Kirigami.FormData.label: qsTr("Shape:")
                    visible: !lightingPage.selectedIsBlock
                    textRole: "text"
                    valueRole: "value"
                    model: [
                        { text: qsTr("Auto (from the zone type)"), value: "auto" },
                        { text: qsTr("Line"), value: "line" },
                        { text: qsTr("Ring (fan)"), value: "ring" }
                    ]
                    wheelEnabled: false
                    Accessible.name: qsTr("LED layout of the selected strip")
                    Accessible.description: qsTr("Auto follows the zone type; Ring places the LEDs on a circle, for fans and coolers.")
                    onActivated: function(index) { lightingPage.setSelectedLayout(valueAt(index)); }
                }
                Controls.CheckBox {
                    id: reverseCheck
                    objectName: "reverseCheck"
                    Kirigami.FormData.label: qsTr("Order:")
                    text: qsTr("Reverse LED order")
                    Accessible.name: qsTr("Reverse the LED order of the selected strip")
                    Accessible.description: directionLabel.text
                    onToggled: lightingPage.updateSelected({ reverse: checked })
                }
                // "First LED at the top, then clockwise." — the drawing
                // says the same with its marker and arrow.
                Controls.Label {
                    id: directionLabel
                    Kirigami.FormData.label: qsTr("Direction:")
                    visible: text !== ""
                    Layout.fillWidth: true
                    wrapMode: Text.Wrap
                    text: lightingPage.selectedIsBlock ? ""
                        : lightingPage.directionText(lightingPage.selectedPlacement,
                                                     lightingPage.shapeOf(lightingPage.selectedPlacement))
                }
            }

            // A strip whose rectangle runs the other way than its rotation
            // (after a manual resize): offered, never changed silently.
            RowLayout {
                Layout.fillWidth: true
                visible: lightingPage.selectedAxisMismatch
                spacing: Kirigami.Units.smallSpacing
                Kirigami.Icon {
                    source: "dialog-information"
                    Layout.preferredWidth: Kirigami.Units.iconSizes.small
                    Layout.preferredHeight: Kirigami.Units.iconSizes.small
                    Accessible.ignored: true
                }
                Controls.Label {
                    id: axisHint
                    Layout.fillWidth: true
                    wrapMode: Text.Wrap
                    font: Kirigami.Theme.smallFont
                    text: qsTr("The LEDs run across the short side — rotate to run them along it.")
                }
                Controls.Button {
                    text: qsTr("Rotate")
                    icon.name: "object-rotate-right"
                    Accessible.name: qsTr("Rotate the selected strip by 90°")
                    Accessible.description: axisHint.text
                    // 0↔90 and 180↔270 keep the first LED at the start
                    // (left/top) or the end (right/bottom). The rectangle
                    // already runs the new way: it is kept.
                    onClicked: {
                        const r = lightingPage.selectedPlacement.rotation;
                        lightingPage.updateSelected({ rotation: r === 0 ? 90 : r === 90 ? 0 : r === 180 ? 270 : 180 });
                    }
                }
            }

            // Reaches past the end of the zone: the worker drives the LEDs
            // that exist. A hint, not a warning.
            RowLayout {
                Layout.fillWidth: true
                visible: lightingPage.selectedClamped
                spacing: Kirigami.Units.smallSpacing
                Kirigami.Icon {
                    source: "dialog-information"
                    Layout.preferredWidth: Kirigami.Units.iconSizes.small
                    Layout.preferredHeight: Kirigami.Units.iconSizes.small
                    Accessible.ignored: true
                }
                Controls.Label {
                    Layout.fillWidth: true
                    wrapMode: Text.Wrap
                    font: Kirigami.Theme.smallFont
                    text: lightingPage.selectedClamped
                        ? qsTr("This strip reaches past the zone's %1 LEDs; LED sync drives the %2 that exist.")
                            .arg(lightingPage.selectedZoneInfo.leds)
                            .arg(lightingPage.partLeds(lightingPage.selectedPlacement))
                        : ""
                }
            }

            // Placed, but the worker ignores it: the stored zone name no
            // longer matches the zone at that index, or the strip starts
            // beyond the zone's LEDs.
            ColumnLayout {
                Layout.fillWidth: true
                visible: lightingPage.selectedStale
                spacing: Kirigami.Units.smallSpacing
                Controls.Label {
                    id: staleNote
                    Layout.fillWidth: true
                    wrapMode: Text.Wrap
                    text: lightingPage.selectedBeyondZone
                        ? qsTr("This strip starts at LED %1, but the zone has only %2 LEDs now. LED sync ignores it until its LEDs are edited.")
                            .arg(lightingPage.selectedPlacement.first + 1).arg(lightingPage.selectedZoneInfo.leds)
                        : qsTr("This placement was made for “%1”, but this zone is now “%2”. LED sync ignores it until it is re-linked.")
                            .arg(lightingPage.selectedPlaced ? lightingPage.selectedPlacement.zoneName : "")
                            .arg(lightingPage.selectedZoneInfo !== null ? lightingPage.selectedZoneInfo.name : qsTr("not listed"))
                }
                Controls.Button {
                    visible: !lightingPage.selectedBeyondZone
                    text: qsTr("Re-link to this zone")
                    icon.name: "insert-link"
                    enabled: lightingPage.selectedZoneInfo !== null && lightingPage.selectedZoneInfo.hasName
                    Accessible.description: staleNote.text
                    onClicked: ledSync.relinkPlacement(lightingPage.selectedDevice, lightingPage.selectedZone)
                }
            }

            Flow {
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing
                Controls.Button {
                    text: qsTr("Identify")
                    icon.name: "flashlight-on"
                    enabled: lightingPage.identifyEnabled
                    Accessible.name: lightingPage.identifyName
                    Accessible.description: lightingPage.identifyDescription
                    Controls.ToolTip.visible: hovered
                    Controls.ToolTip.text: Accessible.description
                    onClicked: lightingPage.identifySelected()
                }
                Controls.Button {
                    text: qsTr("Remove")
                    icon.name: "list-remove"
                    Accessible.name: lightingPage.selectedSplit
                        ? qsTr("Remove the selected strip from the canvas")
                        : qsTr("Remove the selected channel from the canvas")
                    Accessible.description: lightingPage.selectedSplit
                        ? qsTr("Its LEDs then take the colours of the whole wallpaper. Edit strips adds it back.") : ""
                    onClicked: lightingPage.removeSelected()
                }
            }
            Controls.Label {
                Layout.fillWidth: true
                visible: identifyTimer.running
                wrapMode: Text.Wrap
                text: qsTr("Flashing the LEDs…")
                Accessible.role: Accessible.AlertMessage
            }
        }
    }

    // Actions of a selected channel that is not placed as a whole: not
    // placed at all, or split into strips (its strips summary).
    Component {
        id: zonePanelComponent

        ColumnLayout {
            spacing: Kirigami.Units.smallSpacing

            Controls.Label {
                Layout.fillWidth: true
                visible: lightingPage.selectedFirst < 0
                wrapMode: Text.Wrap
                text: {
                    const parts = lightingPage.selectedParts;
                    let text = parts.length === 1 ? qsTr("Split into 1 strip:")
                                                  : qsTr("Split into %1 strips:").arg(parts.length);
                    for (const p of parts)
                        text += "\n• " + qsTr("%1 (%2)").arg(lightingPage.partTitle(p)).arg(lightingPage.placementRange(p));
                    const rest = lightingPage.uncoveredRanges(lightingPage.selectedDevice, lightingPage.selectedZone);
                    if (rest.length > 0)
                        text += "\n" + qsTr("%1 are in no strip: they take the colours of the whole wallpaper.").arg(rest.join(", "));
                    return text;
                }
            }
            Controls.Label {
                Layout.fillWidth: true
                visible: lightingPage.selectedFirst >= 0
                wrapMode: Text.Wrap
                text: qsTr("Not placed: this channel takes the colours of the whole wallpaper.")
            }
            Flow {
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing
                Controls.Button {
                    visible: lightingPage.selectedFirst >= 0 && lightingPage.selectedZoneInfo !== null
                    text: qsTr("Place")
                    icon.name: "list-add"
                    enabled: ledSync.placements.length < ledSync.maxPlacements
                    Accessible.name: qsTr("Place the selected channel on the canvas")
                    onClicked: lightingPage.place(lightingPage.selectedDevice, lightingPage.selectedZone)
                }
                Controls.Button {
                    visible: lightingPage.canSplit(lightingPage.selectedZoneInfo)
                    text: lightingPage.selectedSplit ? qsTr("Edit strips…") : qsTr("Split into strips…")
                    icon.name: "view-split-left-right"
                    Accessible.name: lightingPage.selectedSplit
                        ? qsTr("Edit the strips of this channel")
                        : qsTr("Split this channel into strips, each placed on its own")
                    onClicked: splitDialog.openFor(lightingPage.selectedDevice, lightingPage.selectedZone)
                }
                Controls.Button {
                    visible: lightingPage.selectedSplit && lightingPage.selectedFirst < 0
                    text: qsTr("Merge into one")
                    icon.name: "merge"
                    Accessible.name: qsTr("Merge the strips back into one channel")
                    Accessible.description: qsTr("The channel becomes one placement again, where its first strip is.")
                    onClicked: {
                        ledSync.mergeZone(lightingPage.selectedDevice, lightingPage.selectedZone);
                        lightingPage.selectedFirst = 0;
                    }
                }
                Controls.Button {
                    text: qsTr("Rename channel…")
                    icon.name: "edit-rename"
                    onClicked: renameDialog.openFor(lightingPage.selectedDevice, lightingPage.selectedZone)
                }
                Controls.Button {
                    text: qsTr("Identify")
                    icon.name: "flashlight-on"
                    enabled: lightingPage.identifyEnabled
                    Accessible.name: lightingPage.identifyName
                    Accessible.description: lightingPage.identifyDescription
                    Controls.ToolTip.visible: hovered
                    Controls.ToolTip.text: Accessible.description
                    onClicked: lightingPage.identifySelected()
                }
            }
            Controls.Label {
                Layout.fillWidth: true
                visible: identifyTimer.running
                wrapMode: Text.Wrap
                text: qsTr("Flashing the LEDs…")
                Accessible.role: Accessible.AlertMessage
            }
        }
    }

    // Identify (both panels): flashes the selected strip, or the channel.
    readonly property bool identifyEnabled: ledSync.state === "active" && selectedZoneInfo !== null
        && selectedDeviceSynced
    readonly property string identifyName: selectedPlaced && placementRange(selectedPlacement) !== ""
        ? qsTr("Identify the selected strip") : qsTr("Identify the selected channel")
    readonly property string identifyDescription: !selectedDeviceSynced
        ? qsTr("Not available: LED sync leaves this device alone. Turn it on in Settings to identify its zones.")
        : ledSync.state !== "active"
        ? qsTr("Available while LED sync is connected to OpenRGB and not paused.")
        : qsTr("Flashes these LEDs for about two seconds so you can see which ones they are.")
    function identifySelected() {
        const p = selectedPlacement;
        if (p.device !== undefined)
            ledSync.identify(p.device, p.zone, p.first, p.count);
        else
            ledSync.identify(selectedDevice, selectedZone);
    }
    Timer {
        id: identifyTimer
        interval: 2500
    }
    Connections {
        target: ledSync
        function onIdentifySent() { identifyTimer.restart(); }
    }

    // ---- Content -------------------------------------------------------------
    Kirigami.PlaceholderMessage {
        anchors.centerIn: parent
        width: parent.width - Kirigami.Units.gridUnit * 4
        visible: lightingPage.placeholder !== null
        icon.name: lightingPage.placeholder !== null ? lightingPage.placeholder.icon : ""
        text: lightingPage.placeholder !== null ? lightingPage.placeholder.text : ""
        explanation: lightingPage.placeholder !== null ? lightingPage.placeholder.explanation : ""
        helpfulAction: Kirigami.Action {
            enabled: lightingPage.placeholder !== null && lightingPage.placeholder.action !== ""
                && (lightingPage.placeholder.action !== "reprobe" || ledSync.canReprobe)
            visible: lightingPage.placeholder !== null && lightingPage.placeholder.action !== ""
            icon.name: lightingPage.placeholder !== null && lightingPage.placeholder.action === "settings"
                ? "configure" : "view-refresh"
            text: {
                const p = lightingPage.placeholder;
                if (p === null)
                    return "";
                return p.action === "settings" ? qsTr("Open Settings")
                     : p.action === "retry" ? qsTr("Try again") : qsTr("Check again");
            }
            onTriggered: {
                const p = lightingPage.placeholder;
                if (p === null)
                    return;
                if (p.action === "settings")
                    lightingPage.openSettingsRequested();
                else if (p.action === "retry")
                    ledSync.loadCanvas();
                else
                    ledSync.reprobe();
            }
        }

        Controls.BusyIndicator {
            Layout.alignment: Qt.AlignHCenter
            visible: lightingPage.placeholder !== null && lightingPage.placeholder.busy
            running: visible
            Accessible.name: lightingPage.placeholder !== null ? lightingPage.placeholder.text : ""
        }
    }

    GridLayout {
        anchors.fill: parent
        visible: lightingPage.showsCanvas
        columns: lightingPage.wide ? 2 : 1
        columnSpacing: Kirigami.Units.largeSpacing
        rowSpacing: Kirigami.Units.largeSpacing

        // ---- Canvas -------------------------------------------------------
        ColumnLayout {
            Layout.fillWidth: true
            Layout.fillHeight: true
            Layout.minimumHeight: Kirigami.Units.gridUnit * 10
            spacing: Kirigami.Units.smallSpacing

            Controls.Label {
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                opacity: 0.8
                text: qsTr("Place each zone where it sits next to your screen: it then takes the colours of that part of the wallpaper. Zones you do not place take the colours of the whole wallpaper.")
            }

            Kirigami.InlineMessage {
                Layout.fillWidth: true
                type: Kirigami.MessageType.Information
                visible: ledSync.showsPaused
                text: qsTr("LED sync is paused while a fullscreen app covers the desktop or the displays are off. Changes are saved and apply when it resumes.")
            }

            Kirigami.InlineMessage {
                Layout.fillWidth: true
                type: Kirigami.MessageType.Warning
                visible: ledSync.canvasError !== ""
                text: ledSync.canvasError
            }

            // The worker's own verdict on the canvas (led.status canvas).
            Kirigami.InlineMessage {
                Layout.fillWidth: true
                type: Kirigami.MessageType.Warning
                visible: ledSync.canvasLoadError !== ""
                text: qsTr("LED sync could not load the latest lighting layout and keeps using the previous one: %1")
                    .arg(ledSync.canvasLoadError)
            }
            Kirigami.InlineMessage {
                Layout.fillWidth: true
                type: Kirigami.MessageType.Warning
                visible: lightingPage.unmatchedPlacements > 0
                text: lightingPage.unmatchedPlacements === 1
                    ? qsTr("1 placed zone no longer matches a zone OpenRGB lists (renamed or reordered?). LED sync ignores it, so that zone takes the colours of the whole wallpaper. Select it to re-link or move it.")
                    : qsTr("%1 placed zones no longer match zones OpenRGB lists (renamed or reordered?). LED sync ignores them, so those zones take the colours of the whole wallpaper. Select one to re-link or move it.").arg(lightingPage.unmatchedPlacements)
            }

            Item {
                id: canvasContainer
                Layout.fillWidth: true
                Layout.fillHeight: true

                FocusScope {
                    id: canvasArea
                    objectName: "canvasArea"

                    readonly property real fitWidth: Math.min(canvasContainer.width,
                                                              canvasContainer.height * lightingPage.frameAspect)
                    width: fitWidth
                    height: fitWidth / lightingPage.frameAspect
                    anchors.centerIn: parent
                    activeFocusOnTab: true

                    Accessible.role: Accessible.Pane
                    Accessible.name: qsTr("Wallpaper frame")
                    Accessible.description: qsTr("Arrow keys move the selected zone or strip, Shift and arrow keys resize it, Delete removes it.")

                    // Arrow keys move the selected placement by 1 % of the
                    // frame, Shift+arrows resize it.
                    Keys.onPressed: function(event) {
                        const p = lightingPage.selectedPlacement;
                        if (p.device === undefined)
                            return;
                        const step = 0.01;
                        let dx = 0, dy = 0;
                        switch (event.key) {
                        case Qt.Key_Left: dx = -step; break;
                        case Qt.Key_Right: dx = step; break;
                        case Qt.Key_Up: dy = -step; break;
                        case Qt.Key_Down: dy = step; break;
                        case Qt.Key_Delete:
                            lightingPage.removeSelected();
                            event.accepted = true;
                            return;
                        default: return;
                        }
                        if (event.modifiers & Qt.ShiftModifier)
                            lightingPage.updateSelected({ w: p.w + dx, h: p.h + dy });
                        else
                            lightingPage.updateSelected({ x: Math.max(0, Math.min(1 - p.w, p.x + dx)),
                                                          y: Math.max(0, Math.min(1 - p.h, p.y + dy)) });
                        event.accepted = true;
                    }

                    Rectangle {
                        anchors.fill: parent
                        color: Kirigami.Theme.alternateBackgroundColor
                        border.width: canvasArea.activeFocus ? 2 : 1
                        border.color: canvasArea.activeFocus ? Kirigami.Theme.focusColor
                                                             : Qt.alpha(Kirigami.Theme.textColor, 0.3)
                        clip: true

                        Image {
                            id: background
                            anchors.fill: parent
                            anchors.margins: 1
                            source: lightingPage.backgroundUrl
                            fillMode: Image.PreserveAspectCrop
                            asynchronous: true
                            opacity: 0.7
                            Accessible.ignored: true
                        }

                        // Neutral grid when there is no preview image.
                        Repeater {
                            model: background.status === Image.Ready ? 0 : 9
                            delegate: Rectangle {
                                required property int index
                                x: (index + 1) * canvasArea.width / 10
                                width: 1
                                height: canvasArea.height
                                color: Qt.alpha(Kirigami.Theme.textColor, 0.12)
                            }
                        }
                        Repeater {
                            model: background.status === Image.Ready ? 0 : 9
                            delegate: Rectangle {
                                required property int index
                                y: (index + 1) * canvasArea.height / 10
                                height: 1
                                width: canvasArea.width
                                color: Qt.alpha(Kirigami.Theme.textColor, 0.12)
                            }
                        }
                    }

                    // Clicking empty canvas clears the selection.
                    MouseArea {
                        anchors.fill: parent
                        onClicked: {
                            lightingPage.clearSelection();
                            canvasArea.forceActiveFocus();
                        }
                    }

                    // Keyed on "device/zone/first": a geometry change
                    // updates the existing delegates instead of rebuilding
                    // them, so a save answer never cancels a drag.
                    Repeater {
                        model: ledSync.placementKeys
                        delegate: PlacementItem {
                            required property string modelData
                            objectName: "placement/" + modelData
                            readonly property var keyParts: modelData.split("/")
                            readonly property string device: keyParts[0]
                            readonly property int zoneIndex: parseInt(keyParts[1])
                            readonly property int firstLed: parseInt(keyParts[2])
                            livePlacement: lightingPage.fresh()
                                ? ledSync.placement(device, zoneIndex, firstLed) : ({})
                            frameWidth: canvasArea.width
                            frameHeight: canvasArea.height
                            shape: lightingPage.shapeOf(livePlacement)
                            zone: lightingPage.zoneInfo(device, zoneIndex)
                            partLeds: lightingPage.partLeds(livePlacement)
                            label: lightingPage.canvasLabel(livePlacement)
                            direction: lightingPage.directionText(livePlacement, shape)
                            connected: lightingPage.deviceInfo(device) !== null
                            stale: lightingPage.fresh() && ledSync.isPlacementStale(device, zoneIndex, firstLed)
                            clamped: lightingPage.fresh() && ledSync.isPartClamped(device, zoneIndex, firstLed)
                            selected: device === lightingPage.selectedDevice
                                && zoneIndex === lightingPage.selectedZone
                                && firstLed === lightingPage.selectedFirst
                            // The other strips of a selected zone are outlined.
                            sibling: !selected && device === lightingPage.selectedDevice
                                && zoneIndex === lightingPage.selectedZone
                            onSelectRequested: lightingPage.select(device, zoneIndex, firstLed)
                            onGeometryCommitted: function(x, y, w, h) {
                                const p = ledSync.placement(device, zoneIndex, firstLed);
                                if (p.device === undefined)
                                    return;
                                ledSync.setPlacement(device, zoneIndex, firstLed, x, y, w, h,
                                                     p.rotation, p.reverse, p.layout);
                            }
                        }
                    }
                }
            }

            Controls.Label {
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                opacity: 0.7
                text: lightingPage.backgroundUrl.toString() === ""
                    ? qsTr("Frame shown as a grid: apply a wallpaper to see it here.")
                    : qsTr("Background: the wallpaper applied most recently.")
            }
        }

        // ---- Side panel: devices → channels → strips ----------------------
        // The selected row carries its properties nested under it (one
        // place to edit), with a toggle to collapse them.
        ColumnLayout {
            Layout.fillHeight: true
            Layout.fillWidth: !lightingPage.wide
            Layout.preferredWidth: lightingPage.wide ? Kirigami.Units.gridUnit * 22 : -1
            Layout.maximumWidth: lightingPage.wide ? Kirigami.Units.gridUnit * 22 : Number.POSITIVE_INFINITY
            Layout.maximumHeight: lightingPage.wide ? Number.POSITIVE_INFINITY : lightingPage.height * 0.5
            spacing: Kirigami.Units.smallSpacing

            Controls.ScrollView {
                id: listScroll
                Layout.fillWidth: true
                Layout.fillHeight: true
                Layout.minimumHeight: Kirigami.Units.gridUnit * 6
                contentWidth: availableWidth
                Accessible.name: qsTr("Devices and channels")

                ColumnLayout {
                    id: listColumn
                    width: listScroll.availableWidth
                    spacing: Kirigami.Units.smallSpacing

                    Repeater {
                        model: ledSync.devices
                        delegate: ColumnLayout {
                            id: deviceDelegate
                            required property var modelData
                            readonly property bool synced: ledSync.disabledDevices.indexOf(modelData.id) < 0
                            Layout.fillWidth: true
                            spacing: 0

                            Kirigami.ListSectionHeader {
                                Layout.fillWidth: true
                                text: deviceDelegate.modelData.name
                            }
                            Controls.Label {
                                Layout.fillWidth: true
                                Layout.leftMargin: Kirigami.Units.largeSpacing
                                visible: !deviceDelegate.synced
                                wrapMode: Text.Wrap
                                opacity: 0.7
                                text: qsTr("Not synced: LED sync leaves this device alone. Turn it on in Settings.")
                            }
                            Controls.Label {
                                Layout.fillWidth: true
                                Layout.leftMargin: Kirigami.Units.largeSpacing
                                visible: deviceDelegate.modelData.zones.length === 0
                                wrapMode: Text.Wrap
                                opacity: 0.7
                                text: qsTr("OpenRGB lists no zones for this device.")
                            }

                            Repeater {
                                model: deviceDelegate.modelData.zones
                                delegate: ColumnLayout {
                                    id: zoneColumn
                                    required property var modelData
                                    readonly property string deviceId: deviceDelegate.modelData.id
                                    readonly property int zoneIndex: modelData.index
                                    readonly property var parts: lightingPage.fresh()
                                        ? ledSync.zoneParts(deviceId, zoneIndex) : []
                                    readonly property bool split: lightingPage.fresh()
                                        && ledSync.isZoneSplit(deviceId, zoneIndex)
                                    // The whole-zone placement (unsplit), or undefined.
                                    readonly property var whole: !split && parts.length === 1 ? parts[0] : undefined
                                    readonly property bool placed: parts.length > 0
                                    // The strips' first LEDs ("0,7"): a string, so it
                                    // notifies only when the set of strips changes and
                                    // the strip rows (and an open properties panel) are
                                    // not rebuilt by every edit.
                                    readonly property string stripFirsts: split
                                        ? parts.map(p => p.first).join(",") : ""
                                    readonly property var uncovered: split ? lightingPage.uncoveredRanges(deviceId, zoneIndex) : []
                                    readonly property string userName: lightingPage.channelName(deviceId, zoneIndex)
                                    // The user's channel name, else a whole placement's
                                    // label, else OpenRGB's name.
                                    readonly property string title: userName !== "" ? userName
                                        : whole !== undefined && whole.label !== "" ? whole.label : modelData.name
                                    readonly property string stateText: split
                                        ? (parts.length === 1 ? qsTr("1 strip") : qsTr("%1 strips").arg(parts.length))
                                        : placed ? qsTr("Placed") : qsTr("Not placed")
                                    readonly property bool rowSelected: lightingPage.isSelected(deviceId, zoneIndex, split ? -1 : 0)
                                    readonly property bool expanded: rowSelected && lightingPage.selectionExpanded
                                    Layout.fillWidth: true
                                    spacing: 0

                                    Connections {
                                        target: lightingPage
                                        function onRevealSerialChanged() {
                                            if (zoneColumn.rowSelected)
                                                lightingPage.reveal(zoneColumn);
                                        }
                                    }

                                    Controls.ItemDelegate {
                                        id: zoneDelegate
                                        objectName: "zoneRow/" + zoneColumn.deviceId + "/" + zoneColumn.zoneIndex
                                        Layout.fillWidth: true
                                        highlighted: zoneColumn.rowSelected
                                        text: zoneColumn.title
                                        Accessible.name: zoneColumn.title === zoneColumn.modelData.name
                                            ? qsTr("%1, %2").arg(zoneColumn.title).arg(zoneColumn.stateText)
                                            : qsTr("%1 (%2), %3").arg(zoneColumn.title).arg(zoneColumn.modelData.name).arg(zoneColumn.stateText)
                                        Accessible.description: lightingPage.kindText(zoneColumn.modelData)
                                        onClicked: lightingPage.selectZone(zoneColumn.deviceId, zoneColumn.zoneIndex)

                                        contentItem: RowLayout {
                                            spacing: Kirigami.Units.smallSpacing
                                            Kirigami.Icon {
                                                // Placed state is also in the text below.
                                                source: zoneColumn.split ? "view-split-left-right"
                                                    : zoneColumn.placed ? "checkmark" : ""
                                                Layout.preferredWidth: Kirigami.Units.iconSizes.small
                                                Layout.preferredHeight: Kirigami.Units.iconSizes.small
                                                Accessible.ignored: true
                                            }
                                            ColumnLayout {
                                                Layout.fillWidth: true
                                                spacing: 0
                                                Controls.Label {
                                                    Layout.fillWidth: true
                                                    text: zoneColumn.title
                                                    elide: Text.ElideRight
                                                    color: zoneDelegate.highlighted ? Kirigami.Theme.highlightedTextColor : Kirigami.Theme.textColor
                                                }
                                                Controls.Label {
                                                    objectName: "zoneSubtitle"
                                                    Layout.fillWidth: true
                                                    text: zoneColumn.title !== zoneColumn.modelData.name
                                                        ? qsTr("%1 · %2 · %3").arg(zoneColumn.modelData.name)
                                                            .arg(lightingPage.kindText(zoneColumn.modelData)).arg(zoneColumn.stateText)
                                                        : qsTr("%1 · %2").arg(lightingPage.kindText(zoneColumn.modelData))
                                                            .arg(zoneColumn.stateText)
                                                    elide: Text.ElideRight
                                                    font: Kirigami.Theme.smallFont
                                                    opacity: 0.7
                                                    color: zoneDelegate.highlighted ? Kirigami.Theme.highlightedTextColor : Kirigami.Theme.textColor
                                                }
                                            }
                                            Controls.ToolButton {
                                                objectName: "renameButton"
                                                icon.name: "edit-rename"
                                                display: Controls.AbstractButton.IconOnly
                                                text: qsTr("Rename channel…")
                                                Accessible.name: qsTr("Rename channel %1").arg(zoneColumn.title)
                                                Controls.ToolTip.visible: hovered
                                                Controls.ToolTip.text: text
                                                onClicked: renameDialog.openFor(zoneColumn.deviceId, zoneColumn.zoneIndex)
                                            }
                                            Controls.Button {
                                                // The open panel offers it too.
                                                visible: !zoneColumn.placed && !zoneColumn.expanded
                                                text: qsTr("Place")
                                                icon.name: "list-add"
                                                enabled: ledSync.placements.length < ledSync.maxPlacements
                                                Accessible.name: qsTr("Place %1 on the canvas").arg(zoneColumn.title)
                                                onClicked: lightingPage.place(zoneColumn.deviceId, zoneColumn.zoneIndex)
                                            }
                                            ExpandToggle {
                                                visible: zoneColumn.rowSelected
                                                expanded: zoneColumn.expanded
                                                onClicked: lightingPage.selectionExpanded = !lightingPage.selectionExpanded
                                                rowName: zoneColumn.title
                                            }
                                        }
                                    }

                                    // The channel's own properties: its
                                    // whole-zone placement, or (unplaced /
                                    // split) the channel's actions.
                                    Loader {
                                        Layout.fillWidth: true
                                        Layout.leftMargin: Kirigami.Units.gridUnit
                                        active: zoneColumn.expanded
                                        visible: active
                                        sourceComponent: lightingPage.selectedPlaced ? stripPanelComponent : zonePanelComponent
                                    }

                                    // Strips of a split zone, by first LED.
                                    Repeater {
                                        model: zoneColumn.stripFirsts === "" ? [] : zoneColumn.stripFirsts.split(",")
                                        delegate: ColumnLayout {
                                            id: partColumn
                                            required property string modelData
                                            readonly property int firstLed: parseInt(modelData)
                                            // The strip itself, live.
                                            readonly property var part: lightingPage.fresh()
                                                ? ledSync.placement(zoneColumn.deviceId, zoneColumn.zoneIndex, firstLed) : ({})
                                            readonly property string range: partColumn.part.device !== undefined ? lightingPage.placementRange(partColumn.part) : ""
                                            readonly property bool stale: lightingPage.fresh()
                                                && ledSync.isPlacementStale(zoneColumn.deviceId, zoneColumn.zoneIndex, firstLed)
                                            readonly property bool clamped: lightingPage.fresh()
                                                && ledSync.isPartClamped(zoneColumn.deviceId, zoneColumn.zoneIndex, firstLed)
                                            readonly property string stateText: stale ? qsTr("Ignored by LED sync")
                                                : clamped ? qsTr("Placed, shortened to the zone")
                                                : qsTr("Placed")
                                            readonly property string title: partColumn.part.device !== undefined ? lightingPage.partTitle(partColumn.part) : ""
                                            readonly property bool rowSelected: lightingPage.isSelected(zoneColumn.deviceId, zoneColumn.zoneIndex, firstLed)
                                            readonly property bool expanded: rowSelected && lightingPage.selectionExpanded
                                            Layout.fillWidth: true
                                            spacing: 0

                                            Connections {
                                                target: lightingPage
                                                function onRevealSerialChanged() {
                                                    if (partColumn.rowSelected)
                                                        lightingPage.reveal(partColumn);
                                                }
                                            }

                                            Controls.ItemDelegate {
                                                id: partDelegate
                                                objectName: "stripRow/" + zoneColumn.deviceId + "/"
                                                    + zoneColumn.zoneIndex + "/" + partColumn.firstLed
                                                Layout.fillWidth: true
                                                leftPadding: Kirigami.Units.gridUnit * 1.5
                                                highlighted: partColumn.rowSelected
                                                text: partColumn.title
                                                Accessible.name: qsTr("%1, %2, %3").arg(text).arg(partColumn.range).arg(partColumn.stateText)
                                                Accessible.description: qsTr("Strip of %1").arg(zoneColumn.title)
                                                onClicked: lightingPage.select(zoneColumn.deviceId, zoneColumn.zoneIndex,
                                                                               partColumn.firstLed, true)

                                                contentItem: RowLayout {
                                                    spacing: Kirigami.Units.smallSpacing
                                                    Kirigami.Icon {
                                                        source: partColumn.stale ? "emblem-warning" : "checkmark"
                                                        Layout.preferredWidth: Kirigami.Units.iconSizes.small
                                                        Layout.preferredHeight: Kirigami.Units.iconSizes.small
                                                        Accessible.ignored: true
                                                    }
                                                    ColumnLayout {
                                                        Layout.fillWidth: true
                                                        spacing: 0
                                                        Controls.Label {
                                                            Layout.fillWidth: true
                                                            text: partColumn.title
                                                            elide: Text.ElideRight
                                                            color: partDelegate.highlighted ? Kirigami.Theme.highlightedTextColor : Kirigami.Theme.textColor
                                                        }
                                                        Controls.Label {
                                                            Layout.fillWidth: true
                                                            text: qsTr("%1 · %2").arg(partColumn.range).arg(partColumn.stateText)
                                                            elide: Text.ElideRight
                                                            font: Kirigami.Theme.smallFont
                                                            opacity: 0.7
                                                            color: partDelegate.highlighted ? Kirigami.Theme.highlightedTextColor : Kirigami.Theme.textColor
                                                        }
                                                    }
                                                    ExpandToggle {
                                                        visible: partColumn.rowSelected
                                                        expanded: partColumn.expanded
                                                        onClicked: lightingPage.selectionExpanded = !lightingPage.selectionExpanded
                                                        rowName: partColumn.title
                                                    }
                                                }
                                            }

                                            Loader {
                                                Layout.fillWidth: true
                                                Layout.leftMargin: Kirigami.Units.gridUnit * 2
                                                active: partColumn.expanded
                                                visible: active
                                                sourceComponent: stripPanelComponent
                                            }
                                        }
                                    }

                                    Controls.Label {
                                        Layout.fillWidth: true
                                        Layout.leftMargin: Kirigami.Units.gridUnit * 1.5 + Kirigami.Units.iconSizes.small
                                        visible: zoneColumn.uncovered.length > 0
                                        wrapMode: Text.Wrap
                                        font: Kirigami.Theme.smallFont
                                        opacity: 0.7
                                        text: qsTr("%1: in no strip (whole wallpaper)").arg(zoneColumn.uncovered.join(", "))
                                    }
                                }
                            }
                        }
                    }
                }
            }

            Controls.Label {
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                opacity: 0.7
                readonly property int unlisted: lightingPage.unlistedPlacements
                visible: unlisted > 0
                text: unlisted === 1
                    ? qsTr("1 placed zone belongs to a device that is not connected right now. It is kept.")
                    : qsTr("%1 placed zones belong to devices that are not connected right now. They are kept.").arg(unlisted)
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing

                Controls.Button {
                    text: qsTr("Reset all…")
                    icon.name: "edit-reset"
                    enabled: ledSync.placements.length > 0
                    Accessible.name: qsTr("Reset the lighting layout")
                    onClicked: resetDialog.open()
                }
                Item { Layout.fillWidth: true }
                Controls.BusyIndicator {
                    visible: ledSync.canvasBusy
                    running: visible
                    Layout.preferredWidth: Kirigami.Units.iconSizes.small
                    Layout.preferredHeight: Kirigami.Units.iconSizes.small
                    Accessible.name: qsTr("Saving the lighting layout")
                }
            }

            Kirigami.LinkButton {
                Layout.fillWidth: true
                text: qsTr("Choose which devices are synced in Settings")
                Accessible.name: text
                onClicked: lightingPage.openSettingsRequested()
            }
        }
    }
}
