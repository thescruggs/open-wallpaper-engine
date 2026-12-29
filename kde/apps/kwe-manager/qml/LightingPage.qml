// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import QtQuick.Window
import org.kde.kirigami as Kirigami

// Lighting canvas (docs/backlog/OPENRGB_CANVAS.md slice C3): place each
// OpenRGB zone (a "channel" in every visible text; a "strip" is a part of a
// split channel) on a rectangle of the wallpaper frame. Everything comes from
// the `ledSync` client (led.status, led.canvas.get/set, led.identify); the
// daemon owns the canvas. A zone without a placement keeps sampling the
// whole frame, so an empty canvas changes nothing.
Kirigami.Page {
    id: lightingPage

    title: qsTr("Lighting")

    // Asks Main.qml to show Settings (per-device enable lives there).
    signal openSettingsRequested()

    actions: [
        Kirigami.Action {
            text: qsTr("Choose Synced Devices in Settings")
            icon.name: "configure"
            visible: lightingPage.showsCanvas
            onTriggered: lightingPage.openSettingsRequested()
        },
        Kirigami.Action {
            text: qsTr("Reset All…")
            icon.name: "edit-reset"
            icon.color: Kirigami.Theme.negativeTextColor
            tooltip: qsTr("Take every channel off the canvas")
            visible: lightingPage.showsCanvas
            enabled: ledSync.placements.length > 0
            onTriggered: resetDialog.open()
        }
    ]

    // One indent step of the list: strips under their channel, a panel
    // under its row.
    readonly property real listIndent: Kirigami.Units.gridUnit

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
    // Bumped by select(): the selected row scrolls itself into view, and
    // takes the keyboard focus when focusSelectedRow is set (the control
    // that was used is gone: Place, Remove, Merge).
    property int revealSerial: 0
    property bool focusSelectedRow: false
    // Device id → the user's choice for its "Not placed" group. Without
    // one it is closed, except while nothing at all is placed: Place is
    // then the only thing to do here.
    property var openGroups: ({})
    function groupOpen(id) {
        const chosen = openGroups[id];
        return chosen !== undefined ? chosen : fresh() && ledSync.placements.length === 0;
    }
    function setGroupOpen(id, open) {
        openGroups = Object.assign({}, openGroups, { [id]: open });
    }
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
    readonly property bool wide: width >= Kirigami.Units.gridUnit * 40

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
            focusContent();
        } else {
            ledSync.flush();
        }
    }

    // ---- Keyboard focus -------------------------------------------------
    readonly property Item focusedItem: Window.activeFocusItem
    onFocusedItemChanged: {
        // Tab never leaves the visible part of the list. A mouse press is
        // left alone: scrolling under the pointer would lose the click.
        if (focusedItem !== null && isInside(focusedItem, listColumn)
                && focusedItem.focusReason !== Qt.MouseFocusReason)
            reveal(focusedItem);
    }
    onShowsCanvasChanged: Qt.callLater(refocus)
    onPlaceholderChanged: Qt.callLater(refocus)

    function isInside(item, ancestor) {
        for (let p = item; p; p = p.parent) {
            if (p === ancestor)
                return true;
        }
        return false;
    }

    // The canvas when it is shown, else the placeholder's button, else the
    // page itself: never a hidden item.
    function focusContent() {
        if (showsCanvas) {
            canvasArea.forceActiveFocus();
            return;
        }
        let next = placeholderMessage.nextItemInFocusChain(true);
        for (let i = 0; i < 8 && next && isInside(next, placeholderMessage); ++i) {
            if (typeof next.click === "function") {
                next.forceActiveFocus(Qt.TabFocusReason);
                return;
            }
            next = next.nextItemInFocusChain(true);
        }
        // Not the page: it would hand the focus to the hidden canvas.
        placeholderMessage.forceActiveFocus();
    }

    // The content changed kind (loading, placeholder, canvas): move the
    // focus along only if nothing usable has it.
    function refocus() {
        if (!visible)
            return;
        const item = focusedItem;
        if (item === null || !item.visible || isInside(placeholderMessage, item)
                || (showsCanvas && isInside(item, placeholderMessage)))
            focusContent();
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

    // One placement covering the whole channel (not a strip).
    function isWhole(p) {
        return p.device !== undefined && p.first === 0 && p.count === 0;
    }

    // The one name the user gave the channel. A whole placement's label
    // (written by earlier versions) still counts while there is no channel
    // name; "" for neither.
    function userName(id, zone) {
        const name = channelName(id, zone);
        if (name !== "" || !fresh() || id === "")
            return name;
        const p = ledSync.placement(id, zone, 0);
        return isWhole(p) ? p.label : "";
    }

    // Sets (or with "" clears) that name; an old label it replaces goes,
    // so that it cannot come back later. Kept if the name was refused.
    function renameChannel(id, zone, name) {
        ledSync.setChannelName(id, zone, name);
        const p = ledSync.placement(id, zone, 0);
        if (isWhole(p) && p.label !== "" && (name.trim() === "" || ledSync.channelName(id, zone) !== ""))
            ledSync.setPartLabel(id, zone, 0, "");
    }

    // The zone's OpenRGB name ("Channel N" when not listed).
    function openRgbZoneName(id, zone) {
        const info = zoneInfo(id, zone);
        return info !== null ? info.name : qsTr("Channel %1").arg(zone + 1);
    }

    // What the channel is called: the user's name, else OpenRGB's.
    function channelTitle(id, zone) {
        const name = userName(id, zone);
        return name !== "" ? name : openRgbZoneName(id, zone);
    }

    function zoneLabel(id, zone) {
        const device = deviceInfo(id);
        if (device === null) {
            const name = userName(id, zone);
            return name !== "" ? qsTr("%1 (device not connected)").arg(name)
                               : qsTr("Channel %1 of a device that is not connected").arg(zone + 1);
        }
        return qsTr("%1 — %2").arg(device.name).arg(channelTitle(id, zone));
    }

    function kindText(info) {
        if (info === null)
            return "";
        const leds = qsTr("%n LED(s)", "", info.leds);
        switch (info.kind) {
        case "single": return qsTr("Single · %1").arg(leds);
        case "linear": return qsTr("Linear · %1").arg(leds);
        case "matrix": return qsTr("Grid %1 × %2 · %3").arg(info.matrixWidth).arg(info.matrixHeight).arg(leds);
        default: return leds;
        }
    }

    // Selects a zone or strip and expands its properties under its row in
    // the list (scrolled into view). From the canvas, the canvas keeps the
    // keyboard focus (arrow keys move the selection); from the list, the
    // row keeps it.
    function select(id, zone, first, fromList) {
        // First, so that a name being typed is finished before its field
        // goes away with the old selection.
        if (!fromList)
            canvasArea.forceActiveFocus();
        selectedDevice = id;
        selectedZone = zone;
        selectedFirst = first;
        selectionExpanded = true;
        ++revealSerial;
    }

    // Selects from the list and moves the focus to the selected row.
    function selectRow(id, zone, first) {
        focusSelectedRow = true;
        select(id, zone, first, true);
        focusSelectedRow = false;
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

    // Every placement in the order of the list: devices, then channels,
    // then strips; placements of devices that are not listed come last.
    // [deviceRank, zone, first, device]
    function placementOrder() {
        const ranks = {};
        ledSync.devices.forEach((device, i) => ranks[device.id] = i);
        const out = [];
        for (const p of ledSync.placements) {
            if (ranks[p.device] === undefined)
                ranks[p.device] = Object.keys(ranks).length;
            out.push([ranks[p.device], p.zone, p.first, p.device]);
        }
        return out.sort(compareOrder);
    }
    function compareOrder(a, b) {
        return a[0] - b[0] || a[1] - b[1] || a[2] - b[2];
    }

    // Selects the placement after (or before) the selected one; with none
    // selected, the first (or last). False at the ends.
    function selectNextPlacement(forward) {
        const order = placementOrder();
        if (!forward)
            order.reverse();
        let next = order[0];
        if (selectedDevice !== "") {
            const known = order.find(o => o[3] === selectedDevice);
            const listed = ledSync.devices.findIndex(device => device.id === selectedDevice);
            const here = [known !== undefined ? known[0] : listed, selectedZone, selectedFirst];
            next = order.find(o => forward ? compareOrder(o, here) > 0 : compareOrder(o, here) < 0);
        }
        if (next === undefined)
            return false;
        select(next[3], next[1], next[2], false);
        // The focus stays on the canvas, so a screen reader is told.
        const p = selectedPlacement;
        canvasArea.Accessible.announce(qsTr("%1. %2").arg(canvasLabel(p)).arg(directionText(p, shapeOf(p))));
        return true;
    }

    // ---- Remove, merge, undo ---------------------------------------------
    // The last removal or merge, for Undo: {device, zone, merged, parts}.
    property var undoRecord: null

    function removeSelected() {
        const p = selectedPlacement;
        if (p.device === undefined)
            return;
        const fromCanvas = canvasArea.activeFocus;
        const name = canvasLabel(p);
        ledSync.removePlacement(p.device, p.zone, p.first);
        offerUndo({ device: p.device, zone: p.zone, merged: false, parts: [p] },
                  qsTr("“%1” was removed from the canvas.").arg(name));
        const first = ledSync.isZoneSplit(p.device, p.zone) ? -1 : 0;
        // Its row moves to the "Not placed" group: keep it in view.
        if (ledSync.zoneParts(p.device, p.zone).length === 0)
            setGroupOpen(p.device, true);
        if (fromCanvas)
            select(p.device, p.zone, first, false);
        else
            selectRow(p.device, p.zone, first);
    }

    function mergeSelected() {
        const device = selectedDevice;
        const zone = selectedZone;
        const parts = selectedParts;
        ledSync.mergeZone(device, zone);
        offerUndo({ device: device, zone: zone, merged: true, parts: parts },
                  qsTr("The strips of “%1” were merged.").arg(channelTitle(device, zone)));
        selectRow(device, zone, 0);
    }

    function offerUndo(record, message) {
        // A strip that starts beyond the channel's LEDs cannot be written
        // again (the client refuses it); it drove nothing.
        const leds = zoneLeds(record.device, record.zone);
        const possible = record.parts.every(p => isWhole(p) || leds < 0 || p.first < leds);
        undoRecord = possible ? record : null;
        if (possible)
            applicationWindow().showPassiveNotification(message, "long", qsTr("Undo"), () => undo(record));
        else
            applicationWindow().showPassiveNotification(message);
    }

    // Puts the parts of the record back as they were. The rest of the
    // canvas keeps what was edited since.
    function undo(record) {
        if (record === null || record.used)
            return;
        record.used = true;
        if (undoRecord === record)
            undoRecord = null;
        const device = record.device;
        const zone = record.zone;
        const leds = zoneLeds(device, zone);
        const whole = record.parts.length === 1 && isWhole(record.parts[0]);
        if (!whole) {
            const parts = (record.merged ? [] : ledSync.zoneParts(device, zone)).concat(record.parts);
            const error = ledSync.splitZone(device, zone, parts.map(p => ({
                label: p.label,
                first: p.first,
                // Past the last LED means "to the end".
                count: leds >= 0 && p.first + p.count > leds ? 0 : p.count
            })));
            if (error !== "") {
                applicationWindow().showPassiveNotification(qsTr("Could not undo: %1").arg(error), "long");
                return;
            }
        }
        for (const p of record.parts) {
            ledSync.setPlacement(device, zone, p.first, p.x, p.y, p.w, p.h, p.rotation, p.reverse, p.layout);
            if (whole)
                ledSync.setPartLabel(device, zone, p.first, p.label);
        }
        select(device, zone, record.merged ? -1 : record.parts[0].first, false);
    }

    Shortcut {
        sequences: [StandardKey.Undo]
        enabled: lightingPage.visible && lightingPage.undoRecord !== null
        onActivated: lightingPage.undo(lightingPage.undoRecord)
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

    // Canvas label (and accessible name). A whole channel: its name. A
    // strip: its label, else the channel's user name with the LED range.
    // Without any name "Device — Channel" (with the range).
    function canvasLabel(p) {
        if (p.device === undefined)
            return "";
        const name = userName(p.device, p.zone);
        const channel = name !== "" ? name : zoneLabel(p.device, p.zone);
        if (isWhole(p))
            return channel;
        return p.label !== "" ? p.label : qsTr("%1 · %2").arg(channel).arg(placementRange(p));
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

    // "" when every LED is in a strip.
    function uncoveredText(ranges) {
        return ranges.length === 0 ? ""
            : qsTr("Not in any strip, so in the colors of the whole wallpaper: %1").arg(ranges.join(", "));
    }

    function canSplit(info) {
        return info !== null && info.kind === "linear" && info.leds > 1;
    }

    // Where the first LED sits and which way the LEDs run, in words (also
    // the accessible description): mirrors the worker's mapping.
    function directionText(p, shape) {
        if (p.device === undefined)
            return "";
        const index = Math.round(p.rotation / 90) % 4;
        if (shape === "ring")
            return p.reverse
                ? [qsTr("First LED at the top, then counter-clockwise."),
                   qsTr("First LED at the right, then counter-clockwise."),
                   qsTr("First LED at the bottom, then counter-clockwise."),
                   qsTr("First LED at the left, then counter-clockwise.")][index]
                : [qsTr("First LED at the top, then clockwise."),
                   qsTr("First LED at the right, then clockwise."),
                   qsTr("First LED at the bottom, then clockwise."),
                   qsTr("First LED at the left, then clockwise.")][index];
        if (shape === "line")
            return [qsTr("First LED at the left, last at the right."),
                    qsTr("First LED at the top, last at the bottom."),
                    qsTr("First LED at the right, last at the left."),
                    qsTr("First LED at the bottom, last at the top.")][p.reverse ? (index + 2) % 4 : index];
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
        // The group stays open while its channels are being placed.
        setGroupOpen(id, true);
        selectRow(id, zone, 0);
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

    // ---- Canvas colours -----------------------------------------------------
    // Some schemes have a highlight or focus colour close to the background:
    // below 3:1 the text colour is used instead.
    readonly property color accentColor: visibleColor(Kirigami.Theme.highlightColor)
    readonly property color focusRingColor: visibleColor(Kirigami.Theme.focusColor)
    function visibleColor(color) {
        return contrast(color, Kirigami.Theme.backgroundColor) >= 3 ? color : Kirigami.Theme.textColor;
    }
    // WCAG contrast ratio of two opaque colours.
    function contrast(a: color, b: color): real {
        const linear = v => v <= 0.04045 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
        const luminance = c => 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b);
        const la = luminance(a);
        const lb = luminance(b);
        return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05);
    }

    // ---- Canvas labels ------------------------------------------------------
    // Labels never cover each other: the selected and the hovered placement
    // choose first, each other one shows its label only where it is free.
    // Hidden ones are a selection, a hover or a look at the list away.
    function layoutLabels() {
        const items = [];
        for (let i = 0; i < placementRepeater.count; ++i) {
            const item = placementRepeater.itemAt(i);
            if (item !== null)
                items.push(item);
        }
        const first = items.filter(item => item.selected)
            .concat(items.filter(item => item.hovered && !item.selected));
        const ordered = first.concat(items.filter(item => !item.emphasised));
        const overlaps = (r, t) => r.x < t.x + t.width && t.x < r.x + r.width
            && r.y < t.y + t.height && t.y < r.y + r.height;
        const markers = items.map(item => item.markerRect);
        const taken = [];
        for (const item of ordered) {
            const places = item.labelCandidates;
            const free = r => !taken.some(t => overlaps(r, t));
            // Clear of every first-LED marker if possible.
            let slot = places.findIndex(r => free(r) && !markers.some(m => m.width > 0 && overlaps(r, m)));
            if (slot < 0)
                slot = places.findIndex(free);
            if (slot < 0 && item.emphasised)
                slot = 0;
            item.labelSlot = slot;
            if (slot >= 0)
                taken.push(places[slot]);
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
                     explanation: qsTr("Until then every device takes the colors of the whole wallpaper. Update KDE Wallpaper Engine and restart its service to place devices."), action: "" };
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

    function refocusAfterReset() {
        if (ledSync.placements.length === 0)
            focusContent();
    }
    Kirigami.PromptDialog {
        id: resetDialog
        title: qsTr("Reset All Placements")
        subtitle: qsTr("Every channel is taken off the canvas and takes the colors of the whole wallpaper again, including channels of devices that are not connected right now. Channel names are kept. This cannot be undone.")
        standardButtons: Controls.Dialog.NoButton
        customFooterActions: [
            Kirigami.Action {
                text: qsTr("Reset All")
                icon.name: "edit-reset"
                icon.color: Kirigami.Theme.negativeTextColor
                onTriggered: {
                    lightingPage.undoRecord = null;
                    lightingPage.clearSelection();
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
        // The page action that opened it may be disabled now.
        onClosed: lightingPage.refocusAfterReset()
    }

    // "Split Into Strips…": the parts of one linear channel. LED numbers are
    // 1-based and inclusive here ("1–7"); Apply turns them into the
    // zero-based first/count of the canvas. A row whose first LED is
    // unchanged keeps its place on the canvas.
    Kirigami.Dialog {
        id: splitDialog
        objectName: "splitDialog"

        property string device: ""
        property int zone: -1
        property int leds: 0
        property string zoneName: ""
        // Bumped on every row edit: the ListModel's own changes do not
        // re-run the validation bindings.
        property int revision: 0
        property string applyError: ""

        property bool wasSplit: false
        property bool applied: false
        // Columns of the header and the rows.
        readonly property real spinWidth: Kirigami.Units.gridUnit * 6
        readonly property real buttonWidth: Kirigami.Units.gridUnit * 2

        title: wasSplit ? qsTr("Edit Strips of “%1”").arg(zoneName) : qsTr("Split “%1” Into Strips").arg(zoneName)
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
            splitDialog.wasSplit = ledSync.isZoneSplit(device, zone);
            splitDialog.applied = false;
            splitDialog.applyError = "";
            stripRows.clear();
            // The spin boxes stop at the channel's last LED, so a strip
            // that reaches past it is shown cut to it.
            for (const p of ledSync.zoneParts(device, zone)) {
                const last = p.count === 0 ? info.leds : Math.min(info.leds, p.first + p.count);
                stripRows.append({ label: p.label, first: Math.min(info.leds, p.first + 1), last: last, toEnd: p.count === 0 });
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

        // LEDs in no row, sorted, as [first, last].
        function gaps() {
            const rows = [];
            for (let i = 0; i < stripRows.count; ++i)
                rows.push(rowAt(i));
            rows.sort((a, b) => a.first - b.first);
            const out = [];
            let next = 1;
            for (const row of rows) {
                if (row.first > next)
                    out.push([next, row.first - 1]);
                next = Math.max(next, row.last + 1);
            }
            if (next <= leds)
                out.push([next, leds]);
            return out;
        }

        // The row "Add Strip" divides when every LED is taken: the last on
        // the channel, or the longest when that one has a single LED.
        function rowToDivide() {
            let last = -1, longest = -1;
            for (let i = 0; i < stripRows.count; ++i) {
                const row = rowAt(i);
                if (last < 0 || row.first > rowAt(last).first)
                    last = i;
                if (longest < 0 || row.last - row.first > rowAt(longest).last - rowAt(longest).first)
                    longest = i;
            }
            const row = last < 0 || rowAt(last).last === rowAt(last).first ? longest : last;
            return row >= 0 && rowAt(row).last > rowAt(row).first ? row : -1;
        }

        // Why "Add Strip" is disabled, or what it will do ("" = add the
        // free LEDs).
        readonly property bool canAdd: {
            revision;
            return rowsValid && stripRows.count < 64 && (gaps().length > 0 || rowToDivide() >= 0);
        }
        readonly property string addHint: {
            revision;
            if (!rowsValid)
                return qsTr("Fix the marked strips before adding another.");
            if (stripRows.count >= 64)
                return qsTr("A channel can have at most 64 strips.");
            if (gaps().length > 0)
                return "";
            return rowToDivide() >= 0 ? qsTr("Every LED is in a strip: adding one divides an existing strip in two.")
                                      : qsTr("Every LED already has its own strip.");
        }

        // The new row takes the free LEDs after the last strip, else the
        // first gap, else half of an existing strip: never an overlap.
        function addRow() {
            const free = gaps();
            if (free.length > 0) {
                const [first, last] = free[free.length - 1][1] === leds ? free[free.length - 1] : free[0];
                stripRows.append({ label: "", first: first, last: last, toEnd: last === leds });
            } else {
                const i = rowToDivide();
                if (i < 0)
                    return;
                const row = rowAt(i);
                const last = row.last;
                const toEnd = row.toEnd;
                const middle = row.first + Math.floor((last - row.first + 1) / 2) - 1;
                stripRows.setProperty(i, "last", middle);
                stripRows.setProperty(i, "toEnd", false);
                stripRows.append({ label: "", first: middle + 1, last: last, toEnd: toEnd });
            }
            splitDialog.applyError = "";
            ++splitDialog.revision;
        }

        function removeRow(i) {
            stripRows.remove(i);
            splitDialog.applyError = "";
            ++splitDialog.revision;
            // The focused row is gone.
            const row = stripRepeater.itemAt(Math.min(i, stripRows.count - 1));
            if (row !== null)
                row.focusName();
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
                    error = qsTr("The channel has only %n LED(s).", "", leds);
                else if (row.last > leds)
                    error = qsTr("Ends after the channel's last LED (%1).").arg(leds);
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
            return lightingPage.uncoveredText(gaps().map(
                ([first, last]) => lightingPage.rangeText(first - 1, last - first + 1, leds)));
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
            splitDialog.applied = true;
            close();
        }
        // The button that opened it may be gone (other panel).
        onClosed: {
            if (applied)
                lightingPage.selectRow(device, zone, lightingPage.selectedFirst);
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
                // Without it the unwrapped text sets the dialog's width.
                Layout.preferredWidth: Kirigami.Units.gridUnit * 30
                wrapMode: Text.Wrap
                text: qsTr("One channel can feed several strips chained together. Give each strip its LEDs, counted from 1 at the connector, and a name; each is then placed and rotated on its own. This channel has %n LED(s).", "", splitDialog.leds)
            }

            RowLayout {
                Layout.fillWidth: true
                Layout.topMargin: Kirigami.Units.smallSpacing
                spacing: Kirigami.Units.smallSpacing
                SmallLabel {
                    Layout.fillWidth: true
                    text: qsTr("Name")
                    Accessible.ignored: true
                }
                SmallLabel {
                    Layout.preferredWidth: splitDialog.spinWidth
                    text: qsTr("First LED")
                    Accessible.ignored: true
                }
                SmallLabel {
                    Layout.preferredWidth: splitDialog.spinWidth
                    text: qsTr("Last LED")
                    Accessible.ignored: true
                }
                Item { Layout.preferredWidth: splitDialog.buttonWidth }
            }

            Repeater {
                id: stripRepeater
                model: stripRows
                delegate: ColumnLayout {
                    id: stripRow
                    required property int index
                    required property string label
                    required property int first
                    required property int last
                    readonly property string error: splitDialog.rowErrors[index] !== undefined ? splitDialog.rowErrors[index] : ""
                    function focusName() { stripNameEdit.forceActiveFocus(Qt.TabFocusReason); }
                    Layout.fillWidth: true
                    spacing: 0

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: Kirigami.Units.smallSpacing
                        Controls.TextField {
                            id: stripNameEdit
                            Layout.fillWidth: true
                            text: stripRow.label
                            maximumLength: 160
                            placeholderText: qsTr("For example Front Panel")
                            Accessible.name: qsTr("Name of strip %1").arg(stripRow.index + 1)
                            onTextEdited: splitDialog.edit(stripRow.index, "label", text)
                        }
                        Controls.SpinBox {
                            Layout.preferredWidth: splitDialog.spinWidth
                            from: 1
                            to: Math.max(1, splitDialog.leds)
                            editable: true
                            value: stripRow.first
                            Accessible.name: qsTr("First LED of strip %1").arg(stripRow.index + 1)
                            onValueModified: splitDialog.edit(stripRow.index, "first", value)
                        }
                        Controls.SpinBox {
                            Layout.preferredWidth: splitDialog.spinWidth
                            from: 1
                            to: Math.max(1, splitDialog.leds)
                            editable: true
                            value: stripRow.last
                            Accessible.name: qsTr("Last LED of strip %1").arg(stripRow.index + 1)
                            onValueModified: splitDialog.edit(stripRow.index, "last", value)
                        }
                        IconToolButton {
                            Layout.preferredWidth: splitDialog.buttonWidth
                            icon.name: "list-remove"
                            enabled: stripRows.count > 1
                            text: qsTr("Remove strip %1").arg(stripRow.index + 1)
                            onClicked: splitDialog.removeRow(stripRow.index)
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
                        SmallLabel {
                            Layout.fillWidth: true
                            text: stripRow.error
                            Accessible.role: Accessible.AlertMessage
                        }
                    }
                }
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: Kirigami.Units.largeSpacing
                Controls.Button {
                    objectName: "addStripButton"
                    text: qsTr("Add Strip")
                    icon.name: "list-add"
                    enabled: splitDialog.canAdd
                    Accessible.description: splitDialog.addHint
                    onClicked: splitDialog.addRow()
                }
                SmallLabel {
                    Layout.fillWidth: true
                    text: splitDialog.addHint
                }
            }

            SmallLabel {
                Layout.fillWidth: true
                visible: text !== ""
                text: splitDialog.uncoveredText
            }

            Kirigami.InlineMessage {
                Layout.fillWidth: true
                type: Kirigami.MessageType.Error
                visible: splitDialog.applyError !== ""
                text: splitDialog.applyError
            }
        }
    }

    // SecondaryLabel.qml and IconButton.qml, repeated here: the page is also
    // compiled into the lighting page test's own QML module, which does not
    // list those two files.
    component SmallLabel: Controls.Label {
        font: Kirigami.Theme.smallFont
        textFormat: Text.PlainText
        wrapMode: Text.WordWrap
    }
    component IconToolButton: Controls.ToolButton {
        display: Controls.AbstractButton.IconOnly
        Accessible.name: text
        Controls.ToolTip.visible: hovered || visualFocus
        Controls.ToolTip.text: text
    }

    // The expand / collapse toggle of the selected row.
    component ExpandToggle: IconToolButton {
        property bool expanded: false
        property string rowName: ""
        objectName: "expandToggle"
        icon.name: expanded ? "arrow-down" : (mirrored ? "arrow-left" : "arrow-right")
        text: expanded ? qsTr("Hide the properties of %1").arg(rowName)
                       : qsTr("Show the properties of %1").arg(rowName)
        Accessible.expandable: true
        Accessible.expanded: expanded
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
            if (row === null || !lightingPage.isInside(row, listColumn))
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

    // "Rename Channel…": the user's name of one zone (canvas zone_names),
    // whether it is placed, split or neither.
    Kirigami.Dialog {
        id: renameDialog

        property string device: ""
        property int zone: -1
        readonly property string openRgbName: lightingPage.openRgbZoneName(device, zone)
        readonly property bool hasName: lightingPage.fresh() && device !== ""
            && (lightingPage.userName(device, zone) !== "" || ledSync.isChannelNameStale(device, zone))

        title: qsTr("Rename Channel")
        preferredWidth: Kirigami.Units.gridUnit * 24
        standardButtons: Controls.Dialog.NoButton
        padding: Kirigami.Units.largeSpacing

        function openFor(device, zone) {
            renameDialog.device = device;
            renameDialog.zone = zone;
            channelNameField.text = lightingPage.userName(device, zone);
            open();
            channelNameField.forceActiveFocus();
            channelNameField.selectAll();
        }

        function accept() {
            if (channelNameField.text.trim() === "")
                return;
            lightingPage.renameChannel(device, zone, channelNameField.text);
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
                text: qsTr("Reset Name")
                icon.name: "edit-reset"
                visible: renameDialog.hasName
                tooltip: qsTr("Show this channel under its OpenRGB name again")
                onTriggered: {
                    lightingPage.renameChannel(renameDialog.device, renameDialog.zone, "");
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
                Layout.preferredWidth: Kirigami.Units.gridUnit * 22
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

            // The placement this panel was opened for. The selection moves on
            // before the panel is destroyed, and a name still being typed is
            // finished then: it must reach this one.
            property var target: null
            // An unsplit channel has one name, the channel's; a strip has
            // its own.
            function storedName(p) {
                return lightingPage.isWhole(p) ? lightingPage.userName(p.device, p.zone) : p.label;
            }

            function sync() {
                const p = lightingPage.selectedPlacement;
                if (p.device === undefined)
                    return;
                if (target === null)
                    target = { device: p.device, zone: p.zone, first: p.first };
                else if (target.device !== p.device || target.zone !== p.zone || target.first !== p.first)
                    return;
                rotationCombo.currentIndex = Math.max(0, rotationCombo.indexOfValue(p.rotation));
                shapeCombo.currentIndex = Math.max(0, shapeCombo.indexOfValue(p.layout));
                reverseCheck.checked = p.reverse;
                if (!labelField.activeFocus)
                    labelField.text = storedName(p);
            }
            Component.onCompleted: sync()
            Connections {
                target: lightingPage
                function onSelectedPlacementChanged() { stripPanel.sync(); }
                // The channel's name is not part of the placement.
                function onCanvasRevisionChanged() { stripPanel.sync(); }
            }

            Kirigami.FormLayout {
                Layout.fillWidth: true

                Controls.TextField {
                    id: labelField
                    objectName: "stripNameField"
                    Kirigami.FormData.label: qsTr("Name:")
                    Layout.fillWidth: true
                    maximumLength: 160 // UTF-16 units; the client cuts to 80 code points
                    placeholderText: lightingPage.selectedSplit
                        ? lightingPage.channelTitle(lightingPage.selectedDevice, lightingPage.selectedZone)
                        : lightingPage.openRgbZoneName(lightingPage.selectedDevice, lightingPage.selectedZone)
                    Accessible.name: lightingPage.selectedSplit
                        ? qsTr("Name of the selected strip") : qsTr("Name of the selected channel")
                    Accessible.description: lightingPage.selectedSplit
                        ? qsTr("Shown on the canvas and in the list, for example “Front Panel”. Leave empty to use the channel name.")
                        : qsTr("Shown on the canvas and in the list. Leave empty to use the OpenRGB name.")
                    onEditingFinished: {
                        const t = stripPanel.target;
                        const p = t !== null ? ledSync.placement(t.device, t.zone, t.first) : ({});
                        if (p.device === undefined || text === stripPanel.storedName(p))
                            return;
                        if (lightingPage.isWhole(p))
                            lightingPage.renameChannel(p.device, p.zone, text);
                        else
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
                                return range === "" ? qsTr("The whole channel") : range;
                            return range === "" ? qsTr("All %n LED(s)", "", info.leds)
                                                : qsTr("%1 of %2").arg(range).arg(info.leds);
                        }
                    }
                    Controls.Button {
                        visible: lightingPage.canSplit(lightingPage.selectedZoneInfo)
                        text: lightingPage.selectedSplit ? qsTr("Edit Strips…") : qsTr("Split Into Strips…")
                        icon.name: "view-split-left-right"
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
                    Accessible.name: qsTr("Rotation of the selected placement")
                    Accessible.description: directionLabel.text
                    onActivated: function(index) { lightingPage.setSelectedRotation(valueAt(index)); }
                }
                // Single-type and 1-LED channels are one block of colour
                // whatever the layout: no choice to offer.
                Controls.Label {
                    Kirigami.FormData.label: qsTr("Shape:")
                    visible: lightingPage.selectedIsBlock
                    text: qsTr("One block (the whole rectangle shows one color)")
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
                        { text: qsTr("Auto (from the channel type)"), value: "auto" },
                        { text: qsTr("Line"), value: "line" },
                        { text: qsTr("Ring (fan)"), value: "ring" }
                    ]
                    wheelEnabled: false
                    Accessible.name: qsTr("Shape of the selected placement")
                    Accessible.description: qsTr("Auto follows the channel type; Ring places the LEDs on a circle, for fans and coolers.")
                    onActivated: function(index) { lightingPage.setSelectedLayout(valueAt(index)); }
                }
                Controls.CheckBox {
                    id: reverseCheck
                    objectName: "reverseCheck"
                    Kirigami.FormData.label: qsTr("Order:")
                    text: qsTr("Reverse LED order")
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
                    Accessible.name: qsTr("Rotate the selected placement by 90°")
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
                        ? qsTr("This strip reaches past the end of the channel. LED sync drives the %n LED(s) that exist.", "",
                               lightingPage.partLeds(lightingPage.selectedPlacement))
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
                        ? qsTr("This strip starts at LED %1, but the channel has only %n LED(s) now. LED sync ignores it until its LEDs are edited.", "",
                               lightingPage.selectedZoneInfo.leds).arg(lightingPage.selectedPlacement.first + 1)
                        : !lightingPage.selectedStale ? ""
                        : lightingPage.selectedZoneInfo === null
                        ? qsTr("This placement was made for “%1”, which OpenRGB no longer lists. LED sync ignores it.")
                            .arg(lightingPage.selectedPlacement.zoneName)
                        : qsTr("This placement was made for “%1”, but this channel is now “%2”. LED sync ignores it until it is re-linked.")
                            .arg(lightingPage.selectedPlacement.zoneName).arg(lightingPage.selectedZoneInfo.name)
                }
                Controls.Button {
                    visible: !lightingPage.selectedBeyondZone && lightingPage.selectedZoneInfo !== null
                        && lightingPage.selectedZoneInfo.hasName
                    text: qsTr("Re-link to This Channel")
                    icon.name: "insert-link"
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
                    Controls.ToolTip.visible: hovered || visualFocus
                    Controls.ToolTip.text: lightingPage.identifyDescription
                    onClicked: lightingPage.identifySelected()
                }
                Controls.Button {
                    text: qsTr("Remove")
                    icon.name: "list-remove"
                    Accessible.name: lightingPage.selectedSplit
                        ? qsTr("Remove the selected strip from the canvas")
                        : qsTr("Remove the selected channel from the canvas")
                    Accessible.description: lightingPage.selectedSplit
                        ? qsTr("Its LEDs then take the colors of the whole wallpaper. Edit Strips adds it back.") : ""
                    onClicked: lightingPage.removeSelected()
                }
            }
            Loader {
                Layout.fillWidth: true
                sourceComponent: identifyNoteComponent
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
                    let text = qsTr("Split into %n strip(s):", "", parts.length);
                    for (const p of parts)
                        text += "\n• " + qsTr("%1 (%2)").arg(lightingPage.partTitle(p)).arg(lightingPage.placementRange(p));
                    const rest = lightingPage.uncoveredText(
                        lightingPage.uncoveredRanges(lightingPage.selectedDevice, lightingPage.selectedZone));
                    if (rest !== "")
                        text += "\n" + rest;
                    return text;
                }
            }
            Controls.Label {
                Layout.fillWidth: true
                visible: lightingPage.selectedFirst >= 0
                wrapMode: Text.Wrap
                text: qsTr("Not placed: this channel takes the colors of the whole wallpaper.")
            }
            Flow {
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing
                Controls.Button {
                    visible: lightingPage.selectedFirst >= 0 && lightingPage.selectedZoneInfo !== null
                    text: qsTr("Place")
                    icon.name: "list-add"
                    highlighted: true
                    enabled: ledSync.placements.length < ledSync.maxPlacements
                    Accessible.name: qsTr("Place the selected channel on the canvas")
                    onClicked: lightingPage.place(lightingPage.selectedDevice, lightingPage.selectedZone)
                }
                Controls.Button {
                    visible: lightingPage.canSplit(lightingPage.selectedZoneInfo)
                    text: lightingPage.selectedSplit ? qsTr("Edit Strips…") : qsTr("Split Into Strips…")
                    icon.name: "view-split-left-right"
                    Accessible.description: qsTr("Each strip is placed on its own.")
                    onClicked: splitDialog.openFor(lightingPage.selectedDevice, lightingPage.selectedZone)
                }
                Controls.Button {
                    visible: lightingPage.selectedSplit && lightingPage.selectedFirst < 0
                    text: qsTr("Merge Into One")
                    icon.name: "merge"
                    Accessible.description: qsTr("The channel becomes one placement again, where its first strip is.")
                    onClicked: lightingPage.mergeSelected()
                }
                Controls.Button {
                    text: qsTr("Rename Channel…")
                    icon.name: "edit-rename"
                    onClicked: renameDialog.openFor(lightingPage.selectedDevice, lightingPage.selectedZone)
                }
                Controls.Button {
                    text: qsTr("Identify")
                    icon.name: "flashlight-on"
                    enabled: lightingPage.identifyEnabled
                    Accessible.name: lightingPage.identifyName
                    Accessible.description: lightingPage.identifyDescription
                    Controls.ToolTip.visible: hovered || visualFocus
                    Controls.ToolTip.text: lightingPage.identifyDescription
                    onClicked: lightingPage.identifySelected()
                }
            }
            Loader {
                Layout.fillWidth: true
                sourceComponent: identifyNoteComponent
            }
        }
    }

    // Identify (both panels): flashes the selected strip, or the channel.
    readonly property bool identifyEnabled: ledSync.state === "active" && selectedZoneInfo !== null
        && selectedDeviceSynced
    readonly property string identifyName: selectedPlaced && placementRange(selectedPlacement) !== ""
        ? qsTr("Identify the selected strip") : qsTr("Identify the selected channel")
    // Why it is disabled ("" = it is not): shown under the buttons.
    readonly property string identifyProblem: identifyEnabled ? ""
        : selectedZoneInfo === null
        ? qsTr("Identify is not available: OpenRGB does not list this channel right now.")
        : !selectedDeviceSynced
        ? qsTr("Identify is not available: this device is not synced. Turn it on in Settings.")
        : qsTr("Identify is available while LED sync is connected to OpenRGB and not paused.")
    readonly property string identifyDescription: identifyProblem !== "" ? identifyProblem
        : qsTr("Flashes these LEDs for about two seconds so you can see which ones they are.")
    Component {
        id: identifyNoteComponent

        ColumnLayout {
            spacing: 0
            SmallLabel {
                objectName: "identifyNote"
                Layout.fillWidth: true
                visible: text !== ""
                text: identifyTimer.running ? qsTr("Flashing the LEDs…") : lightingPage.identifyProblem
                Accessible.role: identifyTimer.running ? Accessible.AlertMessage : Accessible.StaticText
            }
            Kirigami.LinkButton {
                visible: !lightingPage.selectedDeviceSynced
                text: qsTr("Open Settings")
                onClicked: lightingPage.openSettingsRequested()
            }
            SmallLabel {
                Layout.fillWidth: true
                visible: !lightingPage.selectedPlaced && ledSync.placements.length >= ledSync.maxPlacements
                text: qsTr("The canvas is full. Remove a placement to place another.")
            }
        }
    }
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

    // One channel of the list: its row, its nested properties, its strips.
    Component {
        id: channelRowComponent

        ColumnLayout {
            id: zoneColumn
            required property string modelData // "device/zone"
            readonly property string deviceId: modelData.split("/")[0]
            readonly property int zoneIndex: parseInt(modelData.split("/")[1])
            readonly property var info: lightingPage.zoneInfo(deviceId, zoneIndex)
            readonly property string openRgbName: lightingPage.openRgbZoneName(deviceId, zoneIndex)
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
            // The user's channel name, else OpenRGB's.
            readonly property string title: lightingPage.channelTitle(deviceId, zoneIndex)
            readonly property bool stale: lightingPage.fresh() && whole !== undefined
                && ledSync.isPlacementStale(deviceId, zoneIndex, 0)
            readonly property string stateText: split ? qsTr("%n strip(s)", "", parts.length)
                : stale ? qsTr("Ignored by LED sync")
                : placed ? qsTr("Placed") : qsTr("Not placed")
            readonly property bool rowSelected: lightingPage.isSelected(deviceId, zoneIndex, split ? -1 : 0)
            readonly property bool expanded: rowSelected && lightingPage.selectionExpanded
            Layout.fillWidth: true
            spacing: 0

            Connections {
                target: lightingPage
                function onRevealSerialChanged() {
                    if (!zoneColumn.rowSelected)
                        return;
                    if (lightingPage.focusSelectedRow)
                        zoneDelegate.forceActiveFocus(Qt.TabFocusReason);
                    lightingPage.reveal(zoneColumn);
                }
            }

            Controls.ItemDelegate {
                id: zoneDelegate
                // An ItemDelegate is no Tab stop by itself.
                focusPolicy: Qt.StrongFocus
                objectName: "zoneRow/" + zoneColumn.deviceId + "/" + zoneColumn.zoneIndex
                Layout.fillWidth: true
                highlighted: zoneColumn.rowSelected
                text: zoneColumn.title
                Accessible.name: zoneColumn.title === zoneColumn.openRgbName
                    ? qsTr("%1, %2").arg(zoneColumn.title).arg(zoneColumn.stateText)
                    : qsTr("%1 (%2), %3").arg(zoneColumn.title).arg(zoneColumn.openRgbName).arg(zoneColumn.stateText)
                Accessible.description: lightingPage.kindText(zoneColumn.info)
                Accessible.selectable: true
                Accessible.selected: zoneColumn.rowSelected
                onClicked: lightingPage.selectZone(zoneColumn.deviceId, zoneColumn.zoneIndex)

                contentItem: RowLayout {
                    spacing: Kirigami.Units.smallSpacing
                    Kirigami.Icon {
                        // Placed state is also in the text below.
                        source: zoneColumn.split ? "view-split-left-right"
                            : zoneColumn.stale ? "emblem-warning"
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
                        // The state first: the end is what gets elided.
                        SmallLabel {
                            objectName: "zoneSubtitle"
                            Layout.fillWidth: true
                            text: zoneColumn.title !== zoneColumn.openRgbName
                                ? qsTr("%1 · %2 · %3").arg(zoneColumn.stateText)
                                    .arg(lightingPage.kindText(zoneColumn.info)).arg(zoneColumn.openRgbName)
                                : qsTr("%1 · %2").arg(zoneColumn.stateText)
                                    .arg(lightingPage.kindText(zoneColumn.info))
                            wrapMode: Text.NoWrap
                            elide: Text.ElideRight
                            color: zoneDelegate.highlighted ? Kirigami.Theme.highlightedTextColor : Kirigami.Theme.textColor
                        }
                    }
                    IconToolButton {
                        objectName: "renameButton"
                        icon.name: "edit-rename"
                        text: qsTr("Rename channel %1").arg(zoneColumn.title)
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
                Layout.leftMargin: lightingPage.listIndent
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
                        : clamped ? qsTr("Placed, shortened to the channel")
                        : qsTr("Placed")
                    readonly property string title: partColumn.part.device !== undefined ? lightingPage.partTitle(partColumn.part) : ""
                    readonly property bool rowSelected: lightingPage.isSelected(zoneColumn.deviceId, zoneColumn.zoneIndex, firstLed)
                    readonly property bool expanded: rowSelected && lightingPage.selectionExpanded
                    Layout.fillWidth: true
                    spacing: 0

                    Connections {
                        target: lightingPage
                        function onRevealSerialChanged() {
                            if (!partColumn.rowSelected)
                                return;
                            if (lightingPage.focusSelectedRow)
                                partDelegate.forceActiveFocus(Qt.TabFocusReason);
                            lightingPage.reveal(partColumn);
                        }
                    }

                    Controls.ItemDelegate {
                        id: partDelegate
                        focusPolicy: Qt.StrongFocus
                        objectName: "stripRow/" + zoneColumn.deviceId + "/"
                            + zoneColumn.zoneIndex + "/" + partColumn.firstLed
                        Layout.fillWidth: true
                        Layout.leftMargin: lightingPage.listIndent
                        highlighted: partColumn.rowSelected
                        text: partColumn.title
                        Accessible.name: qsTr("%1, %2, %3").arg(text).arg(partColumn.range).arg(partColumn.stateText)
                        Accessible.selectable: true
                        Accessible.selected: partColumn.rowSelected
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
                                SmallLabel {
                                    Layout.fillWidth: true
                                    text: qsTr("%1 · %2").arg(partColumn.stateText).arg(partColumn.range)
                                    wrapMode: Text.NoWrap
                                    elide: Text.ElideRight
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
                        Layout.leftMargin: lightingPage.listIndent * 2
                        active: partColumn.expanded
                        visible: active
                        sourceComponent: stripPanelComponent
                    }
                }
            }

            SmallLabel {
                Layout.fillWidth: true
                Layout.leftMargin: lightingPage.listIndent * 2
                // The open panel of the channel says it too.
                visible: text !== "" && !zoneColumn.expanded
                text: lightingPage.uncoveredText(zoneColumn.uncovered)
            }
        }
    }

    // ---- Content -------------------------------------------------------------
    Kirigami.PlaceholderMessage {
        id: placeholderMessage
        objectName: "placeholderMessage"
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
                     : p.action === "retry" ? qsTr("Try Again") : qsTr("Check Again");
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
            Layout.minimumHeight: Kirigami.Units.gridUnit * 8
            spacing: Kirigami.Units.smallSpacing

            Controls.Label {
                Layout.fillWidth: true
                visible: ledSync.placements.length === 0
                wrapMode: Text.Wrap
                text: qsTr("Place each channel where it sits next to your screen: it then takes the colors of that part of the wallpaper. Channels you do not place take the colors of the whole wallpaper.")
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

            // The worker's own verdict on the canvas (led.status canvas):
            // one message for both of its problems.
            Kirigami.InlineMessage {
                objectName: "workerWarning"
                Layout.fillWidth: true
                type: Kirigami.MessageType.Warning
                visible: ledSync.canvasLoadError !== "" || lightingPage.unmatchedPlacements > 0
                text: {
                    const problems = [];
                    if (ledSync.canvasLoadError !== "")
                        problems.push(qsTr("LED sync could not load the latest lighting layout and keeps using the previous one: %1")
                            .arg(ledSync.canvasLoadError));
                    if (lightingPage.unmatchedPlacements > 0)
                        problems.push(qsTr("Ignored by LED sync: %n placement(s) made for a channel that OpenRGB now lists differently. Select a marked placement to re-link or move it.", "",
                            lightingPage.unmatchedPlacements));
                    return problems.join("\n");
                }
            }

            Item {
                id: canvasContainer
                Layout.fillWidth: true
                Layout.fillHeight: true
                // Room for the focus ring around the frame.
                readonly property real ringSpace: 4

                FocusScope {
                    id: canvasArea
                    objectName: "canvasArea"

                    readonly property real fitWidth: Math.max(1, Math.min(
                        canvasContainer.width - 2 * canvasContainer.ringSpace,
                        (canvasContainer.height - 2 * canvasContainer.ringSpace) * lightingPage.frameAspect))
                    width: fitWidth
                    height: fitWidth / lightingPage.frameAspect
                    anchors.centerIn: parent
                    activeFocusOnTab: true

                    Accessible.role: Accessible.Pane
                    Accessible.name: qsTr("Wallpaper frame")
                    Accessible.description: qsTr("Tab and Shift+Tab select the next and previous placement. Arrow keys move it, Shift and arrow keys resize it, Delete removes it, Escape clears the selection.")

                    // Tab / Shift+Tab walk through the placements and leave
                    // the canvas at the ends; Page Down / Page Up walk
                    // without leaving; Escape clears the selection.
                    // Arrow keys move the selected placement by 1 % of the
                    // frame, Shift+arrows resize it.
                    Keys.onPressed: function(event) {
                        switch (event.key) {
                        case Qt.Key_Tab:
                        case Qt.Key_Backtab:
                            if (event.modifiers & (Qt.ControlModifier | Qt.AltModifier))
                                return;
                            event.accepted = lightingPage.selectNextPlacement(
                                event.key === Qt.Key_Tab && !(event.modifiers & Qt.ShiftModifier));
                            return;
                        case Qt.Key_PageDown:
                        case Qt.Key_PageUp:
                            lightingPage.selectNextPlacement(event.key === Qt.Key_PageDown);
                            event.accepted = true;
                            return;
                        case Qt.Key_Escape:
                            if (lightingPage.selectedDevice === "")
                                return;
                            lightingPage.clearSelection();
                            event.accepted = true;
                            return;
                        }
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
                        border.width: 1
                        border.color: Qt.alpha(Kirigami.Theme.textColor, 0.3)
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

                    // The focus ring: around the frame, over everything in
                    // it, so no wallpaper can hide it.
                    Rectangle {
                        objectName: "canvasFocusRing"
                        anchors.fill: parent
                        anchors.margins: -3
                        z: 10
                        visible: canvasArea.activeFocus
                        color: "transparent"
                        border.width: 2
                        border.color: lightingPage.focusRingColor
                    }

                    // Clicking empty canvas clears the selection.
                    MouseArea {
                        anchors.fill: parent
                        onClicked: {
                            canvasArea.forceActiveFocus();
                            lightingPage.clearSelection();
                        }
                    }

                    // Keyed on "device/zone/first": a geometry change
                    // updates the existing delegates instead of rebuilding
                    // them, so a save answer never cancels a drag.
                    Repeater {
                        id: placementRepeater
                        model: ledSync.placementKeys
                        onItemRemoved: Qt.callLater(lightingPage.layoutLabels)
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
                            accentColor: lightingPage.accentColor
                            connected: lightingPage.deviceInfo(device) !== null
                            stale: lightingPage.fresh() && ledSync.isPlacementStale(device, zoneIndex, firstLed)
                            clamped: lightingPage.fresh() && ledSync.isPartClamped(device, zoneIndex, firstLed)
                            selected: device === lightingPage.selectedDevice
                                && zoneIndex === lightingPage.selectedZone
                                && firstLed === lightingPage.selectedFirst
                            // The other strips of a selected channel are outlined.
                            sibling: !selected && device === lightingPage.selectedDevice
                                && zoneIndex === lightingPage.selectedZone
                            onLabelCandidatesChanged: Qt.callLater(lightingPage.layoutLabels)
                            onMarkerRectChanged: Qt.callLater(lightingPage.layoutLabels)
                            onEmphasisedChanged: Qt.callLater(lightingPage.layoutLabels)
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

            RowLayout {
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing

                // The caption, or the keys while the canvas has the focus.
                // As high as the taller one: the canvas does not jump.
                Item {
                    Layout.fillWidth: true
                    implicitHeight: Math.max(backgroundCaption.implicitHeight, keyHint.implicitHeight)
                    readonly property bool showsKeys: canvasArea.activeFocus && ledSync.placements.length > 0
                    SmallLabel {
                        id: backgroundCaption
                        width: parent.width
                        visible: !parent.showsKeys
                        text: lightingPage.backgroundUrl.toString() === ""
                            ? qsTr("Frame shown as a grid: apply a wallpaper to see it here.")
                            : qsTr("Background: the wallpaper applied most recently.")
                    }
                    SmallLabel {
                        id: keyHint
                        objectName: "keyHint"
                        width: parent.width
                        visible: parent.showsKeys
                        text: qsTr("Tab: next · Arrows: move · Shift+Arrows: resize · Delete: remove · Esc: deselect")
                    }
                }
                Controls.BusyIndicator {
                    // Always in the layout: a save does not move the text.
                    opacity: ledSync.canvasBusy ? 1 : 0
                    running: ledSync.canvasBusy
                    Layout.preferredWidth: Kirigami.Units.iconSizes.small
                    Layout.preferredHeight: Kirigami.Units.iconSizes.small
                    Accessible.name: qsTr("Saving the lighting layout")
                    Accessible.ignored: !ledSync.canvasBusy
                }
            }
        }

        // ---- Side panel: devices → channels → strips ----------------------
        // The selected row carries its properties nested under it (one
        // place to edit), with a toggle to collapse them.
        ColumnLayout {
            Layout.fillHeight: true
            Layout.fillWidth: !lightingPage.wide
            readonly property real wideWidth: Math.min(Kirigami.Units.gridUnit * 22, lightingPage.width * 0.45)
            Layout.preferredWidth: lightingPage.wide ? wideWidth : -1
            Layout.maximumWidth: lightingPage.wide ? wideWidth : Number.POSITIVE_INFINITY
            Layout.maximumHeight: lightingPage.wide ? Number.POSITIVE_INFINITY : lightingPage.height * 0.5
            spacing: Kirigami.Units.smallSpacing

            Controls.ScrollView {
                id: listScroll
                Layout.fillWidth: true
                Layout.fillHeight: true
                Layout.minimumHeight: Kirigami.Units.gridUnit * 5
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
                            // "device/zone" of its channels, joined: strings, so
                            // that the rows are rebuilt only when a channel is
                            // placed or removed, not on every edit.
                            readonly property string placedKeys: channelKeys(true)
                            readonly property string unplacedKeys: channelKeys(false)
                            readonly property int unplacedCount: unplacedKeys === "" ? 0 : unplacedKeys.split(",").length
                            readonly property bool grouped: unplacedCount > 3
                            readonly property bool groupOpen: lightingPage.groupOpen(modelData.id)
                            function channelKeys(placed) {
                                if (!lightingPage.fresh())
                                    return "";
                                const zones = modelData.zones.filter(
                                    zone => (ledSync.zoneParts(modelData.id, zone.index).length > 0) === placed);
                                // Not placed: those without LEDs last. (The
                                // engine's sort is not stable: ties by index.)
                                if (!placed)
                                    zones.sort((a, b) => (a.leds === 0) - (b.leds === 0) || a.index - b.index);
                                return zones.map(zone => modelData.id + "/" + zone.index).join(",");
                            }
                            Layout.fillWidth: true
                            spacing: 0

                            Kirigami.ListSectionHeader {
                                Layout.fillWidth: true
                                text: deviceDelegate.modelData.name
                            }
                            SmallLabel {
                                Layout.fillWidth: true
                                Layout.leftMargin: lightingPage.listIndent
                                visible: !deviceDelegate.synced
                                text: qsTr("Not synced: LED sync leaves this device alone. Turn it on in Settings.")
                            }
                            SmallLabel {
                                Layout.fillWidth: true
                                Layout.leftMargin: lightingPage.listIndent
                                visible: deviceDelegate.modelData.zones.length === 0
                                text: qsTr("OpenRGB lists no channels for this device.")
                            }

                            Repeater {
                                model: deviceDelegate.placedKeys === "" ? [] : deviceDelegate.placedKeys.split(",")
                                delegate: channelRowComponent
                            }

                            // Many channels that are not placed (an ARGB hub's
                            // empty connectors) do not bury the placed ones.
                            Controls.ItemDelegate {
                                id: groupToggle
                                focusPolicy: Qt.StrongFocus
                                objectName: "unplacedGroup/" + deviceDelegate.modelData.id
                                Layout.fillWidth: true
                                visible: deviceDelegate.grouped
                                icon.name: deviceDelegate.groupOpen ? "arrow-down" : (mirrored ? "arrow-left" : "arrow-right")
                                icon.width: Kirigami.Units.iconSizes.small
                                icon.height: Kirigami.Units.iconSizes.small
                                text: qsTr("Not placed (%1)").arg(deviceDelegate.unplacedCount)
                                Accessible.description: deviceDelegate.modelData.name
                                Accessible.expandable: true
                                Accessible.expanded: deviceDelegate.groupOpen
                                onClicked: lightingPage.setGroupOpen(deviceDelegate.modelData.id, !deviceDelegate.groupOpen)
                            }
                            Repeater {
                                model: deviceDelegate.unplacedKeys === ""
                                    || (deviceDelegate.grouped && !deviceDelegate.groupOpen)
                                    ? [] : deviceDelegate.unplacedKeys.split(",")
                                delegate: channelRowComponent
                            }
                        }
                    }
                }
            }

            SmallLabel {
                Layout.fillWidth: true
                visible: lightingPage.unlistedPlacements > 0
                text: qsTr("Kept for devices that are not connected right now: %n placement(s)", "", lightingPage.unlistedPlacements)
            }
        }
    }
}
