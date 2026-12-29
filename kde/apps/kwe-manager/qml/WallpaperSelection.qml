// SPDX-License-Identifier: GPL-3.0-or-later
pragma Singleton

import QtQml

// Shared selection state for the gallery and detail panes so the Installed
// and Workshop views present the identical details page.
QtObject {
    property string selectedTitle: ""
    property string selectedId: ""
    property string selectedKind: ""
    property string selectedCompatibility: ""
    property string selectedDetail: ""
    property url selectedPreview: ""
    property var selectedTags: []
    property url selectedEntry: ""
    property url selectedContentRoot: ""
    property string selectedDiagnosticSummary: ""
    property var selectedPermissions: []

    function select(title, id, kind, compatibility, detail, preview, tags, entry, contentRoot, diagnosticSummary, permissions) {
        selectedTitle = title
        selectedKind = kind
        selectedCompatibility = compatibility
        selectedDetail = detail
        selectedPreview = preview
        selectedTags = tags
        selectedEntry = entry
        selectedContentRoot = contentRoot
        selectedDiagnosticSummary = diagnosticSummary
        selectedPermissions = permissions
        // Last: views react to the id changing and must find the other
        // properties already describing the same wallpaper.
        selectedId = id
    }

    function clear() {
        select("", "", "", "", "", "", [], "", "", "", [])
    }

    // One place that turns daemon values into the words the UI uses
    // (docs/UX_DESIGN.md, "Compatibility language"). Raw values never reach
    // a label or an accessible name.
    function kindLabel(kind) {
        switch (kind) {
        case "scene": return qsTr("Scene")
        case "video": return qsTr("Video")
        case "web": return qsTr("Web")
        case "invalid": return qsTr("Invalid")
        default: return qsTr("Unknown type")
        }
    }

    function kindIcon(kind) {
        return kind === "video" ? "video-x-generic-symbolic"
             : kind === "web" ? "internet-web-browser-symbolic"
             : "preferences-desktop-wallpaper-symbolic"
    }

    function compatibilityLabel(value) {
        switch (value) {
        case "compatible": return qsTr("Compatible")
        case "renderer_dependent": return qsTr("Expected to work")
        case "partial": return qsTr("Partial")
        case "backend_missing":
        case "unsupported": return qsTr("Incompatible")
        case "quarantined": return qsTr("Quarantined")
        default: return qsTr("Unknown")
        }
    }

    // What the state means for the person about to apply the wallpaper.
    function compatibilityExplanation(value) {
        switch (value) {
        case "compatible": return qsTr("Tested on this system.")
        case "renderer_dependent": return qsTr("Everything this wallpaper needs is supported, but it has not been tested on this system yet.")
        case "partial": return qsTr("Usable, with some features missing or different.")
        case "backend_missing": return qsTr("This wallpaper type is not supported yet.")
        case "unsupported": return qsTr("This wallpaper needs a feature that is not available.")
        case "quarantined": return qsTr("Stopped after failing repeatedly on this system.")
        case "invalid": return qsTr("The wallpaper’s files could not be read.")
        default: return qsTr("There is not enough information about this wallpaper.")
        }
    }

    function compatibilityIcon(value) {
        return value === "compatible" ? "emblem-ok-symbolic"
             : value === "renderer_dependent" ? "checkmark-symbolic"
             : value === "partial" ? "data-warning-symbolic"
             : value === "backend_missing" || value === "unsupported" ? "dialog-cancel-symbolic"
             : value === "quarantined" ? "security-low-symbolic"
             : "question-symbolic"
    }

    // The everyday case needs no badge on a card; anything else does.
    function compatibilityNeedsAttention(value) {
        return value !== "compatible" && value !== "renderer_dependent"
    }
}
