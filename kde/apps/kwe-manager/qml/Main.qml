// SPDX-License-Identifier: GPL-3.0-or-later
import QtCore as Core
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import QtQuick.Window
import org.kde.kirigami as Kirigami

Kirigami.ApplicationWindow {
    id: root
    // Grid units follow the font, so the window grows with larger text; the
    // default never exceeds the screen it opens on.
    width: Math.min(Kirigami.Units.gridUnit * 68, Screen.desktopAvailableWidth)
    height: Math.min(Kirigami.Units.gridUnit * 42, Screen.desktopAvailableHeight)
    minimumWidth: Kirigami.Units.gridUnit * 30
    minimumHeight: Kirigami.Units.gridUnit * 22
    visible: true
    title: qsTr("KDE Wallpaper Engine")

    // The destination on show. Tracked here rather than read from
    // `page.visible`, which is false while the details page covers it.
    property Item currentPage: libraryPage

    // Details sit beside the grid from this width up; below it they open as
    // their own page.
    readonly property bool wideLayout: width >= Kirigami.Units.gridUnit * 48
    readonly property GalleryPage currentGallery: currentPage === libraryPage ? libraryGallery
        : currentPage === workshopPage && workshopTabs.currentIndex === 0 ? subscribedGallery
        : null
    property bool detailsPageOpen: false

    pageStack.initialPage: libraryPage
    pageStack.globalToolBar.showNavigationButtons: Kirigami.ApplicationHeaderStyle.ShowBackButton
    // Two columns only from twice this width, which is where the details
    // move into the page: the page stack always shows one page.
    pageStack.defaultColumnWidth: Kirigami.Units.gridUnit * 24

    // --start-page: installed (the Library, default), workshop, playlists,
    // settings, led (Settings scrolled to LED sync) or lighting (the
    // Lighting canvas). Used for screenshots and smokes.
    Component.onCompleted: {
        // One led.status read so the Lighting tab's visibility (LED sync
        // enabled) is right without opening Settings first.
        ledSync.refresh()
        root.restoreWindow()
        if (startPage === "workshop")
            root.showPage(workshopPage)
        else if (startPage === "playlists")
            root.showPage(playlistsPage)
        else if (startPage === "lighting")
            root.showPage(lightingPage)
        else if (startPage === "settings" || startPage === "led")
            root.showPage(settingsPage)
        if (startPage === "led")
            ledScrollTimer.start()
    }

    // Window size between runs. Not in development runs that name a start
    // page: snapshots keep the default size and never write settings.
    Core.Settings {
        id: windowState
        category: "window"
    }
    function restoreWindow() {
        if (startPage !== "")
            return
        // An INI value comes back as a string.
        const savedWidth = Number(windowState.value("width", 0))
        const savedHeight = Number(windowState.value("height", 0))
        if (savedWidth >= minimumWidth && savedHeight >= minimumHeight) {
            width = Math.min(savedWidth, Screen.desktopAvailableWidth)
            height = Math.min(savedHeight, Screen.desktopAvailableHeight)
        }
        if (String(windowState.value("maximized", false)) === "true")
            showMaximized()
    }
    onClosing: {
        if (startPage !== "")
            return
        windowState.setValue("maximized", visibility === Window.Maximized)
        if (visibility === Window.Windowed) {
            windowState.setValue("width", width)
            windowState.setValue("height", height)
        }
    }

    function showPage(page) {
        if (root.currentPage === page)
            return
        root.closeDetailsPage()
        while (pageStack.depth > 0)
            pageStack.pop()
        root.currentPage = page
        pageStack.push(page)
    }

    function showSettings() {
        root.showPage(settingsPage)
    }

    function showLightSettings() {
        root.showPage(settingsPage)
        // Once the page has its size.
        Qt.callLater(settingsPage.showLedSync)
    }

    function newPlaylist() {
        createPlaylistDialog.open()
    }

    // Choosing a playlist's wallpapers happens in the Library.
    function editPlaylist(name) {
        root.showPage(libraryPage)
        libraryGallery.beginEditing(name)
    }

    function clearSelection() {
        WallpaperSelection.clear()
    }

    // Narrow window: the selected wallpaper's details are a page of their
    // own, so Apply is reachable at any width. Runs again when the window is
    // resized across the breakpoint, moving the details to the other place.
    function syncDetailsPage() {
        const wanted = !root.wideLayout && root.currentGallery !== null
            && WallpaperSelection.selectedId !== ""
        if (wanted && !root.detailsPageOpen) {
            root.detailsPageOpen = true
            pageStack.push(detailsPage)
            detailsPage.forceActiveFocus(Qt.OtherFocusReason)
        } else if (!wanted && root.detailsPageOpen) {
            root.hideDetailsPage()
        }
    }
    function hideDetailsPage() {
        // Cleared first: tells the handler below this was not the user's Back.
        root.detailsPageOpen = false
        pageStack.pop()
        if (root.currentGallery !== null)
            Qt.callLater(root.currentGallery.focusGrid)
    }

    function closeDetailsPage() {
        if (!root.detailsPageOpen)
            return
        root.hideDetailsPage()
        root.clearSelection()
    }

    onWideLayoutChanged: Qt.callLater(root.syncDetailsPage)
    onCurrentGalleryChanged: Qt.callLater(root.syncDetailsPage)
    Connections {
        target: WallpaperSelection
        // Later: select() is still filling in the other fields.
        function onSelectedIdChanged() { Qt.callLater(root.syncDetailsPage) }
    }
    Connections {
        target: root.pageStack
        // Back (button, Alt+Left, mouse) only steps to the previous page and
        // keeps the details page around. Remove it: nothing is selected any
        // more, and the keyboard returns to the grid.
        function onCurrentIndexChanged() {
            if (root.detailsPageOpen && root.pageStack.currentIndex === 0)
                Qt.callLater(root.closeDetailsPage)
        }
    }
    WallpaperDetail {
        id: detailsPage
        visible: false
        detailsVisible: root.detailsPageOpen
        Keys.onEscapePressed: root.closeDetailsPage()
    }

    // The Lighting tab exists only while LED sync is on; turning it off
    // while the canvas is shown falls back to Settings.
    Connections {
        target: ledSync
        function onSettingsChanged() {
            if (!ledSync.enabled && root.currentPage === lightingPage)
                root.showSettings()
        }
    }

    // The section's position is known once the page has been laid out.
    Timer {
        id: ledScrollTimer
        interval: 1500
        onTriggered: settingsPage.showLedSync()
    }

    Kirigami.Page {
        id: libraryPage
        visible: false
        title: qsTr("Library")
        contentItem: GalleryPage {
            id: libraryGallery
            anchors.fill: parent
            filterModel: wallpaperModel
            workshopView: false
            detailsBeside: root.wideLayout
            onLightSettingsRequested: root.showLightSettings()
            onEditingFinished: name => {
                playlistsPage.selectPlaylist(name)
                root.showPage(playlistsPage)
            }
        }
    }

    Kirigami.Page {
        id: workshopPage
        visible: false
        title: qsTr("Workshop")
        padding: 0

        // Two views of the Workshop: what is subscribed locally (works
        // offline) and the live Steam Workshop browser.
        header: Controls.TabBar {
            id: workshopTabs
            Controls.TabButton {
                text: qsTr("Subscribed")
                icon.name: "folder-download-symbolic"
                display: Controls.AbstractButton.TextBesideIcon
            }
            Controls.TabButton {
                text: qsTr("Browse")
                icon.name: "internet-services-symbolic"
                display: Controls.AbstractButton.TextBesideIcon
            }
        }

        contentItem: StackLayout {
            currentIndex: workshopTabs.currentIndex

            GalleryPage {
                id: subscribedGallery
                filterModel: workshopModel
                workshopView: true
                detailsBeside: root.wideLayout
                onBrowseRequested: workshopTabs.currentIndex = 1
                onLightSettingsRequested: root.showLightSettings()
            }

            WorkshopBrowsePage {
                active: workshopPage.visible && workshopTabs.currentIndex === 1
            }
        }
    }

    PlaylistsPage {
        id: playlistsPage
        visible: false
        onNewPlaylistRequested: root.newPlaylist()
        onAddWallpapersRequested: name => root.editPlaylist(name)
    }

    SettingsPage {
        id: settingsPage
        visible: false
    }

    LightingPage {
        id: lightingPage
        visible: false
        onOpenSettingsRequested: root.showSettings()
    }

    // KDE HIG: above the content on a desktop, below it on a phone.
    header: Kirigami.Settings.isMobile ? null : navigationBar
    footer: Kirigami.Settings.isMobile ? navigationBar : null

    property Item navigationBar: Kirigami.NavigationTabBar {
        actions: [
            Kirigami.Action {
                icon.name: "preferences-desktop-wallpaper-symbolic"
                text: qsTr("Library")
                checked: root.currentPage === libraryPage
                onTriggered: root.showPage(libraryPage)
            },
            Kirigami.Action {
                icon.name: "folder-download-symbolic"
                // No count here: it would wrap the label, and the Subscribed
                // view's summary line has it.
                text: qsTr("Workshop")
                checked: root.currentPage === workshopPage
                onTriggered: root.showPage(workshopPage)
            },
            Kirigami.Action {
                icon.name: "view-media-playlist-symbolic"
                text: qsTr("Playlists")
                checked: root.currentPage === playlistsPage
                onTriggered: root.showPage(playlistsPage)
            },
            Kirigami.Action {
                // Lighting canvas: shown only while LED sync is enabled.
                icon.name: "games-config-theme-symbolic"
                text: qsTr("Lighting")
                visible: ledSync.enabled
                checked: root.currentPage === lightingPage
                onTriggered: root.showPage(lightingPage)
            },
            Kirigami.Action {
                icon.name: "configure-symbolic"
                text: qsTr("Settings")
                checked: root.currentPage === settingsPage
                onTriggered: root.showSettings()
            }
        ]
    }

    Kirigami.PromptDialog {
        id: createPlaylistDialog

        readonly property string playlistName: nameField.text.trim()
        readonly property bool nameTaken: playlistController.names.indexOf(playlistName) >= 0
        readonly property bool nameValid: playlistName !== "" && !nameTaken

        title: qsTr("Create Playlist")
        preferredWidth: Kirigami.Units.gridUnit * 22
        onOpened: nameField.forceActiveFocus(Qt.PopupFocusReason)
        onAccepted: {
            const name = playlistName
            playlistController.create(name)
            // Refused (for example, playlists still loading): the reason is
            // in the controller's error message on the page.
            if (playlistController.names.indexOf(name) >= 0)
                root.editPlaylist(name)
        }
        onClosed: nameField.clear()

        ColumnLayout {
            spacing: Kirigami.Units.smallSpacing
            Controls.Label {
                text: qsTr("Name:")
                Accessible.ignored: true
            }
            Controls.TextField {
                id: nameField
                Layout.fillWidth: true
                maximumLength: 128
                Accessible.name: qsTr("Name")
                Accessible.description: createPlaylistDialog.nameTaken ? nameTakenLabel.text : ""
                onAccepted: {
                    if (createPlaylistDialog.nameValid)
                        createPlaylistDialog.accept()
                }
            }
            SecondaryLabel {
                id: nameTakenLabel
                Layout.fillWidth: true
                // Keeps its line so the dialog does not resize while typing.
                opacity: createPlaylistDialog.nameTaken ? 1 : 0
                Accessible.ignored: !createPlaylistDialog.nameTaken
                text: qsTr("A playlist with this name already exists.")
            }
        }

        // Same button-role pattern as UnsubscribeDialog: the box alone
        // drives accepted() and rejected().
        footer: Controls.DialogButtonBox {
            Controls.Button {
                text: qsTr("Cancel")
                icon.name: "dialog-cancel-symbolic"
                Controls.DialogButtonBox.buttonRole: Controls.DialogButtonBox.RejectRole
            }
            Controls.Button {
                text: qsTr("Create")
                icon.name: "list-add-symbolic"
                highlighted: enabled
                // The desktop style draws the accent from this, not from `highlighted`.
                Accessible.defaultButton: enabled
                enabled: createPlaylistDialog.nameValid
                Controls.DialogButtonBox.buttonRole: Controls.DialogButtonBox.AcceptRole
            }
        }
    }
}
