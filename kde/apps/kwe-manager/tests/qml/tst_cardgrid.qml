// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtTest
import "../../qml" as Manager

// The keyboard model of CardGrid.qml with a minimal delegate that follows
// its contract: one Tab stop, arrows move the current card (which holds the
// real focus), Return/Space activate, Shift extends, F is the secondary
// action, and the pointer moves the current card without the focus ring.
Item {
    id: root
    width: 640
    height: 480

    property var activations: []
    property int secondaryCount: 0

    ListModel {
        id: cards
        Component.onCompleted: {
            for (let i = 0; i < 9; ++i)
                append({ name: "Card " + i })
        }
    }

    Item {
        id: before
        width: 10
        height: 10
        activeFocusOnTab: true
    }

    Manager.CardGrid {
        id: grid
        y: 20
        width: 330
        height: 400
        cellWidth: 110
        cellHeight: 110
        model: cards

        delegate: FocusScope {
            id: card
            required property int index
            required property string name
            property alias focusItem: inner

            function activate(extendRange) {
                root.activations = root.activations.concat([{ index: card.index, extend: extendRange }])
            }
            function secondaryAction() { root.secondaryCount += 1 }

            width: 110
            height: 110
            Rectangle {
                id: inner
                anchors.fill: parent
                focus: true
            }
        }
    }

    TestCase {
        name: "CardGrid"
        when: windowShown

        function init() {
            before.forceActiveFocus()
            grid.currentIndex = 0
            grid.keyboardNavigation = false
            root.activations = []
            root.secondaryCount = 0
        }

        function enterGrid() {
            keyClick(Qt.Key_Tab)
            verify(grid.activeFocus, "Tab focuses the grid")
        }

        function test_tab_focuses_the_current_card() {
            enterGrid()
            verify(grid.currentItem.focusItem.activeFocus, "the current card holds the focus")
            verify(grid.keyboardNavigation, "the focus ring shows")
        }

        function test_the_grid_is_one_tab_stop() {
            enterGrid()
            keyClick(Qt.Key_Tab)
            verify(!grid.activeFocus, "the next Tab leaves the grid")
        }

        function test_arrows_move_the_current_card() {
            enterGrid()
            keyClick(Qt.Key_Right)
            compare(grid.currentIndex, 1)
            keyClick(Qt.Key_Down)
            compare(grid.currentIndex, 4)
            verify(grid.currentItem.focusItem.activeFocus, "the focus follows")
        }

        function test_return_and_space_activate_once() {
            enterGrid()
            keyClick(Qt.Key_Right)
            keyClick(Qt.Key_Return)
            compare(root.activations, [{ index: 1, extend: false }])
            keyClick(Qt.Key_Space)
            compare(root.activations.length, 2)
            compare(root.activations[1], { index: 1, extend: false })
        }

        function test_shift_space_extends() {
            enterGrid()
            keyClick(Qt.Key_Space, Qt.ShiftModifier)
            compare(root.activations, [{ index: 0, extend: true }])
        }

        function test_f_runs_the_secondary_action() {
            enterGrid()
            keyClick(Qt.Key_F)
            compare(root.secondaryCount, 1)
            compare(root.activations.length, 0)
        }

        function test_home_and_end() {
            enterGrid()
            keyClick(Qt.Key_End)
            compare(grid.currentIndex, 8)
            keyClick(Qt.Key_Home)
            compare(grid.currentIndex, 0)
        }

        function test_page_up_and_down() {
            enterGrid()
            keyClick(Qt.Key_PageDown)
            verify(grid.currentIndex > 0, "Page Down moves on")
            keyClick(Qt.Key_PageUp)
            compare(grid.currentIndex, 0)
        }

        function test_pointer_select_hides_the_ring() {
            enterGrid()
            verify(grid.keyboardNavigation)
            grid.pointerSelect(5)
            compare(grid.currentIndex, 5)
            verify(!grid.keyboardNavigation)
            verify(grid.currentItem.focusItem.activeFocus)
        }
    }
}
