// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls

// Icon-only button. `text` is required in practice: it is the accessible
// name and the tooltip, and the tooltip also shows on keyboard focus.
Controls.ToolButton {
    id: button
    display: Controls.AbstractButton.IconOnly
    Accessible.name: text
    Controls.ToolTip.visible: (hovered || visualFocus) && text !== ""
    Controls.ToolTip.text: text
}
