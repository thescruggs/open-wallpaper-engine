// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtTest
import org.kde.kwe

// The Browse page against stand-ins for the Workshop client and model (the
// stub org.kde.kwe module in browsestubs/): the detail sheet opens from the
// keyboard and returns focus to the grid, and Unsubscribe is sent only after
// the confirmation.
Item {
    id: root
    width: 900
    height: 700

    QtObject {
        id: workshopClient
        property int authState: WorkshopClient.SignedIn
        property string accountName: "synthetic"
        property string errorMessage: ""
        property string authError: ""
        property string challengeUrl: ""
        function refreshAuthStatus() {}
        function beginSignIn() {}
        function cancelSignIn() {}
        function signOut() {}
        function openItem(id) {}
    }

    ListModel {
        id: remoteCatalog
        property int state: RemoteCatalogModel.Ready
        property string errorMessage: ""
        property string notice: ""
        property string noticeId: ""
        property string searchText: ""
        property string sort: "trend_week"
        property var tags: []
        property var pendingIds: []
        property bool hasMore: false
        property bool loadingMore: false
        property var sent: []
        property int moreRequests: 0
        signal detailsReady(string workshopId, string description)
        signal detailsFailed(string workshopId, string message)

        function refresh() {}
        function loadMore() { moreRequests += 1 }
        function details(id) {}
        function subscribe(id) { sent = sent.concat(["subscribe " + id]) }
        function unsubscribe(id) { sent = sent.concat(["unsubscribe " + id]) }
        function itemById(id) {
            for (let i = 0; i < count; ++i) {
                const row = get(i)
                if (row.workshopId === id)
                    return { workshopId: row.workshopId, title: row.title, kind: row.kind,
                             shortDescription: row.shortDescription, previewUrl: row.previewUrl,
                             tags: [], fileSize: row.fileSize, subscriptions: row.subscriptions,
                             subscribed: row.subscribed, subscriptionPending: row.subscriptionPending }
            }
            return ({})
        }
    }

    WorkshopBrowsePage {
        id: page
        anchors.fill: parent
    }

    function find(item, name) {
        if (!item)
            return null
        if (item.objectName === name)
            return item
        const lists = [item.children || [], item.contentChildren || [], item.data || []]
        for (const list of lists) {
            for (let i = 0; i < list.length; ++i) {
                if (list[i] === item)
                    continue
                const found = find(list[i], name)
                if (found)
                    return found
            }
        }
        return null
    }

    TestCase {
        name: "WorkshopBrowse"
        when: windowShown

        // ListModel turns the empty `tags` list into a sub-model, so the real
        // card logs a "filter is not a function" warning here; harmless.
        function initTestCase() {
            for (let i = 0; i < 2; ++i)
                remoteCatalog.append({ workshopId: "10" + i, title: "Synthetic " + i,
                    kind: "scene", shortDescription: "Text", previewUrl: "", tags: [],
                    fileSize: 5000000, subscriptions: 1234, subscribed: i === 1,
                    subscriptionPending: false })
        }

        function init() {
            remoteCatalog.sent = []
        }

        function focused() {
            return root.Window.window.activeFocusItem
        }

        function focusGrid() {
            keyClick(Qt.Key_Tab)
            for (let i = 0; i < 12; ++i) {
                let item = focused()
                if (item && item.parent && String(item.parent).indexOf("RemoteItemCard") >= 0)
                    return
                keyClick(Qt.Key_Tab)
            }
            fail("grid not reachable by Tab")
        }

        function openSheetFor(index, key) {
            focusGrid()
            keyClick(Qt.Key_Home)
            for (let i = 0; i < index; ++i)
                keyClick(Qt.Key_Right)
            const card = focused()
            keyClick(key)
            tryVerify(() => focused() && focused().objectName === "subscriptionButton",
                      5000, "sheet action focused")
            return card
        }

        function closeSheet(card) {
            keyClick(Qt.Key_Escape)
            tryVerify(() => focused() === card, 5000, "focus back on the card")
        }

        function test_subscribe_keeps_focus() {
            const card = openSheetFor(0, Qt.Key_Return)
            const button = focused()
            verify(button.highlighted)
            keyClick(Qt.Key_Space)
            compare(remoteCatalog.sent, ["subscribe 100"])
            remoteCatalog.setProperty(0, "subscriptionPending", true)
            remoteCatalog.dataChanged(remoteCatalog.index(0, 0), remoteCatalog.index(0, 0), [])
            tryCompare(button, "text", "Subscribing…")
            compare(focused(), button)
            keyClick(Qt.Key_Space)
            compare(remoteCatalog.sent.length, 1, "ignored while pending")
            // Settling: the announcement path runs, the button follows.
            remoteCatalog.pendingIds = ["100"]
            remoteCatalog.setProperty(0, "subscriptionPending", false)
            remoteCatalog.setProperty(0, "subscribed", true)
            remoteCatalog.pendingIds = []
            remoteCatalog.dataChanged(remoteCatalog.index(0, 0), remoteCatalog.index(0, 0), [])
            tryCompare(button, "text", "Unsubscribe…")
            compare(focused(), button)
            remoteCatalog.setProperty(0, "subscribed", false)
            closeSheet(card)
        }

        function test_unsubscribe_is_confirmed() {
            const card = openSheetFor(1, Qt.Key_Space)
            const button = focused()
            compare(button.text, "Unsubscribe…")
            keyClick(Qt.Key_Space)
            tryVerify(() => focused() && focused().objectName === "cancelButton",
                      5000, "Cancel is the default")
            compare(remoteCatalog.sent.length, 0)
            keyClick(Qt.Key_Escape)
            tryVerify(() => focused() === button, 5000, "focus back on the action")
            compare(remoteCatalog.sent.length, 0, "cancel sends nothing")

            keyClick(Qt.Key_Space)
            tryVerify(() => focused() && focused().objectName === "cancelButton")
            keyClick(Qt.Key_Tab)
            compare(focused().objectName, "unsubscribeButton")
            keyClick(Qt.Key_Space)
            tryVerify(() => focused() === button)
            compare(remoteCatalog.sent, ["unsubscribe 101"])
            closeSheet(card)
        }
    }
}
