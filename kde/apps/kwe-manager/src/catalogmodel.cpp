// SPDX-License-Identifier: GPL-3.0-or-later
#include "catalogmodel.h"

#include <QJsonArray>
#include <QJsonValue>
#include <QSettings>

CatalogModel::CatalogModel(QObject *parent) : QAbstractListModel(parent) {
    QSettings settings;
    settings.beginGroup(QStringLiteral("favorites"));
    for (const auto &key : settings.childKeys()) {
        if (settings.value(key).toBool())
            m_favorites.insert(key);
    }
}

int CatalogModel::rowCount(const QModelIndex &parent) const {
    return parent.isValid() ? 0 : m_items.size();
}

QVariant CatalogModel::data(const QModelIndex &index, int role) const {
    if (!index.isValid() || index.row() < 0 || index.row() >= m_items.size()) {
        return {};
    }
    const auto &item = m_items.at(index.row());
    switch (role) {
    case WorkshopIdRole: return item.workshopId;
    case TitleRole: return item.title;
    case KindRole: return item.kind;
    case CompatibilityRole: return item.compatibility;
    case CompatibilityDetailRole: return item.detail;
    case PreviewUrlRole: return item.previewUrl;
    case ContentRootRole: {
        // Exposed as a URL (like entryUrl) so the apply lane can pass it as
        // the web content root through the same QUrl -> local path path.
        const QString root = item.contentRoot;
        return root.isEmpty() ? QVariant{} : QUrl::fromLocalFile(root);
    }
    case DiagnosticCountRole: return item.diagnosticCount;
    case WorkshopStateRole: return item.workshopState;
    case WorkshopProgressRole: return item.workshopProgress;
    case FavoriteRole: return item.favorite;
    case TagsRole: return item.tags;
    case EntryUrlRole: return item.entryUrl;
    case DiagnosticSummaryRole: return item.diagnosticSummary;
    case RequestedPermissionsRole: return item.requestedPermissions;
    case WorkshopUpdateAvailableRole: return item.updateAvailable;
    default: return {};
    }
}

QHash<int, QByteArray> CatalogModel::roleNames() const {
    return {
        {WorkshopIdRole, "workshopId"},
        {TitleRole, "title"},
        {KindRole, "kind"},
        {CompatibilityRole, "compatibility"},
        {CompatibilityDetailRole, "compatibilityDetail"},
        {PreviewUrlRole, "previewUrl"},
        {ContentRootRole, "contentRoot"},
        {DiagnosticCountRole, "diagnosticCount"},
        {WorkshopStateRole, "workshopState"},
        {WorkshopProgressRole, "workshopProgress"},
        {FavoriteRole, "favorite"},
        {TagsRole, "tags"},
        {EntryUrlRole, "entryUrl"},
        {DiagnosticSummaryRole, "diagnosticSummary"},
        {RequestedPermissionsRole, "requestedPermissions"},
        {WorkshopUpdateAvailableRole, "workshopUpdateAvailable"},
    };
}

void CatalogModel::replaceFromCatalog(const QJsonObject &catalog) {
    // B3 (docs/bugs/GALLERY_AUTO_REFRESH_SHIFT.md): skip the full model reset
    // when the catalog payload did not change since the last apply. The
    // auto-refresh keeps polling, but the grid only rebuilds on a real change.
    const QJsonArray incoming = catalog.value(QStringLiteral("items")).toArray();
    if (m_hasItems && incoming == m_lastItems)
        return;
    m_lastItems = incoming;
    m_hasItems = true;
    QList<WallpaperItem> replacement;
    int scene = 0;
    int video = 0;
    int web = 0;
    int issues = 0;
    int subscribed = 0;
    int missing = 0;
    int downloading = 0;
    int updates = 0;
    const auto values = catalog.value(QStringLiteral("items")).toArray();
    replacement.reserve(values.size());
    for (const auto &value : values) {
        const auto object = value.toObject();
        WallpaperItem item;
        item.workshopId = object.value(QStringLiteral("workshop_id")).toString();
        item.title = object.value(QStringLiteral("title")).toString();
        item.kind = object.value(QStringLiteral("kind")).toString();
        item.compatibility = object.value(QStringLiteral("compatibility")).toString();
        item.detail = object.value(QStringLiteral("compatibility_detail")).toString();
        item.workshopState = object.value(QStringLiteral("workshop_state")).toString();
        item.workshopProgress = object.value(QStringLiteral("workshop_progress")).toInt(-1);
        // Absent before W5 (older daemon): reads as false. Only an installed
        // subscription can carry it; the daemon guarantees that, the model
        // re-checks so a confused payload never shows it on other states.
        item.updateAvailable = item.workshopState == QStringLiteral("subscribed_installed")
            && object.value(QStringLiteral("workshop_update_available")).toBool(false);
        item.contentRoot = object.value(QStringLiteral("content_root")).toString();
        const auto entry = object.value(QStringLiteral("entry_file")).toString();
        if (!entry.isEmpty()) item.entryUrl = QUrl::fromLocalFile(entry);
        for (const auto &tag : object.value(QStringLiteral("tags")).toArray())
            item.tags.push_back(tag.toString());
        for (const auto &permission : object.value(QStringLiteral("requested_permissions")).toArray())
            item.requestedPermissions.push_back(permission.toString());
        item.diagnosticCount = object.value(QStringLiteral("diagnostics")).toArray().size();
        QStringList diagnosticMessages;
        for (const auto &diagnostic : object.value(QStringLiteral("diagnostics")).toArray()) {
            const auto message = diagnostic.toObject().value(QStringLiteral("message")).toString();
            if (!message.isEmpty()) diagnosticMessages.push_back(message);
            if (diagnosticMessages.size() == 3) break;
        }
        item.diagnosticSummary = diagnosticMessages.join(QStringLiteral(" "));
        item.favorite = m_favorites.contains(item.workshopId);
        const auto preview = object.value(QStringLiteral("preview_file")).toString();
        if (!preview.isEmpty()) item.previewUrl = QUrl::fromLocalFile(preview);
        if (item.kind == QStringLiteral("scene")) ++scene;
        else if (item.kind == QStringLiteral("video")) ++video;
        else if (item.kind == QStringLiteral("web")) ++web;
        if (item.diagnosticCount > 0 || item.kind == QStringLiteral("invalid") || item.kind == QStringLiteral("unknown")) ++issues;
        if (item.workshopState == QStringLiteral("subscribed_installed")) ++subscribed;
        if (item.workshopState == QStringLiteral("subscribed_missing")) ++missing;
        if (item.workshopState == QStringLiteral("downloading")) ++downloading;
        if (item.updateAvailable) ++updates;
        replacement.push_back(std::move(item));
    }
    beginResetModel();
    m_items = std::move(replacement);
    m_ids.clear();
    for (const auto &entry : std::as_const(m_items))
        m_ids.insert(entry.workshopId);
    m_sceneCount = scene;
    m_videoCount = video;
    m_webCount = web;
    m_issueCount = issues;
    m_subscribedCount = subscribed;
    m_missingCount = missing;
    m_downloadingCount = downloading;
    m_updateAvailableCount = updates;
    endResetModel();
    emit statsChanged();
}

bool CatalogModel::isFavorite(const QString &workshopId) const {
    return m_favorites.contains(workshopId);
}

void CatalogModel::toggleFavorite(const QString &workshopId) {
    if (workshopId.isEmpty()) return;
    if (m_favorites.contains(workshopId)) m_favorites.remove(workshopId);
    else m_favorites.insert(workshopId);
    QSettings settings;
    settings.beginGroup(QStringLiteral("favorites"));
    settings.setValue(workshopId, m_favorites.contains(workshopId));
    settings.endGroup();
    for (int row = 0; row < m_items.size(); ++row) {
        if (m_items.at(row).workshopId == workshopId) {
            m_items[row].favorite = m_favorites.contains(workshopId);
            emit dataChanged(index(row), index(row), {FavoriteRole});
            break;
        }
    }
    emit favoritesChanged();
}

QVariantMap CatalogModel::itemById(const QString &workshopId) const {
    for (const auto &item : m_items) {
        if (item.workshopId == workshopId) {
            return {
                {QStringLiteral("found"), true},
                {QStringLiteral("title"), item.title},
                {QStringLiteral("kind"), item.kind},
                {QStringLiteral("previewUrl"), item.previewUrl},
                {QStringLiteral("workshopState"), item.workshopState},
                {QStringLiteral("updateAvailable"), item.updateAvailable},
            };
        }
    }
    return {
        {QStringLiteral("found"), false},
        {QStringLiteral("title"), workshopId},
        {QStringLiteral("kind"), QString()},
        {QStringLiteral("previewUrl"), QUrl()},
        {QStringLiteral("workshopState"), QString()},
        {QStringLiteral("updateAvailable"), false},
    };
}

WallpaperFilterModel::WallpaperFilterModel(QObject *parent) : QSortFilterProxyModel(parent) {
    setDynamicSortFilter(true);
    setSortCaseSensitivity(Qt::CaseInsensitive);
    connect(this, &QAbstractItemModel::rowsInserted, this, &WallpaperFilterModel::countChanged);
    connect(this, &QAbstractItemModel::rowsRemoved, this, &WallpaperFilterModel::countChanged);
    connect(this, &QAbstractItemModel::modelReset, this, &WallpaperFilterModel::countChanged);
}

void WallpaperFilterModel::setSearchText(const QString &value) {
    if (m_searchText == value) return;
    beginFilterChange();
    m_searchText = value;
    endFilterChange(Direction::Rows);
    emit searchTextChanged();
}

void WallpaperFilterModel::setKindFilter(const QString &value) {
    if (m_kindFilter == value) return;
    beginFilterChange();
    m_kindFilter = value;
    endFilterChange(Direction::Rows);
    emit kindFilterChanged();
}

void WallpaperFilterModel::setSortMode(const QString &value) {
    if (m_sortMode == value) return;
    m_sortMode = value;
    // sort() takes a column, not a role: the role is set separately.
    setSortRole(m_sortMode == QStringLiteral("kind") ? CatalogModel::KindRole : CatalogModel::TitleRole);
    sort(0, Qt::AscendingOrder);
    emit sortModeChanged();
}

void WallpaperFilterModel::setFavoritesOnly(bool value) {
    if (m_favoritesOnly == value) return;
    beginFilterChange();
    m_favoritesOnly = value;
    endFilterChange(Direction::Rows);
    emit favoritesOnlyChanged();
}

void WallpaperFilterModel::setWorkshopView(bool value) {
    if (m_workshopView == value) return;
    beginFilterChange();
    m_workshopView = value;
    endFilterChange(Direction::Rows);
    emit workshopViewChanged();
}

void WallpaperFilterModel::setPlaylistFilter(const QString &value) {
    const QString mode = value == QStringLiteral("in") || value == QStringLiteral("out")
        ? value : QStringLiteral("all");
    if (m_playlistFilter == mode) return;
    beginFilterChange();
    m_playlistFilter = mode;
    endFilterChange(Direction::Rows);
    emit playlistFilterChanged();
}

void WallpaperFilterModel::setPlaylistIds(const QStringList &value) {
    if (m_playlistIdList == value) return;
    // Membership only affects which rows show while the filter is on.
    const bool filtering = m_playlistFilter != QStringLiteral("all");
    if (filtering) beginFilterChange();
    m_playlistIdList = value;
    m_playlistIds = QSet<QString>(value.cbegin(), value.cend());
    if (filtering) endFilterChange(Direction::Rows);
    emit playlistIdsChanged();
}

// Mirrors the daemon's playlist availability rule: installed content that
// parsed as a project.
bool WallpaperFilterModel::selectableRow(int row) const {
    const auto proxy = index(row, 0);
    const auto state = data(proxy, CatalogModel::WorkshopStateRole).toString();
    return (state == QStringLiteral("local") || state == QStringLiteral("subscribed_installed"))
        && data(proxy, CatalogModel::KindRole).toString() != QStringLiteral("invalid");
}

QStringList WallpaperFilterModel::selectableIds() const {
    QStringList ids;
    for (int row = 0; row < rowCount(); ++row) {
        if (selectableRow(row))
            ids.push_back(data(index(row, 0), CatalogModel::WorkshopIdRole).toString());
    }
    return ids;
}

QStringList WallpaperFilterModel::selectableIdsBetween(const QString &first, const QString &second) const {
    int from = -1;
    int to = -1;
    for (int row = 0; row < rowCount() && (from < 0 || to < 0); ++row) {
        const auto id = data(index(row, 0), CatalogModel::WorkshopIdRole).toString();
        if (id == first) from = row;
        if (id == second) to = row;
    }
    if (from < 0 || to < 0)
        return {};
    QStringList ids;
    for (int row = qMin(from, to); row <= qMax(from, to); ++row) {
        if (selectableRow(row))
            ids.push_back(data(index(row, 0), CatalogModel::WorkshopIdRole).toString());
    }
    return ids;
}

bool WallpaperFilterModel::filterAcceptsRow(int sourceRow, const QModelIndex &sourceParent) const {
    const auto index = sourceModel()->index(sourceRow, 0, sourceParent);
    const auto title = sourceModel()->data(index, CatalogModel::TitleRole).toString();
    const auto id = sourceModel()->data(index, CatalogModel::WorkshopIdRole).toString();
    const auto kind = sourceModel()->data(index, CatalogModel::KindRole).toString();
    const auto workshopState = sourceModel()->data(index, CatalogModel::WorkshopStateRole).toString();
    const bool favorite = sourceModel()->data(index, CatalogModel::FavoriteRole).toBool();
    const bool kindMatches = m_kindFilter == QStringLiteral("all") || kind == m_kindFilter;
    const bool favoriteMatches = !m_favoritesOnly || favorite;
    const bool searchMatches = m_searchText.trimmed().isEmpty()
        || title.contains(m_searchText.trimmed(), Qt::CaseInsensitive)
        || id.contains(m_searchText.trimmed(), Qt::CaseInsensitive);
    // The Workshop view shows only subscribed content (installed,
    // downloading, or awaiting download); local-only items stay on the
    // Installed page.
    const bool workshopMatches = !m_workshopView || workshopState != QStringLiteral("local");
    const bool playlistMatches = m_playlistFilter == QStringLiteral("all")
        || m_playlistIds.contains(id) == (m_playlistFilter == QStringLiteral("in"));
    return kindMatches && favoriteMatches && searchMatches && workshopMatches && playlistMatches;
}
