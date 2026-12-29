// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import org.kde.kirigami as Kirigami

// The one style for secondary text (captions, help lines, metadata):
// the theme's small font at full text colour. De-emphasis comes from size,
// never from opacity, so contrast holds in every colour scheme
// (docs/UX_DESIGN.md, "Design philosophy").
Controls.Label {
    font: Kirigami.Theme.smallFont
    textFormat: Text.PlainText
    wrapMode: Text.WordWrap
}
