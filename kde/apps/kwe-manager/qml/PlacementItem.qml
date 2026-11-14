// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import org.kde.kirigami as Kirigami

// One placed zone on the Lighting canvas: drawn as its LEDs (a row of dots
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
// glance. A part (strip) of a zone draws only its own LEDs.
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
    required property bool selected
    // The LEDs this placement drives (ledSync.partLedCount: the part's n;
    // 0 when it starts beyond the zone; -1 when the zone is not listed).
    property int partLeds: -1
    // "First LED at the top, then clockwise." (accessible description).
    property string direction: ""
    // Another strip of the selected zone.
    property bool sibling: false
    // The stored zone name no longer matches the listed zone, or the part
    // starts beyond its LEDs: the worker ignores this placement
    // (ledSync.isPlacementStale).
    property bool stale: false
    // The part reaches past the end of the zone (the worker clamps it).
    property bool clamped: false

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
    opacity: connected ? 1 : 0.55

    readonly property int ledCount: partLeds > 0 ? partLeds
        : partLeds === 0 ? 1
        : zone !== null ? Math.max(1, zone.leds) : 8
    readonly property bool firstAtEnd: (ledRotation === 180 || ledRotation === 270) !== ledReverse
    // A line's axis comes from the rotation, as in the worker.
    readonly property bool lineHorizontal: ledRotation !== 90 && ledRotation !== 270
    // The second LED: between the first LED's colour and the others', so
    // the running direction shows on a line and a ring alike.
    readonly property color secondColor: Qt.tint(Kirigami.Theme.highlightColor,
                                                 Qt.alpha(Kirigami.Theme.positiveTextColor, 0.5))

    Accessible.role: Accessible.Button
    Accessible.name: !connected ? qsTr("%1 (not connected)").arg(label)
        : stale ? qsTr("%1 (no longer matches this zone; ignored)").arg(label)
        : clamped ? qsTr("%1 (reaches past the end of the zone; shortened)").arg(label) : label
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

    Rectangle {
        anchors.fill: parent
        color: Qt.alpha(Kirigami.Theme.highlightColor, item.selected ? 0.3 : 0.15)
        border.width: item.selected || item.stale ? 2 : 1
        border.color: item.stale ? Kirigami.Theme.negativeTextColor
            : item.selected ? Kirigami.Theme.highlightColor
            : item.sibling ? Qt.alpha(Kirigami.Theme.highlightColor, 0.8)
            : Qt.alpha(Kirigami.Theme.textColor, 0.6)
        radius: item.shape === "ring" ? Math.min(width, height) / 2 : 2
    }

    // ---- LED drawing ----------------------------------------------------
    Item {
        id: leds
        anchors.fill: parent
        anchors.margins: Math.min(4, Math.min(item.width, item.height) / 6)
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
            color: Kirigami.Theme.highlightColor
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
                    : second ? item.secondColor : Kirigami.Theme.highlightColor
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
                    : index === 1 ? item.secondColor : Kirigami.Theme.highlightColor
                border.width: first ? 1 : 0
                border.color: Kirigami.Theme.backgroundColor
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
            readonly property var paintKey: [width, height, startAngle, sweep, leds.dot, visible, strokeColor]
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
                ctx.strokeStyle = strokeColor;
                ctx.fillStyle = strokeColor;
                ctx.lineWidth = Math.max(1.5, leds.dot / 3);
                ctx.lineCap = "round";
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
                ctx.fill();
            }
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
                    color: Qt.alpha(Kirigami.Theme.highlightColor, 0.8)
                }
            }
        }
    }

    // The label: in the middle of a ring (clear of its first-LED marker),
    // in the top-left corner of a roomy rectangle, and outside a thin
    // strip (above/below a horizontal one, beside a vertical one) so it
    // never hides the first LED.
    Controls.Label {
        id: nameLabel
        readonly property bool centred: item.shape === "ring"
            && item.height >= Kirigami.Units.gridUnit * 2 && item.width >= Kirigami.Units.gridUnit * 3
        readonly property bool inside: centred
            || (item.shape !== "ring" && item.shape !== "line"
                && item.height >= Kirigami.Units.gridUnit * 1.2 && item.width >= Kirigami.Units.gridUnit * 3)
            || (item.shape === "line" && item.width >= Kirigami.Units.gridUnit * 3
                && (item.lineHorizontal ? item.height : item.width) >= Kirigami.Units.gridUnit * 2.5)
        readonly property bool wide: item.width >= item.height
        readonly property real maxOutside: Kirigami.Units.gridUnit * 9
        width: inside ? Math.min(implicitWidth, item.width - (centred ? item.width * 0.4 : 4))
                      : Math.min(implicitWidth, maxOutside)
        x: centred ? (item.width - width) / 2
            : inside || wide ? (inside ? 2 : Math.min(0, item.frameWidth - item.x - width))
            : item.x + item.width + 2 + width <= item.frameWidth ? item.width + 2 : -width - 2
        y: centred ? (item.height - height) / 2
            : inside || !wide ? 2
            : item.y >= height + 2 ? -height - 2 : item.height + 2
        z: 3
        text: item.label
        elide: Text.ElideRight
        font: Kirigami.Theme.smallFont
        Accessible.ignored: true
        background: Rectangle {
            color: Qt.alpha(Kirigami.Theme.backgroundColor, 0.75)
            radius: 2
        }
    }

    // Stale (warning) or clamped (mild hint): also said in text
    // (accessible name, selected-zone panel).
    Kirigami.Icon {
        visible: (item.stale || item.clamped) && item.width >= Kirigami.Units.iconSizes.small
            && item.height >= Kirigami.Units.iconSizes.small
        source: item.stale ? "emblem-warning" : "dialog-information"
        width: Kirigami.Units.iconSizes.small
        height: width
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.margins: 2
        Accessible.ignored: true
    }

    // Move.
    MouseArea {
        id: moveArea
        anchors.fill: parent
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

        Controls.ToolTip.visible: containsMouse && !pressed
        Controls.ToolTip.text: item.Accessible.name
        Controls.ToolTip.delay: Kirigami.Units.toolTipDelay
    }

    // Resize from the bottom-right corner.
    Rectangle {
        id: handle
        visible: item.selected
        width: Kirigami.Units.gridUnit * 0.75
        height: width
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        color: Kirigami.Theme.highlightColor
        border.color: Kirigami.Theme.highlightedTextColor
        Accessible.ignored: true

        MouseArea {
            id: resizeArea
            anchors.fill: parent
            anchors.margins: -Kirigami.Units.smallSpacing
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
        }
    }
}
