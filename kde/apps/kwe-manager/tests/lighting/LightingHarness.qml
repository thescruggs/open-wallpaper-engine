// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import org.kde.kirigami as Kirigami

// The real LightingPage (compiled by qmlcachegen like the manager's copy)
// pushed on a Kirigami page stack as Main.qml does, for lightingpagetest.cpp.
Kirigami.ApplicationWindow {
    width: 1400
    height: 900
    visible: true

    property alias page: page

    LightingPage {
        id: page
        objectName: "lightingPage"
        visible: false
    }
    Component.onCompleted: pageStack.push(page)
}
