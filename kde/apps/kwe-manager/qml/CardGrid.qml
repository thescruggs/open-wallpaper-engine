// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import org.kde.kirigami as Kirigami

// Grid of cards with one keyboard model for every gallery:
//
//   - the grid is a single Tab stop; arrow keys, Home/End and Page Up/Down
//     move the current card, which holds the real focus (so a screen reader
//     announces it);
//   - Return, Enter or Space activates the current card; with Shift it
//     extends a range where the card supports that;
//   - F runs the card's secondary action (favourite), when it has one.
//
// Delegates are FocusScopes whose card has `focus: true`, and provide
// `activate(extendRange)` and optionally `secondaryAction()`. A pointer
// click calls `pointerSelect(index)`, which moves the current item without
// showing the keyboard focus ring.
GridView {
    id: grid

    // True while the grid is driven by keyboard: cards show the focus ring.
    property bool keyboardNavigation: false

    function pointerSelect(index) {
        keyboardNavigation = false
        currentIndex = index
        forceActiveFocus(Qt.MouseFocusReason)
    }

    function activateCurrent(extendRange) {
        if (currentItem !== null && typeof currentItem.activate === "function")
            currentItem.activate(extendRange)
    }

    clip: true
    activeFocusOnTab: true
    keyNavigationEnabled: true
    highlightFollowsCurrentItem: true
    boundsBehavior: Flickable.StopAtBounds
    // Keep the current card clear of the edges when it is scrolled to.
    preferredHighlightBegin: Kirigami.Units.smallSpacing
    preferredHighlightEnd: height - Kirigami.Units.smallSpacing

    onActiveFocusChanged: {
        if (!activeFocus)
            return
        if (currentIndex < 0 && count > 0)
            currentIndex = 0
        if (focusReason === Qt.TabFocusReason || focusReason === Qt.BacktabFocusReason
                || focusReason === Qt.ShortcutFocusReason)
            keyboardNavigation = true
    }

    Keys.onPressed: event => {
        keyboardNavigation = true
        if (event.key === Qt.Key_F && event.modifiers === Qt.NoModifier
                && currentItem !== null && typeof currentItem.secondaryAction === "function") {
            currentItem.secondaryAction()
            event.accepted = true
        }
    }
    Keys.onReturnPressed: event => grid.activateCurrent((event.modifiers & Qt.ShiftModifier) !== 0)
    Keys.onEnterPressed: event => grid.activateCurrent((event.modifiers & Qt.ShiftModifier) !== 0)
    Keys.onSpacePressed: event => grid.activateCurrent((event.modifiers & Qt.ShiftModifier) !== 0)
}
