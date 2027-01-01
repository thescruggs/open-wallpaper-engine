// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtTest
import KwePlaylistTest as Manager

// P1: moving and removing playlist entries keeps the keyboard focus and the
// other rows. The controller stub mimics the real one: it stores the new
// order and emits changed(), also when nothing changed (status polling).
Item {
    id: root
    width: 700
    height: 900

    // Stand-ins for the context properties of main.cpp.
    property QtObject playlistController: QtObject {
        id: controller
        signal changed()
        property bool playing: false
        property string activeName: ""
        property string nowPlayingId: ""
        property string playbackState: ""
        property int remainingSeconds: -1
        property var unavailableIds: []
        property var stored: ["a", "b", "c", "d"]
        property int moves: 0
        property int plays: 0
        property bool builtInFlag: false
        function isBuiltIn(name) { return builtInFlag }
        function entries(name) { return stored.slice() }
        function shuffle(name) { return false }
        function repeat(name) { return true }
        function durationSeconds(name) { return 300 }
        function transition(name) { return "none" }
        function transitionSeconds(name) { return 0 }
        function moveEntry(name, from, to) {
            const list = stored.slice()
            list.splice(to, 0, list.splice(from, 1)[0])
            stored = list
            moves += 1
            changed()
        }
        function removeEntry(name, id) {
            stored = stored.filter(entry => entry !== id)
            changed()
        }
        function play(name) { plays += 1; activeName = name; playing = true }
        function stop() { playing = false; activeName = "" }
    }
    property QtObject catalogStats: QtObject {
        property int totalCount: 4
        function itemById(id) {
            return { found: id !== "d", title: "Title " + id, kind: "scene",
                     previewUrl: "", workshopState: "local" }
        }
    }

    Manager.PlaylistPanel {
        id: panel
        anchors.fill: parent
        playlistName: "Evening"
    }

    TestCase {
        id: testCase
        name: "PlaylistPanel"
        when: windowShown

        property var list: null

        function init() {
            controller.stored = ["a", "b", "c", "d"]
            controller.moves = 0
            controller.stop()
            controller.changed()
            list = findChild(panel, "entryList")
            verify(list !== null)
            list.currentIndex = 1
            list.forceActiveFocus(Qt.TabFocusReason)
            tryCompare(list, "count", 4)
        }

        function test_alt_down_moves_and_keeps_focus() {
            const row = list.currentItem
            compare(row.value, "b")
            keyClick(Qt.Key_Down, Qt.AltModifier)
            compare(controller.stored, ["a", "c", "b", "d"])
            compare(list.currentIndex, 2)
            verify(list.currentItem === row, "the moved row was not rebuilt")
            verify(row.activeFocus, "the focus stays on the moved row")
            keyClick(Qt.Key_Up, Qt.AltModifier)
            keyClick(Qt.Key_Up, Qt.AltModifier)
            compare(controller.stored, ["b", "a", "c", "d"])
            verify(list.currentItem === row && row.activeFocus)
            keyClick(Qt.Key_Up, Qt.AltModifier)
            compare(controller.moves, 3, "nothing past the first place")
        }

        function test_arrows_move_the_current_row_only() {
            keyClick(Qt.Key_Down)
            compare(list.currentIndex, 2)
            compare(controller.moves, 0)
            verify(list.currentItem.activeFocus)
        }

        function test_delete_removes_and_keeps_focus() {
            keyClick(Qt.Key_Delete)
            compare(controller.stored, ["a", "c", "d"])
            compare(list.currentItem.value, "c")
            verify(list.currentItem.activeFocus)
        }

        function test_periodic_update_keeps_the_rows() {
            const row = list.currentItem
            controller.changed()
            verify(list.currentItem === row && row.activeFocus)
        }

        function test_missing_wallpapers_are_marked_before_playing() {
            compare(panel.skippedCount, 1)
            list.currentIndex = 3
            verify(list.currentItem.problem !== "")
        }

        function test_play_and_stop_are_one_control() {
            const button = findChild(panel, "playButton")
            const before = controller.plays
            button.forceActiveFocus(Qt.TabFocusReason)
            keyClick(Qt.Key_Space)
            compare(controller.plays, before + 1)
            verify(panel.isActive)
            verify(button.activeFocus, "the focus stays")
            keyClick(Qt.Key_Space)
            verify(!panel.isActive)
        }

        // The daemon's "All" playlist: its entries follow the library.
        function test_built_in_entries_are_read_only() {
            controller.builtInFlag = true
            controller.changed()
            verify(panel.builtIn)
            const before = controller.stored.slice()
            const moves = controller.moves
            keyClick(Qt.Key_Delete)
            keyClick(Qt.Key_Down, Qt.AltModifier)
            compare(controller.stored, before)
            compare(controller.moves, moves)
            verify(!findChild(list.currentItem, "moveUpButton").visible)
            verify(!findChild(list.currentItem, "dragHandle").visible)
            controller.builtInFlag = false
            controller.changed()
            verify(!panel.builtIn)
            verify(findChild(list.currentItem, "moveUpButton").visible)
        }

        function test_move_up_button() {
            const button = findChild(list.currentItem, "moveUpButton")
            mouseClick(button)
            compare(controller.stored, ["b", "a", "c", "d"])
            compare(list.currentItem.value, "b")
            verify(list.currentItem.activeFocus)
        }

        function test_drag_writes_once() {
            const row = list.currentItem
            const handle = findChild(row, "dragHandle")
            // Window coordinates: the handle travels with the row.
            const start = handle.mapToItem(root, handle.width / 2, handle.height / 2)
            mousePress(root, start.x, start.y)
            for (let y = 0; y < row.height * 3 && list.currentIndex < 3; y += 6)
                mouseMove(root, start.x, start.y + y, -1, Qt.LeftButton)
            compare(controller.moves, 0, "nothing is written while dragging")
            mouseRelease(root, start.x, start.y + row.height * 2)
            compare(controller.moves, 1)
            compare(controller.stored, ["a", "c", "d", "b"])
            compare(list.currentItem.value, "b")
            verify(list.currentItem.activeFocus)
        }
    }
}
