// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import org.kde.kirigami as Kirigami

// One placed channel on the Lighting canvas: drawn as its LEDs (a row of dots
// for a line, a ring for a fan, a key grid for a matrix, a block for a
// single LED), draggable, resizable from the bottom-right handle, clamped to
// the frame. The geometry is committed on release only; the page turns it
// into a debounced led.canvas.set.
//
// A line follows the worker's mapping (mapping.rs `line_spots`): the
// rotation picks the axis (0°/180° horizontal, 90°/270° vertical, whatever
// the rectangle's aspect ratio) and the end of the first LED (left / top /
// right / bottom for 0 / 90 / 180 / 270°); reverse flips the order. A ring
// starts at the top / right / bottom / left and runs clockwise (reverse:
// counter-clockwise). The first LED is drawn larger in the positive colour,
// the second tinted, and a ring carries an arrow from the first LED in its
// running direction, so "starts at the top, goes clockwise" reads at a
// glance. A part (strip) of a channel draws only its own LEDs.
//
// Everything is drawn over arbitrary artwork: LEDs and outlines carry a 1 px
// halo in the background colour, and their own colour is one that stands out
// from that halo in any colour scheme (accentColor).
Item {
    id: item

    // The model's current placement. Its rotation, order and layout are
    // drawn as they change, always. Only the rectangle is held while a move
    // or resize is in progress: a refresh (a save answer, another edit) then
    // reaches the geometry on release, so it never disturbs the drag.
    required property var livePlacement
    property var placement: ({})
    Component.onCompleted: placement = livePlacement
    onLivePlacementChanged: if (!dragging) placement = livePlacement
    onDraggingChanged: if (!dragging) placement = livePlacement
    // Drawing state, straight from the model (never held).
    readonly property int ledRotation: livePlacement.rotation || 0
    readonly property bool ledReverse: livePlacement.reverse === true
    required property real frameWidth
    required property real frameHeight
    // "single" | "line" | "ring" | "matrix"
    required property string shape
    // The listed zone ({kind, leds, matrixWidth, matrixHeight, ...}) or null
    // for a device that is not connected right now.
    required property var zone
    required property string label
    required property bool connected
    // LEDs and outlines: a colour that stands out from the background colour
    // (the halo) in any scheme.
    required property color accentColor
    required property bool selected
    // The LEDs this placement drives (ledSync.partLedCount: the part's n;
    // 0 when it starts beyond the zone; -1 when the zone is not listed).
    property int partLeds: -1
    // "First LED at the top, then clockwise." (accessible description).
    property string direction: ""
    // Another strip of the selected channel.
    property bool sibling: false
    // The stored zone name no longer matches the listed zone, or the part
    // starts beyond its LEDs: the worker ignores this placement
    // (ledSync.isPlacementStale).
    property bool stale: false
    // The part reaches past the end of the zone (the worker clamps it).
    property bool clamped: false
    // Where the label goes: an index into labelCandidates, set by the page,
    // which keeps labels from overlapping each other. -1 hides it.
    property int labelSlot: -1
    // The label is always shown, in full, on top.
    readonly property bool emphasised: selected || hovered
    readonly property bool hovered: moveArea.containsMouse

    signal selectRequested()
    signal geometryCommitted(real x, real y, real w, real h)

    readonly property real minPixels: Math.max(4, 0.01 * Math.min(frameWidth, frameHeight))
    // Pending drag/resize offsets in pixels.
    property real dragDx: 0
    property real dragDy: 0
    property real dragDw: 0
    property real dragDh: 0

    // `placement` may briefly be {} while the model drops this key.
    readonly property real px: placement.x || 0
    readonly property real py: placement.y || 0
    readonly property real baseW: (placement.w || 0) * frameWidth
    readonly property real baseH: (placement.h || 0) * frameHeight
    // True while a move or resize is in progress (the page keeps model
    // refreshes from disturbing it).
    readonly property bool dragging: moveArea.pressed || resizeArea.pressed
    width: Math.max(minPixels, Math.min(frameWidth - px * frameWidth, baseW + dragDw))
    height: Math.max(minPixels, Math.min(frameHeight - py * frameHeight, baseH + dragDh))
    x: Math.max(0, Math.min(frameWidth - width, px * frameWidth + dragDx))
    y: Math.max(0, Math.min(frameHeight - height, py * frameHeight + dragDy))
    z: selected ? 2 : 1

    readonly property int ledCount: partLeds > 0 ? partLeds
        : partLeds === 0 ? 1
        : zone !== null ? Math.max(1, zone.leds) : 8
    readonly property bool firstAtEnd: (ledRotation === 180 || ledRotation === 270) !== ledReverse
    // A line's axis comes from the rotation, as in the worker.
    readonly property bool lineHorizontal: ledRotation !== 90 && ledRotation !== 270
    // The second LED: between the first LED's colour and the others', so
    // the running direction shows on a line and a ring alike.
    readonly property color secondColor: Qt.tint(accentColor, Qt.alpha(Kirigami.Theme.positiveTextColor, 0.5))

    // The label plus what is unusual about the placement, if anything.
    readonly property string fullLabel: !connected ? qsTr("%1 (not connected)").arg(label)
        : stale ? qsTr("%1 (no longer matches its channel; ignored)").arg(label)
        : clamped ? qsTr("%1 (reaches past the end of the channel; shortened)").arg(label) : label

    Accessible.role: Accessible.Button
    Accessible.name: fullLabel
    Accessible.selectable: true
    Accessible.selected: selected
    Accessible.onPressAction: selectRequested()
    Accessible.description: qsTr("At %1 %, %2 % of the frame, %3 % wide and %4 % high. %5")
        .arg(Math.round(px * 100)).arg(Math.round(py * 100))
        .arg(Math.round((placement.w || 0) * 100)).arg(Math.round((placement.h || 0) * 100))
        .arg(direction)

    function commit() {
        const changed = dragDx !== 0 || dragDy !== 0 || dragDw !== 0 || dragDh !== 0;
        if (changed && frameWidth > 0 && frameHeight > 0)
            geometryCommitted(x / frameWidth, y / frameHeight, width / frameWidth, height / frameHeight);
        dragDx = 0; dragDy = 0; dragDw = 0; dragDh = 0;
    }

    // Outline halo: 1 px on both sides of the outline.
    Rectangle {
        anchors.fill: parent
        anchors.margins: -1
        color: Qt.alpha(Kirigami.Theme.backgroundColor, 0.35)
        border.width: outline.border.width + 2
        border.color: Kirigami.Theme.backgroundColor
        radius: outline.radius > 0 ? outline.radius + 1 : 0
    }
    Rectangle {
        id: outline
        anchors.fill: parent
        color: Qt.alpha(Kirigami.Theme.highlightColor, item.selected ? 0.3 : 0.15)
        border.width: item.selected ? 3 : item.stale || item.sibling ? 2 : 1
        border.color: item.stale ? Kirigami.Theme.negativeTextColor
            : item.selected || item.sibling ? item.accentColor : Kirigami.Theme.textColor
        radius: item.shape === "ring" ? Math.min(width, height) / 2 : 2
    }

    // Behind an LED (a child with a negative z), 1 px larger all round.
    component Halo: Rectangle {
        anchors.fill: parent
        anchors.margins: -1
        z: -1
        color: Kirigami.Theme.backgroundColor
    }

    // ---- LED drawing ----------------------------------------------------
    Item {
        id: leds
        anchors.fill: parent
        anchors.margins: Math.min(4, Math.min(item.width, item.height) / 6)
        // A device that is not connected: its LEDs are dimmed, the label
        // and icon stay readable.
        opacity: item.connected ? 1 : 0.5
        readonly property real dot: Math.max(2, Math.min(Kirigami.Units.gridUnit / 2,
            item.shape === "line"
                ? Math.min((item.lineHorizontal ? width : height) / Math.max(1, lineRepeater.count) * 0.7,
                           item.lineHorizontal ? height : width)
                : Math.min(width, height) / 6))

        Rectangle {
            visible: item.shape === "single"
            anchors.centerIn: parent
            width: parent.width * 0.7
            height: parent.height * 0.7
            radius: 2
            // Artwork stays visible through a large block.
            color: Qt.alpha(item.accentColor, 0.6)
            border.width: 2
            border.color: item.accentColor
        }

        // Line: dots along the rotation's axis.
        Repeater {
            id: lineRepeater
            model: item.shape === "line" ? Math.min(item.ledCount, 48) : 0
            delegate: Rectangle {
                required property int index
                readonly property bool horizontal: item.lineHorizontal
                readonly property real t: lineRepeater.count <= 1 ? 0.5 : index / (lineRepeater.count - 1)
                readonly property bool first: item.firstAtEnd ? index === lineRepeater.count - 1 : index === 0
                readonly property bool second: lineRepeater.count > 2
                    && (item.firstAtEnd ? index === lineRepeater.count - 2 : index === 1)
                objectName: first ? "firstLed" : ""
                width: first ? leds.dot * 1.6 : leds.dot
                height: width
                radius: width / 2
                color: first ? Kirigami.Theme.positiveTextColor
                    : second ? item.secondColor : item.accentColor
                Halo { radius: width / 2 }
                x: horizontal ? t * (leds.width - leds.dot) + (leds.dot - width) / 2 : (leds.width - width) / 2
                y: horizontal ? (leds.height - height) / 2 : t * (leds.height - leds.dot) + (leds.dot - height) / 2
            }
        }

        // Ring: dots on the inscribed ellipse, starting at the top and
        // turned by the rotation; reverse runs counter-clockwise.
        Repeater {
            id: ringRepeater
            model: item.shape === "ring" ? Math.min(item.ledCount, 48) : 0
            delegate: Rectangle {
                required property int index
                readonly property real angle: (item.ledRotation - 90
                    + (item.ledReverse ? -1 : 1) * index * 360 / ringRepeater.count) * Math.PI / 180
                readonly property bool first: index === 0
                objectName: first ? "firstLed" : ""
                width: first ? leds.dot * 1.6 : leds.dot
                height: width
                radius: width / 2
                color: first ? Kirigami.Theme.positiveTextColor
                    : index === 1 ? item.secondColor : item.accentColor
                Halo { radius: width / 2 }
                x: leds.width / 2 + Math.cos(angle) * (leds.width - leds.dot) / 2 - width / 2
                y: leds.height / 2 + Math.sin(angle) * (leds.height - leds.dot) / 2 - height / 2
            }
        }

        // Ring direction: an arrow just inside the ring, from the first LED
        // towards the second (clockwise unless reversed).
        Canvas {
            id: ringArrow
            anchors.fill: parent
            visible: item.shape === "ring" && ringRepeater.count > 1
            readonly property real startAngle: (item.ledRotation - 90) * Math.PI / 180
            readonly property real sweep: (item.ledReverse ? -1 : 1)
                * Math.min(Math.PI / 2, Math.max(Math.PI / 6, 2 * Math.PI / Math.max(1, ringRepeater.count) * 2))
            readonly property color strokeColor: Kirigami.Theme.positiveTextColor
            readonly property color haloColor: Kirigami.Theme.backgroundColor
            readonly property var paintKey: [width, height, startAngle, sweep, leds.dot, visible, strokeColor, haloColor]
            onPaintKeyChanged: requestPaint()
            Accessible.ignored: true
            onPaint: {
                const ctx = getContext("2d");
                ctx.reset();
                if (!visible)
                    return;
                const cx = width / 2;
                const cy = height / 2;
                const rx = Math.max(1, (width - leds.dot) / 2 - leds.dot * 1.4);
                const ry = Math.max(1, (height - leds.dot) / 2 - leds.dot * 1.4);
                const point = t => [cx + Math.cos(t) * rx, cy + Math.sin(t) * ry];
                const thickness = Math.max(1.5, leds.dot / 3);
                ctx.strokeStyle = haloColor;
                ctx.fillStyle = strokeColor;
                ctx.lineWidth = thickness + 2;
                ctx.lineCap = "round";
                ctx.lineJoin = "round";
                ctx.beginPath();
                const steps = 16;
                for (let i = 0; i <= steps; ++i) {
                    const [x, y] = point(startAngle + sweep * i / steps);
                    if (i === 0)
                        ctx.moveTo(x, y);
                    else
                        ctx.lineTo(x, y);
                }
                ctx.stroke();
                ctx.strokeStyle = strokeColor;
                ctx.lineWidth = thickness;
                ctx.stroke();
                // Arrowhead along the tangent at the end.
                const end = startAngle + sweep;
                const [tx, ty] = point(end);
                const dir = sweep >= 0 ? 1 : -1;
                let dx = -Math.sin(end) * rx * dir;
                let dy = Math.cos(end) * ry * dir;
                const length = Math.hypot(dx, dy) || 1;
                dx /= length;
                dy /= length;
                const head = Math.max(4, leds.dot * 1.2);
                ctx.beginPath();
                ctx.moveTo(tx + dx * head * 0.6, ty + dy * head * 0.6);
                ctx.lineTo(tx - dx * head * 0.6 - dy * head * 0.6, ty - dy * head * 0.6 + dx * head * 0.6);
                ctx.lineTo(tx - dx * head * 0.6 + dy * head * 0.6, ty - dy * head * 0.6 - dx * head * 0.6);
                ctx.closePath();
                ctx.strokeStyle = haloColor;
                ctx.lineWidth = 2;
                ctx.stroke();
                ctx.fill();
            }
        }

        Rectangle {
            visible: matrixGrid.visible
            anchors.fill: matrixGrid
            anchors.margins: -1
            color: Qt.alpha(Kirigami.Theme.backgroundColor, 0.6)
        }
        // Matrix: the key grid, columns and rows swapped at 90°/270°.
        Grid {
            id: matrixGrid
            visible: item.shape === "matrix"
            anchors.centerIn: parent
            readonly property bool turned: item.ledRotation === 90 || item.ledRotation === 270
            readonly property int baseColumns: item.zone !== null && item.zone.matrixWidth > 0
                ? item.zone.matrixWidth : Math.max(1, Math.ceil(Math.sqrt(item.ledCount)))
            readonly property int baseRows: item.zone !== null && item.zone.matrixHeight > 0
                ? item.zone.matrixHeight : Math.max(1, Math.ceil(item.ledCount / baseColumns))
            columns: Math.min(32, turned ? baseRows : baseColumns)
            rows: Math.min(16, turned ? baseColumns : baseRows)
            spacing: 1
            readonly property real cell: Math.max(1, Math.min((leds.width - (columns - 1)) / columns,
                                                              (leds.height - (rows - 1)) / rows))
            Repeater {
                model: item.shape === "matrix" ? matrixGrid.columns * matrixGrid.rows : 0
                delegate: Rectangle {
                    width: matrixGrid.cell
                    height: matrixGrid.cell
                    radius: 1
                    color: Qt.alpha(item.accentColor, 0.75)
                }
            }
        }
    }

    // Rectangles the label may take, best first, in canvas coordinates: in
    // the middle of a ring (clear of its first-LED marker), in the top-left
    // corner of a roomy rectangle, else beside the item (above/below a wide
    // one, right/left of a tall one) so it never hides the first LED. The
    // page picks one (labelSlot).
    readonly property var labelCandidates: {
        const unit = Kirigami.Units.gridUnit;
        const h = nameLabel.implicitHeight;
        const full = Math.min(nameLabel.implicitWidth, frameWidth);
        const clampX = (left, w) => Math.max(0, Math.min(frameWidth - w, left));
        const out = [];
        const add = (left, top, w) => {
            if (left >= 0 && top >= 0 && left + w <= frameWidth + 0.5 && top + h <= frameHeight + 0.5)
                out.push(Qt.rect(left, top, w, h));
        };
        const thickness = lineHorizontal ? height : width;
        if (shape === "ring") {
            if (height >= unit * 2 && width >= unit * 3) {
                const w = emphasised ? full : Math.min(full, width * 0.6);
                add(clampX(x + (width - w) / 2, w), y + (height - h) / 2, w);
            }
        } else if (width >= unit * 3 && height >= h + 4 && (shape !== "line" || thickness >= unit * 2.5)) {
            const w = emphasised ? full : Math.min(full, width - 4);
            add(clampX(x + 2, w), y + 2, w);
        }
        const outside = emphasised ? full : Math.min(full, unit * 9);
        const above = () => add(clampX(x, outside), y - h - 2, outside);
        const below = () => add(clampX(x, outside), y + height + 2, outside);
        const right = () => add(x + width + 2, clampY(y + 2, h), outside);
        const left = () => add(x - outside - 2, clampY(y + 2, h), outside);
        const sides = width >= height ? [above, below, right, left] : [right, left, above, below];
        for (const side of sides)
            side();
        // An item that fills the frame: over its corner.
        if (out.length === 0)
            out.push(Qt.rect(clampX(x + 2, outside), clampY(y + 2, h), outside, h));
        return out;
    }
    // Around the first-LED marker, in canvas coordinates: other items'
    // labels keep clear of it where they can.
    readonly property rect markerRect: {
        const size = leds.dot * 1.6 + 4;
        let cx = 0.5, cy = 0.5;
        if (shape === "line") {
            const t = firstAtEnd ? 1 : 0;
            cx = lineHorizontal ? t : 0.5;
            cy = lineHorizontal ? 0.5 : t;
        } else if (shape === "ring") {
            const angle = (ledRotation - 90) * Math.PI / 180;
            cx = 0.5 + Math.cos(angle) / 2;
            cy = 0.5 + Math.sin(angle) / 2;
        } else {
            return Qt.rect(0, 0, 0, 0);
        }
        return Qt.rect(x + leds.x + cx * (leds.width - leds.dot) + leds.dot / 2 - size / 2,
                       y + leds.y + cy * (leds.height - leds.dot) + leds.dot / 2 - size / 2, size, size);
    }
    function clampY(top: real, h: real): real {
        return Math.max(0, Math.min(frameHeight - h, top));
    }

    // The label lives beside the items on the canvas, not inside this one:
    // no other item's rectangle covers it.
    Controls.Label {
        id: nameLabel
        objectName: "placementLabel"
        parent: item.parent
        readonly property rect place: item.labelSlot >= 0 && item.labelSlot < item.labelCandidates.length
            ? item.labelCandidates[item.labelSlot] : Qt.rect(0, 0, 0, 0)
        visible: item.visible && item.labelSlot >= 0
        x: place.x
        y: place.y
        width: place.width
        z: item.selected ? 5 : item.hovered ? 4 : 3
        leftPadding: 3
        rightPadding: 3
        text: item.emphasised ? item.fullLabel : item.label
        textFormat: Text.PlainText
        elide: Text.ElideRight
        font: Kirigami.Theme.smallFont
        Accessible.ignored: true
        background: Rectangle {
            color: Qt.alpha(Kirigami.Theme.backgroundColor, item.emphasised ? 1 : 0.85)
            border.width: item.emphasised ? 1 : 0
            border.color: item.accentColor
            radius: 2
        }
    }

    // Stale (warning), not connected or clamped (mild hint): also said in
    // text (the hovered or selected label, the accessible name, the
    // selected channel's properties).
    Kirigami.Icon {
        visible: (item.stale || item.clamped || !item.connected) && item.width >= Kirigami.Units.iconSizes.small
            && item.height >= Kirigami.Units.iconSizes.small
        source: !item.connected ? "network-disconnect" : item.stale ? "emblem-warning" : "dialog-information"
        width: Kirigami.Units.iconSizes.small
        height: width
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.margins: 2
        Accessible.ignored: true
    }

    // Pointer targets are at least this large, however small the item.
    readonly property real minTarget: Math.max(24, Kirigami.Units.gridUnit * 1.5)

    // Move. Grown evenly around a tiny item.
    MouseArea {
        id: moveArea
        anchors.fill: parent
        anchors.leftMargin: -Math.max(0, item.minTarget - item.width) / 2
        anchors.rightMargin: anchors.leftMargin
        anchors.topMargin: -Math.max(0, item.minTarget - item.height) / 2
        anchors.bottomMargin: anchors.topMargin
        cursorShape: pressed ? Qt.ClosedHandCursor : Qt.OpenHandCursor
        hoverEnabled: true
        property point start
        onPressed: function(mouse) {
            start = mapToItem(item.parent, mouse.x, mouse.y);
            item.selectRequested();
        }
        onPositionChanged: function(mouse) {
            if (!pressed)
                return;
            const now = mapToItem(item.parent, mouse.x, mouse.y);
            item.dragDx = now.x - start.x;
            item.dragDy = now.y - start.y;
        }
        onReleased: item.commit()
        onCanceled: { item.dragDx = 0; item.dragDy = 0; }
    }

    // Resize from the bottom-right corner: the hit area is centred on the
    // corner and reaches outside the item. Inside it takes at most a third
    // of a small item, so the item itself can still be dragged.
    MouseArea {
        id: resizeArea
        objectName: "resizeHandle"
        visible: item.selected
        width: item.minTarget
        height: item.minTarget
        x: item.width - Math.min(width / 2, item.width / 3)
        y: item.height - Math.min(height / 2, item.height / 3)
        cursorShape: Qt.SizeFDiagCursor
        property point start
        onPressed: function(mouse) {
            start = mapToItem(item.parent, mouse.x, mouse.y);
        }
        onPositionChanged: function(mouse) {
            if (!pressed)
                return;
            const now = mapToItem(item.parent, mouse.x, mouse.y);
            item.dragDw = now.x - start.x;
            item.dragDh = now.y - start.y;
        }
        onReleased: item.commit()
        onCanceled: { item.dragDw = 0; item.dragDh = 0; }

        Rectangle {
            anchors.centerIn: parent
            width: Kirigami.Units.gridUnit * 0.75
            height: width
            color: item.accentColor
            border.color: Kirigami.Theme.backgroundColor
            Accessible.ignored: true
        }
    }
}
