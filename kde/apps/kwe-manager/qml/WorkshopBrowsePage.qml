// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.kwe

// Browse the Steam Workshop (needs a Steam sign-in). Everything shown here
// is remote and untrusted: titles and descriptions are rendered as plain
// text. Installed content stays available in the Subscribed view whatever
// state this page is in.
Kirigami.Page {
    id: browsePage

    // Set by the host when this view is the visible one. The first time it
    // turns true the account status is fetched — never at app start.
    property bool active: false
    property bool statusRequested: false

    readonly property bool signedIn: workshopClient.authState === WorkshopClient.SignedIn
    readonly property int catalogState: remoteCatalog.state

    padding: 0

    readonly property var sortOptions: [
        { label: qsTr("Trending today"), value: "trend_day" },
        { label: qsTr("Trending this week"), value: "trend_week" },
        { label: qsTr("Trending this month"), value: "trend_month" },
        { label: qsTr("Trending this year"), value: "trend_year" },
        { label: qsTr("Most recent"), value: "recent" },
        { label: qsTr("Most subscribed"), value: "most_subscribed" },
        { label: qsTr("Top rated"), value: "top_rated" }
    ]

    // Selected item for the detail sheet (a snapshot of the model row,
    // refreshed on dataChanged so the subscribe state stays live).
    property var detail: ({})
    property string detailDescription: ""
    property bool detailLoading: false
    property string detailError: ""

    // Subscribe/unsubscribe requests made here, by id, kept until the model
    // reports them settled so their completion can be announced once.
    property var requested: ({})

    readonly property bool filtered: remoteCatalog.searchText !== "" || remoteCatalog.tags.length > 0

    onActiveChanged: {
        if (active && !statusRequested) {
            statusRequested = true
            workshopClient.refreshAuthStatus()
        }
    }

    function applyFilters() {
        const tags = []
        if (typeBox.currentValue !== "")
            tags.push(typeBox.currentValue)
        const extra = tagField.text.trim()
        if (extra !== "")
            tags.push(extra)
        remoteCatalog.searchText = searchField.text.trim()
        remoteCatalog.sort = sortBox.currentValue
        remoteCatalog.tags = tags
        if (signedIn)
            remoteCatalog.refresh()
    }

    function clearFilters() {
        searchField.text = ""
        typeBox.currentIndex = 0
        tagField.text = ""
        searchDebounce.stop()
        applyFilters()
        searchField.forceActiveFocus(Qt.OtherFocusReason)
    }

    function filterSummary() {
        const parts = []
        if (remoteCatalog.searchText !== "")
            parts.push(qsTr("Search: “%1”").arg(remoteCatalog.searchText))
        for (const tag of remoteCatalog.tags)
            parts.push(qsTr("Tag: “%1”").arg(tag))
        return parts.join(" · ")
    }

    // Status that appears without focus moving, for assistive technology
    // (Accessible.announce needs Qt 6.8).
    function announce(message) {
        if (browsePage.visible && browsePage.Accessible.announce)
            browsePage.Accessible.announce(message)
    }

    function openDetail(workshopId) {
        detail = remoteCatalog.itemById(workshopId)
        detailDescription = ""
        detailError = ""
        detailLoading = true
        remoteCatalog.details(workshopId)
        detailSheet.open()
    }

    function retryDetails() {
        detailError = ""
        detailLoading = true
        remoteCatalog.details(detail.workshopId)
        // The message holding "Try Again" is about to hide.
        subscriptionButton.forceActiveFocus(Qt.TabFocusReason)
    }

    function subscribe(workshopId, title) {
        requested[workshopId] = { title: title, unsubscribe: false }
        remoteCatalog.subscribe(workshopId)
    }

    function unsubscribe(workshopId, title) {
        requested[workshopId] = { title: title, unsubscribe: true }
        remoteCatalog.unsubscribe(workshopId)
    }

    Connections {
        target: workshopClient
        function onAuthStateChanged() {
            if (workshopClient.authState === WorkshopClient.SignedIn
                    && remoteCatalog.state !== RemoteCatalogModel.Loading)
                remoteCatalog.refresh()
        }
    }

    // A session that ends while the sheet is open takes the focused action
    // with it.
    onSignedInChanged: {
        if (!signedIn && detailSheet.opened) {
            unsubscribeDialog.close()
            signInButton.forceActiveFocus(Qt.TabFocusReason)
        }
    }

    Connections {
        target: remoteCatalog
        function onStateChanged() {
            // The placeholder announces every other state itself.
            if (remoteCatalog.state === RemoteCatalogModel.Ready)
                browsePage.announce(qsTr("%n result(s)", "", remoteCatalog.count))
        }
        function onNoticeChanged() {
            if (remoteCatalog.notice !== "")
                browsePage.announce(remoteCatalog.notice)
        }
        function onPendingIdsChanged() {
            for (const id of Object.keys(browsePage.requested)) {
                if (remoteCatalog.pendingIds.indexOf(id) >= 0)
                    continue
                const request = browsePage.requested[id]
                delete browsePage.requested[id]
                // A failed request leaves the state as it was; its reason
                // arrives as the model's notice.
                if (remoteCatalog.itemById(id).subscribed !== !request.unsubscribe)
                    continue
                browsePage.announce(request.unsubscribe ? qsTr("Unsubscribed from %1").arg(request.title)
                                                        : qsTr("Subscribed to %1").arg(request.title))
            }
        }
        function onDetailsReady(workshopId, description) {
            if (workshopId === browsePage.detail.workshopId) {
                browsePage.detailDescription = description
                browsePage.detailLoading = false
            }
        }
        function onDetailsFailed(workshopId, message) {
            if (workshopId === browsePage.detail.workshopId) {
                browsePage.detailError = message
                browsePage.detailLoading = false
            }
        }
        function onDataChanged() {
            if (browsePage.detail.workshopId === undefined)
                return
            // Keep the last snapshot when the row is gone, so an open sheet
            // does not empty itself.
            const item = remoteCatalog.itemById(browsePage.detail.workshopId)
            if (item.workshopId !== undefined)
                browsePage.detail = item
        }
    }

    Timer {
        id: searchDebounce
        interval: 400
        onTriggered: browsePage.applyFilters()
    }

    header: Controls.ToolBar {
        contentItem: GridLayout {
            id: toolbar
            // Too narrow for one row: the filters move under the search
            // field instead of squeezing it.
            readonly property bool narrow: browsePage.width
                < filters.implicitWidth + Kirigami.Units.gridUnit * 18
            columnSpacing: Kirigami.Units.smallSpacing
            rowSpacing: Kirigami.Units.smallSpacing

            Kirigami.SearchField {
                id: searchField
                Layout.row: 0
                Layout.column: 0
                Layout.columnSpan: toolbar.narrow ? 2 : 1
                Layout.fillWidth: true
                Layout.minimumWidth: Kirigami.Units.gridUnit * 10
                Layout.maximumWidth: Kirigami.Units.gridUnit * 24
                enabled: browsePage.signedIn
                // Our own debounce applies; SearchField's would pre-empt it.
                autoAccept: false
                placeholderText: qsTr("Search the Workshop…")
                Accessible.name: qsTr("Search the Steam Workshop")
                onTextChanged: searchDebounce.restart()
                onAccepted: {
                    searchDebounce.stop()
                    browsePage.applyFilters()
                }
            }

            RowLayout {
                id: filters
                Layout.row: toolbar.narrow ? 1 : 0
                Layout.column: toolbar.narrow ? 0 : 1
                Layout.columnSpan: toolbar.narrow ? 4 : 1
                Layout.fillWidth: toolbar.narrow
                spacing: Kirigami.Units.smallSpacing

                Controls.ComboBox {
                    id: sortBox
                    Layout.minimumWidth: Kirigami.Units.gridUnit * 7
                    enabled: browsePage.signedIn
                    textRole: "label"
                    valueRole: "value"
                    model: browsePage.sortOptions
                    currentIndex: 1
                    Accessible.name: qsTr("Sort Workshop items")
                    onActivated: browsePage.applyFilters()
                }

                Controls.ComboBox {
                    id: typeBox
                    Layout.minimumWidth: Kirigami.Units.gridUnit * 6
                    enabled: browsePage.signedIn
                    textRole: "label"
                    valueRole: "value"
                    model: [
                        { label: qsTr("All types"), value: "" },
                        { label: qsTr("Scene"), value: "Scene" },
                        { label: qsTr("Video"), value: "Video" },
                        { label: qsTr("Web"), value: "Web" }
                    ]
                    Accessible.name: qsTr("Filter by wallpaper type")
                    onActivated: browsePage.applyFilters()
                }

                Controls.Label {
                    text: qsTr("Tag:")
                    Accessible.ignored: true
                }
                Kirigami.ActionTextField {
                    id: tagField
                    Layout.fillWidth: true
                    Layout.minimumWidth: Kirigami.Units.gridUnit * 5
                    Layout.preferredWidth: Kirigami.Units.gridUnit * 9
                    Layout.maximumWidth: Kirigami.Units.gridUnit * 12
                    enabled: browsePage.signedIn
                    placeholderText: qsTr("e.g. Anime")
                    Accessible.name: qsTr("Filter by Workshop tag")
                    onTextChanged: searchDebounce.restart()
                    onAccepted: {
                        searchDebounce.stop()
                        browsePage.applyFilters()
                    }
                    rightActions: [
                        Kirigami.Action {
                            icon.name: "edit-clear-symbolic"
                            text: qsTr("Clear tag")
                            visible: tagField.text !== ""
                            onTriggered: tagField.clear()
                        }
                    ]
                }
            }

            // Keeps the account button at the far edge.
            Item {
                Layout.row: 0
                Layout.column: 2
                Layout.fillWidth: true
            }

            IconButton {
                id: accountButton
                Layout.row: 0
                Layout.column: 3
                visible: browsePage.signedIn
                text: qsTr("Steam account: %1").arg(workshopClient.accountName)
                icon.name: "user-identity-symbolic"
                down: pressed || accountMenu.visible
                onClicked: accountMenu.visible ? accountMenu.close() : accountMenu.open()

                Controls.Menu {
                    id: accountMenu
                    y: accountButton.height

                    Controls.MenuItem {
                        enabled: false
                        text: qsTr("Signed in as %1").arg(workshopClient.accountName)
                    }
                    Controls.MenuSeparator {}
                    Controls.MenuItem {
                        text: qsTr("Sign Out")
                        icon.name: "system-log-out-symbolic"
                        onTriggered: workshopClient.signOut()
                    }
                }
            }
        }
    }

    // Not signed in (or still checking): the account card replaces the grid.
    Flickable {
        id: accountView
        anchors.fill: parent
        visible: !browsePage.signedIn
        contentHeight: accountColumn.implicitHeight + Kirigami.Units.gridUnit * 2
        clip: true

        ColumnLayout {
            id: accountColumn
            width: Math.min(accountView.width - Kirigami.Units.gridUnit * 2,
                            Kirigami.Units.gridUnit * 30)
            x: (accountView.width - width) / 2
            y: Kirigami.Units.gridUnit
            spacing: Kirigami.Units.largeSpacing

            SteamSignInCard {
                id: signInCard
                Layout.fillWidth: true
            }
        }
    }

    ColumnLayout {
        anchors.fill: parent
        spacing: 0
        visible: browsePage.signedIn

        Kirigami.InlineMessage {
            Layout.fillWidth: true
            visible: remoteCatalog.notice !== ""
            type: Kirigami.MessageType.Warning
            text: remoteCatalog.notice
        }
        Kirigami.InlineMessage {
            Layout.fillWidth: true
            // A failed "load more" keeps the rows on screen.
            visible: browsePage.catalogState === RemoteCatalogModel.Ready
                && remoteCatalog.errorMessage !== ""
            type: Kirigami.MessageType.Error
            text: remoteCatalog.errorMessage
            actions: [
                Kirigami.Action {
                    text: qsTr("Try Again")
                    icon.name: "view-refresh-symbolic"
                    onTriggered: {
                        grid.forceActiveFocus(Qt.TabFocusReason)
                        remoteCatalog.loadMore()
                    }
                }
            ]
        }

        Item {
            Layout.fillWidth: true
            Layout.fillHeight: true

            CardGrid {
                id: grid
                anchors.fill: parent
                model: remoteCatalog
                readonly property real usableWidth: width - leftMargin - rightMargin
                cellWidth: Math.floor(usableWidth
                    / Math.max(1, Math.floor(usableWidth / (Kirigami.Units.gridUnit * 13))))
                // 16:9 artwork plus the title and one metadata line.
                cellHeight: cellWidth * 9 / 16 + Kirigami.Units.gridUnit * 3
                leftMargin: Kirigami.Units.largeSpacing
                rightMargin: Kirigami.Units.largeSpacing
                Accessible.name: qsTr("Workshop items")

                // Near the end: ask for the next page. Appending rows does not
                // move contentY, so the scroll position survives.
                function maybeLoadMore() {
                    if (remoteCatalog.hasMore && !remoteCatalog.loadingMore
                            && contentY + height > contentHeight - cellHeight * 2)
                        remoteCatalog.loadMore()
                }
                onContentYChanged: maybeLoadMore()
                onContentHeightChanged: maybeLoadMore()

                delegate: RemoteItemCard {
                    id: remoteCard
                    cellWidth: grid.cellWidth
                    cellHeight: grid.cellHeight
                    onOpened: workshopId => browsePage.openDetail(workshopId)
                }

                footer: Item {
                    width: grid.width
                    height: remoteCatalog.loadingMore ? Kirigami.Units.gridUnit * 3 : 0
                    Controls.BusyIndicator {
                        anchors.centerIn: parent
                        running: remoteCatalog.loadingMore
                        visible: running
                        Accessible.name: qsTr("Loading more Workshop items")
                    }
                }
            }

            // Beside the grid, not inside it: a child of a view is placed in
            // its (empty) content item.
            Kirigami.LoadingPlaceholder {
                anchors.centerIn: parent
                width: Math.min(parent.width - Kirigami.Units.gridUnit * 2,
                                Kirigami.Units.gridUnit * 28)
                visible: browsePage.catalogState === RemoteCatalogModel.Loading
                    || browsePage.catalogState === RemoteCatalogModel.Idle
                text: qsTr("Loading Workshop items…")
                explanation: qsTr("Your installed wallpapers stay available in the Subscribed view.")
            }

            Kirigami.PlaceholderMessage {
                id: statePlaceholder
                readonly property bool retryable: browsePage.catalogState === RemoteCatalogModel.Offline
                    || browsePage.catalogState === RemoteCatalogModel.RateLimited
                    || browsePage.catalogState === RemoteCatalogModel.Failed
                readonly property bool empty: browsePage.catalogState === RemoteCatalogModel.Empty

                anchors.centerIn: parent
                width: Math.min(parent.width - Kirigami.Units.gridUnit * 2,
                                Kirigami.Units.gridUnit * 28)
                visible: browsePage.catalogState !== RemoteCatalogModel.Ready
                    && browsePage.catalogState !== RemoteCatalogModel.Loading
                    && browsePage.catalogState !== RemoteCatalogModel.Idle
                text: {
                    switch (browsePage.catalogState) {
                    case RemoteCatalogModel.Empty: return qsTr("No Workshop items match")
                    case RemoteCatalogModel.Offline: return qsTr("Steam is unreachable")
                    case RemoteCatalogModel.RateLimited: return qsTr("Steam is limiting requests")
                    case RemoteCatalogModel.SignedOut: return qsTr("You are signed out")
                    default: return qsTr("Could not load the Workshop")
                    }
                }
                explanation: {
                    if (!empty)
                        return remoteCatalog.errorMessage
                    return browsePage.filtered ? browsePage.filterSummary()
                                               : qsTr("Change the search, sort or filters.")
                }
                icon.name: {
                    switch (browsePage.catalogState) {
                    case RemoteCatalogModel.Empty: return "edit-find-symbolic"
                    case RemoteCatalogModel.Offline: return "network-disconnect-symbolic"
                    case RemoteCatalogModel.RateLimited: return "chronometer-symbolic"
                    default: return "dialog-error-symbolic"
                    }
                }
                helpfulAction: Kirigami.Action {
                    enabled: statePlaceholder.retryable || (statePlaceholder.empty && browsePage.filtered)
                    visible: enabled
                    text: statePlaceholder.empty ? qsTr("Clear Filters") : qsTr("Try Again")
                    icon.name: statePlaceholder.empty ? "edit-clear-all-symbolic" : "view-refresh-symbolic"
                    onTriggered: {
                        if (statePlaceholder.empty) {
                            browsePage.clearFilters()
                        } else {
                            searchField.forceActiveFocus(Qt.OtherFocusReason)
                            remoteCatalog.refresh()
                        }
                    }
                }
            }
        }
    }

    Kirigami.OverlaySheet {
        id: detailSheet
        focus: true
        // Remote, untrusted text: never let it be parsed as markup.
        header: Kirigami.Heading {
            text: browsePage.detail.title !== undefined ? browsePage.detail.title : ""
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
            elide: Text.ElideRight
            maximumLineCount: 2
        }

        // Actions stay on screen however tall the description is (the sheet
        // does not scroll a focused control into view).
        footer: ColumnLayout {
            spacing: Kirigami.Units.smallSpacing

            Controls.Label {
                Layout.fillWidth: true
                visible: !browsePage.signedIn
                wrapMode: Text.Wrap
                text: browsePage.detail.subscribed === true
                    ? qsTr("Unsubscribing needs a Steam sign-in.")
                    : qsTr("Subscribing needs a Steam sign-in.")
            }

            Flow {
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing

                // One control for both directions, so focus survives the
                // state change. It stays enabled while a request is pending
                // for the same reason; clicks are ignored then.
                Controls.Button {
                    id: subscriptionButton
                    objectName: "subscriptionButton"
                    readonly property bool subscribed: browsePage.detail.subscribed === true
                    readonly property bool pending: browsePage.detail.subscriptionPending === true
                    visible: browsePage.signedIn
                    highlighted: !subscribed
                    // The desktop style draws the accent from this, not from `highlighted`.
                    Accessible.defaultButton: !subscribed
                    text: pending ? (subscribed ? qsTr("Unsubscribing…") : qsTr("Subscribing…"))
                        : subscribed ? qsTr("Unsubscribe…") : qsTr("Subscribe")
                    icon.name: pending ? "view-refresh-symbolic"
                        : subscribed ? "list-remove-symbolic" : "list-add-symbolic"
                    onClicked: {
                        if (pending)
                            return
                        if (subscribed) {
                            unsubscribeDialog.workshopId = browsePage.detail.workshopId
                            unsubscribeDialog.itemTitle = browsePage.detail.title
                            unsubscribeDialog.open()
                        } else {
                            browsePage.subscribe(browsePage.detail.workshopId, browsePage.detail.title)
                        }
                    }
                }
                Controls.Button {
                    id: signInButton
                    visible: !browsePage.signedIn
                    highlighted: true
                    // The desktop style draws the accent from this, not from `highlighted`.
                    Accessible.defaultButton: true
                    text: qsTr("Sign In to Steam")
                    icon.name: "view-barcode-qr-symbolic"
                    // The sign-in card is behind the sheet.
                    onClicked: detailSheet.close()
                }
                Controls.Button {
                    flat: true
                    text: qsTr("Open in Steam Workshop")
                    icon.name: "internet-services-symbolic"
                    onClicked: workshopClient.openItem(browsePage.detail.workshopId)
                    Accessible.description: qsTr("Open this item in the Steam client")
                }
            }
            // The page's notice sits behind the sheet; repeat this item's.
            Kirigami.InlineMessage {
                Layout.fillWidth: true
                visible: remoteCatalog.noticeId !== "" && remoteCatalog.noticeId === browsePage.detail.workshopId
                type: Kirigami.MessageType.Warning
                text: remoteCatalog.notice
            }
            Kirigami.InlineMessage {
                Layout.fillWidth: true
                visible: workshopClient.errorMessage !== ""
                type: Kirigami.MessageType.Error
                text: workshopClient.errorMessage
            }
        }

        onOpened: {
            const action = browsePage.signedIn ? subscriptionButton : signInButton
            action.forceActiveFocus(grid.keyboardNavigation ? Qt.TabFocusReason : Qt.PopupFocusReason)
        }
        onClosed: {
            // Back to the card the sheet was opened from.
            if (browsePage.signedIn)
                grid.forceActiveFocus(Qt.PopupFocusReason)
            else
                signInCard.focusPrimaryAction()
        }

        ColumnLayout {
            Layout.preferredWidth: Kirigami.Units.gridUnit * 32
            spacing: Kirigami.Units.largeSpacing

            // A 16:9 box, reserved before the image arrives; smaller in a
            // short window so the text below stays in view.
            Rectangle {
                Layout.alignment: Qt.AlignHCenter
                Layout.preferredWidth: Math.min(parent.width,
                    Math.max(Kirigami.Units.gridUnit * 14, browsePage.height * 0.4 * 16 / 9))
                Layout.preferredHeight: Math.round(width * 9 / 16)
                radius: Kirigami.Units.cornerRadius
                color: Kirigami.ColorUtils.tintWithAlpha(Kirigami.Theme.backgroundColor,
                                                         Kirigami.Theme.textColor, 0.08)
                Image {
                    id: detailImage
                    anchors.fill: parent
                    source: browsePage.detail.previewUrl !== undefined ? browsePage.detail.previewUrl : ""
                    fillMode: Image.PreserveAspectFit
                    asynchronous: true
                    cache: true
                    sourceSize.width: 768
                    sourceSize.height: 432
                    visible: status === Image.Ready
                    Accessible.ignored: true
                }
                Kirigami.Icon {
                    anchors.centerIn: parent
                    width: Kirigami.Units.iconSizes.huge
                    height: width
                    source: WallpaperSelection.kindIcon(browsePage.detail.kind)
                    visible: detailImage.status !== Image.Ready
                    Accessible.ignored: true
                }
            }

            SecondaryLabel {
                Layout.fillWidth: true
                text: {
                    const d = browsePage.detail
                    if (d.kind === undefined)
                        return ""
                    const parts = []
                    if (d.kind !== "")
                        parts.push(WallpaperSelection.kindLabel(d.kind))
                    if (d.fileSize > 0)
                        parts.push(Qt.locale().formattedDataSize(d.fileSize, 1))
                    parts.push(qsTr("%n subscriber(s)", "", d.subscriptions))
                    return parts.join(" · ")
                }
            }

            SecondaryLabel {
                Layout.fillWidth: true
                visible: browsePage.detail.tags !== undefined && browsePage.detail.tags.length > 0
                text: browsePage.detail.tags !== undefined
                    ? qsTr("Tags: %1").arg(browsePage.detail.tags.join(", ")) : ""
            }

            RowLayout {
                Layout.fillWidth: true
                visible: browsePage.detailLoading
                Controls.BusyIndicator { running: browsePage.detailLoading }
                Controls.Label { text: qsTr("Loading description…") }
            }
            Controls.Label {
                Layout.fillWidth: true
                // Untrusted remote text: never interpreted as markup.
                textFormat: Text.PlainText
                wrapMode: Text.Wrap
                visible: !browsePage.detailLoading && text !== ""
                text: browsePage.detailDescription !== ""
                    ? browsePage.detailDescription
                    : (browsePage.detail.shortDescription !== undefined ? browsePage.detail.shortDescription : "")
            }
            Kirigami.InlineMessage {
                Layout.fillWidth: true
                visible: browsePage.detailError !== ""
                type: Kirigami.MessageType.Warning
                text: qsTr("Could not load the full description. %1").arg(browsePage.detailError)
                actions: [
                    Kirigami.Action {
                        text: qsTr("Try Again")
                        icon.name: "view-refresh-symbolic"
                        onTriggered: browsePage.retryDetails()
                    }
                ]
            }

            // Declared inside the sheet so it stacks above it.
            UnsubscribeDialog {
                id: unsubscribeDialog
                property string workshopId: ""
                objectName: "unsubscribeDialog"
                z: detailSheet.z + 1
                focus: true
                // Start on Cancel: the safe choice.
                onOpened: {
                    for (let i = 0; i < footer.count; ++i) {
                        if (footer.itemAt(i).objectName === "cancelButton")
                            footer.itemAt(i).forceActiveFocus(Qt.TabFocusReason)
                    }
                }
                onAccepted: browsePage.unsubscribe(workshopId, itemTitle)
                onClosed: {
                    if (detailSheet.opened)
                        subscriptionButton.forceActiveFocus(Qt.TabFocusReason)
                }
            }
        }
    }
}
