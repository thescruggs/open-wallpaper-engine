// SPDX-License-Identifier: GPL-3.0-or-later
#include "ledsyncclient.h"

#include <QJsonArray>
#include <QJsonDocument>
#include <QEventLoop>
#include <QJsonParseError>
#include <QRegularExpression>
#include <QSet>
#include <QVariantMap>

#include <algorithm>
#include <cmath>
#include <limits>
#include <optional>
#include <tuple>

namespace {
// led.status carries the worker's status line (≤ 32 KiB) plus the daemon's
// own fields; leave generous headroom but stay bounded.
constexpr qsizetype MaxResponseBytes = 256 * 1024;
constexpr qsizetype MaxQueuedOperations = 8;
// The daemon lists ≤ 32 devices; never mirror more than this many.
constexpr int MaxDevices = 64;
constexpr int FollowUpMilliseconds = 600;

const QStringList &knownModes() {
    static const QStringList modes{QStringLiteral("off"), QStringLiteral("ambient"),
                                   QStringLiteral("spectrum"), QStringLiteral("ambient+pulse")};
    return modes;
}

QString boundedText(const QJsonValue &value) {
    return LedSyncClient::cutCodePoints(value.toString());
}

const QRegularExpression &deviceIdPattern() {
    static const QRegularExpression pattern(QStringLiteral("^[0-9a-f]{16}$"));
    return pattern;
}

// Zone indexes the canvas accepts are the protocol's (0..=63,
// LedSyncClient::MaxZoneIndex); the daemon lists ≤ 16 zones per device, but
// a stored placement for a higher index is still carried through.
constexpr int MaxZonesPerDevice = 16;

double rounded(double value) {
    return std::round(value * 10000.0) / 10000.0;
}

int snappedRotation(int degrees) {
    const int quarter = int(std::lround(double(degrees) / 90.0));
    return ((quarter % 4) + 4) % 4 * 90;
}

QString knownLayout(const QString &layout) {
    if (layout == QStringLiteral("line") || layout == QStringLiteral("ring"))
        return layout;
    return QStringLiteral("auto");
}

QString placementKey(const QString &device, int zone, int first) {
    return device + QLatin1Char('/') + QString::number(zone) + QLatin1Char('/')
        + QString::number(first);
}

// The placement as sent: a whole-zone placement without a label carries no
// label/first/count, so a daemon from before parts (which rejects unknown
// fields) still accepts it.
QJsonObject wirePlacement(QJsonObject p) {
    if (p.value(QStringLiteral("label")).toString().isEmpty()
        && p.value(QStringLiteral("first")).toInt(0) == 0
        && p.value(QStringLiteral("count")).toInt(0) == 0) {
        p.remove(QStringLiteral("label"));
        p.remove(QStringLiteral("first"));
        p.remove(QStringLiteral("count"));
    }
    return p;
}

// A part's LED range [first, first + count); count 0 runs to infinity
// (the end of the zone), as in the daemon's overlap rule.
struct PartRange {
    int first = 0;
    int count = 0;
    qint64 end() const { return count == 0 ? std::numeric_limits<qint64>::max() : qint64(first) + count; }
    bool overlaps(const PartRange &other) const { return first < other.end() && other.first < end(); }
};

bool validPartRange(int first, int count) {
    return first >= 0 && first <= LedSyncClient::MaxPartFirst && count >= 0
        && count <= LedSyncClient::MaxPartCount;
}

QString partLabel(const QString &label) {
    return LedSyncClient::cutCodePoints(label.trimmed());
}

// Clamps one placement into the documented contract; nullopt when the
// device id, zone index or LED range is not usable at all.
std::optional<QJsonObject> normalisedPlacement(const QString &device, int zone,
                                               const QString &zoneName, const QString &label,
                                               int first, int count, double x, double y,
                                               double w, double h, int rotation, bool reverse,
                                               const QString &layout) {
    if (!deviceIdPattern().match(device).hasMatch() || zone < 0 || zone > LedSyncClient::MaxZoneIndex)
        return std::nullopt;
    if (!validPartRange(first, count))
        return std::nullopt;
    if (!std::isfinite(x) || !std::isfinite(y) || !std::isfinite(w) || !std::isfinite(h))
        return std::nullopt;
    w = rounded(qBound(LedSyncClient::MinPlacementSize, w, 1.0));
    h = rounded(qBound(LedSyncClient::MinPlacementSize, h, 1.0));
    x = rounded(qBound(0.0, x, 1.0 - w));
    y = rounded(qBound(0.0, y, 1.0 - h));
    // Rounding must not push the far edge past 1.
    if (x + w > 1.0)
        x = rounded(1.0 - w);
    if (y + h > 1.0)
        y = rounded(1.0 - h);
    return QJsonObject{{QStringLiteral("device"), device},
                       {QStringLiteral("zone"), zone},
                       {QStringLiteral("zone_name"), LedSyncClient::cutCodePoints(zoneName)},
                       {QStringLiteral("label"), partLabel(label)},
                       {QStringLiteral("first"), first},
                       {QStringLiteral("count"), count},
                       {QStringLiteral("x"), qMax(0.0, x)},
                       {QStringLiteral("y"), qMax(0.0, y)},
                       {QStringLiteral("w"), w},
                       {QStringLiteral("h"), h},
                       {QStringLiteral("rotation"), snappedRotation(rotation)},
                       {QStringLiteral("reverse"), reverse},
                       {QStringLiteral("layout"), knownLayout(layout)}};
}

// The placements of a daemon `{"canvas": {...}}` answer; invalid entries
// and duplicates are skipped, at most MaxPlacements are kept.
std::optional<QJsonArray> parsedCanvas(const QJsonObject &result) {
    const auto canvas = result.value(QStringLiteral("canvas"));
    if (!canvas.isObject())
        return std::nullopt;
    const auto placements = canvas.toObject().value(QStringLiteral("placements"));
    if (!placements.isArray() && !placements.isUndefined() && !placements.isNull())
        return std::nullopt;
    QJsonArray out;
    QSet<QString> seen;
    for (const auto &value : placements.toArray()) {
        if (out.size() >= LedSyncClient::MaxPlacements)
            break;
        const auto p = value.toObject();
        const auto device = p.value(QStringLiteral("device")).toString();
        const int zone = p.value(QStringLiteral("zone")).toInt(-1);
        // Absent on an older daemon: the whole zone.
        const int first = p.value(QStringLiteral("first")).toInt(0);
        const int count = p.value(QStringLiteral("count")).toInt(0);
        const auto key = placementKey(device, zone, first);
        if (seen.contains(key))
            continue;
        auto normalised = normalisedPlacement(
            device, zone, p.value(QStringLiteral("zone_name")).toString(),
            p.value(QStringLiteral("label")).toString(), first, count,
            p.value(QStringLiteral("x")).toDouble(0.0), p.value(QStringLiteral("y")).toDouble(0.0),
            p.value(QStringLiteral("w")).toDouble(1.0), p.value(QStringLiteral("h")).toDouble(1.0),
            p.value(QStringLiteral("rotation")).toInt(0),
            p.value(QStringLiteral("reverse")).toBool(false),
            p.value(QStringLiteral("layout")).toString());
        if (!normalised)
            continue;
        seen.insert(key);
        out.push_back(*normalised);
    }
    return out;
}

// The `zone_names` of a daemon canvas answer: invalid entries and
// duplicates (device, zone) are skipped, at most MaxZoneNames are kept. An
// answer from a daemon older than zone names has none.
QJsonArray parsedZoneNames(const QJsonObject &canvas) {
    QJsonArray out;
    QSet<QString> seen;
    for (const auto &value : canvas.value(QStringLiteral("zone_names")).toArray()) {
        if (out.size() >= LedSyncClient::MaxZoneNames)
            break;
        const auto entry = value.toObject();
        const auto device = entry.value(QStringLiteral("device")).toString();
        const int zone = entry.value(QStringLiteral("zone")).toInt(-1);
        const auto name = LedSyncClient::cutCodePoints(entry.value(QStringLiteral("name")).toString().trimmed());
        if (!deviceIdPattern().match(device).hasMatch() || zone < 0 || zone > LedSyncClient::MaxZoneIndex
            || name.isEmpty())
            continue;
        const auto key = device + QLatin1Char('/') + QString::number(zone);
        if (seen.contains(key))
            continue;
        seen.insert(key);
        out.push_back(QJsonObject{
            {QStringLiteral("device"), device},
            {QStringLiteral("zone"), zone},
            {QStringLiteral("zone_name"),
             LedSyncClient::cutCodePoints(entry.value(QStringLiteral("zone_name")).toString())},
            {QStringLiteral("name"), name}});
    }
    return out;
}

// Same placements in the same order; geometry within GeometryTolerance.
bool sameCanvas(const QJsonArray &a, const QJsonArray &b) {
    if (a.size() != b.size())
        return false;
    for (qsizetype i = 0; i < a.size(); ++i) {
        const auto p = a.at(i).toObject();
        const auto q = b.at(i).toObject();
        for (const auto &key : {QStringLiteral("device"), QStringLiteral("zone_name"),
                                QStringLiteral("layout"), QStringLiteral("label")}) {
            if (p.value(key).toString() != q.value(key).toString())
                return false;
        }
        if (p.value(QStringLiteral("zone")).toInt(-1) != q.value(QStringLiteral("zone")).toInt(-1)
            || p.value(QStringLiteral("first")).toInt(0) != q.value(QStringLiteral("first")).toInt(0)
            || p.value(QStringLiteral("count")).toInt(0) != q.value(QStringLiteral("count")).toInt(0)
            || p.value(QStringLiteral("rotation")).toInt(-1)
                != q.value(QStringLiteral("rotation")).toInt(-1)
            || p.value(QStringLiteral("reverse")).toBool() != q.value(QStringLiteral("reverse")).toBool())
            return false;
        for (const auto &key : {QStringLiteral("x"), QStringLiteral("y"), QStringLiteral("w"),
                                QStringLiteral("h")}) {
            // Rounded values differ by 0 or by >= 1e-4; the epsilon only
            // absorbs floating noise.
            if (std::abs(p.value(key).toDouble() - q.value(key).toDouble())
                > LedSyncClient::GeometryTolerance + 1e-9)
                return false;
        }
    }
    return true;
}

QVariantMap placementEntry(const QJsonObject &p) {
    QVariantMap entry;
    entry.insert(QStringLiteral("device"), p.value(QStringLiteral("device")).toString());
    entry.insert(QStringLiteral("zone"), p.value(QStringLiteral("zone")).toInt());
    entry.insert(QStringLiteral("zoneName"), p.value(QStringLiteral("zone_name")).toString());
    entry.insert(QStringLiteral("label"), p.value(QStringLiteral("label")).toString());
    entry.insert(QStringLiteral("first"), p.value(QStringLiteral("first")).toInt());
    entry.insert(QStringLiteral("count"), p.value(QStringLiteral("count")).toInt());
    for (const auto &key : {QStringLiteral("x"), QStringLiteral("y"), QStringLiteral("w"),
                            QStringLiteral("h")})
        entry.insert(key, p.value(key).toDouble());
    entry.insert(QStringLiteral("rotation"), p.value(QStringLiteral("rotation")).toInt());
    entry.insert(QStringLiteral("reverse"), p.value(QStringLiteral("reverse")).toBool());
    entry.insert(QStringLiteral("layout"), p.value(QStringLiteral("layout")).toString());
    return entry;
}

QJsonObject merged(QJsonObject base, const QJsonObject &overlay) {
    for (auto it = overlay.begin(); it != overlay.end(); ++it)
        base.insert(it.key(), it.value());
    return base;
}
} // namespace

QString LedSyncClient::cutCodePoints(const QString &text, int max) {
    qsizetype end = 0;
    for (int count = 0; end < text.size() && count < max; ++count) {
        if (text.at(end).isHighSurrogate() && end + 1 < text.size()
            && text.at(end + 1).isLowSurrogate())
            end += 2;
        else
            end += 1;
    }
    return text.left(end);
}

LedSyncClient::LedSyncClient(QString socketPath, QObject *parent)
    : QObject(parent), m_socketPath(std::move(socketPath)) {
    // audioHint derives from status, settings and support alike.
    connect(this, &LedSyncClient::statusChanged, this, &LedSyncClient::audioHintChanged);
    connect(this, &LedSyncClient::settingsChanged, this, &LedSyncClient::audioHintChanged);
    connect(this, &LedSyncClient::supportChanged, this, &LedSyncClient::audioHintChanged);
    connect(&m_socket, &QLocalSocket::connected, this, &LedSyncClient::writeRequest);
    connect(&m_socket, &QLocalSocket::readyRead, this, &LedSyncClient::consumeResponse);
    connect(&m_socket, &QLocalSocket::errorOccurred, this, [this](QLocalSocket::LocalSocketError) {
        if (!m_inFlight)
            return;
        failTransport(tr("Could not reach the wallpaper service at %1: %2")
                          .arg(m_socketPath, m_socket.errorString()));
    });
    m_timeout.setSingleShot(true);
    m_timeout.setInterval(RequestTimeoutMilliseconds);
    connect(&m_timeout, &QTimer::timeout, this, [this] {
        if (m_inFlight)
            failTransport(tr("The wallpaper service did not answer in time."));
    });
    m_debounce.setSingleShot(true);
    m_debounce.setInterval(DebounceMilliseconds);
    connect(&m_debounce, &QTimer::timeout, this, &LedSyncClient::flush);
    m_reprobeCooldown.setSingleShot(true);
    connect(&m_reprobeCooldown, &QTimer::timeout, this, &LedSyncClient::reprobeChanged);
    m_followUp.setSingleShot(true);
    m_followUp.setInterval(FollowUpMilliseconds);
    connect(&m_followUp, &QTimer::timeout, this, &LedSyncClient::refresh);
    m_canvasDebounce.setSingleShot(true);
    m_canvasDebounce.setInterval(DebounceMilliseconds);
    connect(&m_canvasDebounce, &QTimer::timeout, this, &LedSyncClient::flushCanvas);
}

bool LedSyncClient::enabled() const {
    const auto effective = merged(merged(m_settings, m_sentPatch), m_patch);
    return effective.value(QStringLiteral("enabled")).toBool(true);
}

QString LedSyncClient::mode() const {
    const auto effective = merged(merged(m_settings, m_sentPatch), m_patch);
    return effective.value(QStringLiteral("mode")).toString(QStringLiteral("ambient"));
}

int LedSyncClient::brightness() const {
    const auto effective = merged(merged(m_settings, m_sentPatch), m_patch);
    return effective.value(QStringLiteral("brightness")).toInt(100);
}

int LedSyncClient::rateHz() const {
    const auto effective = merged(merged(m_settings, m_sentPatch), m_patch);
    return effective.value(QStringLiteral("rate_hz")).toInt(10);
}

bool LedSyncClient::offWhenDisplayOff() const {
    const auto effective = merged(merged(m_settings, m_sentPatch), m_patch);
    return effective.value(QStringLiteral("off_when_display_off")).toBool(true);
}

bool LedSyncClient::gameMode() const {
    const auto effective = merged(merged(m_settings, m_sentPatch), m_patch);
    return effective.value(QStringLiteral("game_mode")).toBool(false);
}

bool LedSyncClient::whiteLight() const {
    const auto effective = merged(merged(m_settings, m_sentPatch), m_patch);
    return effective.value(QStringLiteral("white")).toBool(false);
}

QStringList LedSyncClient::whiteDevices() const {
    const auto effective = merged(merged(m_settings, m_sentPatch), m_patch);
    QStringList ids;
    for (const auto &value : effective.value(QStringLiteral("white_devices")).toArray())
        ids.push_back(value.toString());
    return ids;
}

int LedSyncClient::whiteTemperature() const {
    const auto effective = merged(merged(m_settings, m_sentPatch), m_patch);
    return effective.value(QStringLiteral("white_temperature")).toInt(MaxWhiteTemperature);
}

bool LedSyncClient::fullBrightness() const {
    const auto effective = merged(merged(m_settings, m_sentPatch), m_patch);
    return effective.value(QStringLiteral("full_brightness")).toBool(false);
}

QStringList LedSyncClient::disabledDevices() const {
    const auto effective = merged(merged(m_settings, m_sentPatch), m_patch);
    QStringList ids;
    for (const auto &value : effective.value(QStringLiteral("disabled_devices")).toArray())
        ids.push_back(value.toString());
    return ids;
}

bool LedSyncClient::isDeviceEnabled(const QString &id) const {
    return !disabledDevices().contains(id);
}

void LedSyncClient::refresh() {
    if (m_inFlight && m_current.kind == Kind::Status)
        return;
    if (hasQueued(Kind::Status))
        return;
    enqueue(Pending{Kind::Status, {}});
}

void LedSyncClient::reprobe() {
    if (!canReprobe())
        return;
    m_reprobeInFlight = true;
    emit reprobeChanged();
    enqueue(Pending{Kind::Reprobe, {}});
}

void LedSyncClient::setEnabled(bool enabled) {
    editPatch(QStringLiteral("enabled"), enabled);
    flush();
}

void LedSyncClient::setMode(const QString &mode) {
    if (!knownModes().contains(mode))
        return;
    editPatch(QStringLiteral("mode"), mode);
    flush();
}

void LedSyncClient::setBrightness(int percent) {
    editPatch(QStringLiteral("brightness"), qBound(0, percent, 100));
}

void LedSyncClient::setRateHz(int hz) {
    editPatch(QStringLiteral("rate_hz"), qBound(1, hz, 20));
}

void LedSyncClient::setOffWhenDisplayOff(bool enabled) {
    editPatch(QStringLiteral("off_when_display_off"), enabled);
    flush();
}

void LedSyncClient::setGameMode(bool enabled) {
    editPatch(QStringLiteral("game_mode"), enabled);
    flush();
}

void LedSyncClient::setDeviceEnabled(const QString &id, bool enabled) {
    if (!deviceIdPattern().match(id).hasMatch())
        return;
    // settings.set REPLACES the list, so start from the effective list: ids
    // of devices that are not connected right now stay disabled.
    auto ids = disabledDevices();
    if (enabled)
        ids.removeAll(id);
    else if (!ids.contains(id))
        ids.push_back(id);
    ids.sort();
    editPatch(QStringLiteral("disabled_devices"), QJsonArray::fromStringList(ids));
    flush();
}

void LedSyncClient::setWhiteLight(bool on) {
    // The daemon keeps the two light modes exclusive; sent along so the
    // other switch moves at once and a queued edit cannot contradict it.
    if (on && fullBrightness())
        m_patch.insert(QStringLiteral("full_brightness"), false);
    editPatch(QStringLiteral("white"), on);
    flush();
}

void LedSyncClient::setFullBrightness(bool on) {
    if (on && whiteLight())
        m_patch.insert(QStringLiteral("white"), false);
    editPatch(QStringLiteral("full_brightness"), on);
    flush();
}

void LedSyncClient::setWhiteTemperature(int kelvin) {
    editPatch(QStringLiteral("white_temperature"),
              qBound(MinWhiteTemperature, kelvin, MaxWhiteTemperature));
}

void LedSyncClient::setWhiteDevice(const QString &id, bool selected) {
    if (!deviceIdPattern().match(id).hasMatch())
        return;
    // Replaces the whole list, like disabled_devices.
    auto ids = whiteDevices();
    if (!selected) {
        ids.removeAll(id);
    } else if (!ids.contains(id)) {
        if (ids.size() >= MaxWhiteDevices) {
            // Kept, like a rejected write, until the next accepted one.
            m_errorFromSet = true;
            setError(tr("At most %1 devices can be used for white light. Clear one first.")
                         .arg(MaxWhiteDevices));
            // Puts the control the user just clicked back.
            emit settingsChanged();
            return;
        }
        ids.push_back(id);
    }
    ids.sort();
    editPatch(QStringLiteral("white_devices"), QJsonArray::fromStringList(ids));
    flush();
}

void LedSyncClient::editPatch(const QString &key, const QJsonValue &value) {
    m_patch.insert(key, value);
    emit settingsChanged();
    m_debounce.start();
}

void LedSyncClient::flush() {
    m_debounce.stop();
    flushCanvas();
    if (m_patch.isEmpty())
        return;
    // At most one settings.set waits in the queue: later edits merge into it.
    bool mergedIntoQueued = false;
    for (auto &queued : m_queue) {
        if (queued.kind != Kind::Set)
            continue;
        const auto led = merged(queued.params.value(QStringLiteral("led")).toObject(), m_patch);
        queued.params.insert(QStringLiteral("led"), led);
        mergedIntoQueued = true;
        break;
    }
    m_sentPatch = merged(m_sentPatch, m_patch);
    const auto patch = m_patch;
    m_patch = {};
    // Before enqueue: a refused connection can fail the request synchronously.
    setBusy(true);
    if (!mergedIntoQueued)
        enqueue(Pending{Kind::Set, QJsonObject{{QStringLiteral("led"), patch}}});
}

bool LedSyncClient::hasQueued(Kind kind) const {
    for (const auto &queued : m_queue) {
        if (queued.kind == kind)
            return true;
    }
    return false;
}

void LedSyncClient::enqueue(Pending pending) {
    if (m_inFlight) {
        if (m_queue.size() >= MaxQueuedOperations) {
            // Drop a status poll first; a fresher one follows anyway.
            bool dropped = false;
            for (qsizetype i = m_queue.size() - 1; i >= 0; --i) {
                if (m_queue.at(i).kind == Kind::Status) {
                    m_queue.removeAt(i);
                    dropped = true;
                    break;
                }
            }
            if (!dropped)
                return;
        }
        m_queue.push_back(std::move(pending));
        return;
    }
    begin(std::move(pending));
}

void LedSyncClient::begin(Pending pending) {
    m_current = std::move(pending);
    m_inFlight = true;
    m_socket.abort();
    m_buffer.clear();
    m_timeout.start();
    m_socket.connectToServer(m_socketPath, QIODevice::ReadWrite);
}

void LedSyncClient::writeRequest() {
    QString method;
    switch (m_current.kind) {
    case Kind::Status:
        method = QStringLiteral("led.status");
        break;
    case Kind::Reprobe:
        method = QStringLiteral("led.reprobe");
        break;
    case Kind::Set:
        method = QStringLiteral("settings.set");
        break;
    case Kind::CanvasGet:
        method = QStringLiteral("led.canvas.get");
        break;
    case Kind::CanvasSet:
        method = QStringLiteral("led.canvas.set");
        break;
    case Kind::Identify:
        method = QStringLiteral("led.identify");
        break;
    }
    QJsonObject request{
        {QStringLiteral("version"), 1},
        {QStringLiteral("id"), ++m_requestSerial},
        {QStringLiteral("method"), method},
    };
    if (m_current.kind == Kind::Set || m_current.kind == Kind::CanvasSet
        || m_current.kind == Kind::Identify)
        request.insert(QStringLiteral("params"), m_current.params);
    m_socket.write(QJsonDocument(request).toJson(QJsonDocument::Compact) + '\n');
}

void LedSyncClient::consumeResponse() {
    if (!m_inFlight)
        return;
    m_buffer += m_socket.readAll();
    if (m_buffer.size() > MaxResponseBytes) {
        failTransport(tr("The wallpaper service returned more than the safety limit."));
        return;
    }
    const auto newline = m_buffer.indexOf('\n');
    if (newline < 0)
        return;
    QJsonParseError parseError;
    const auto document = QJsonDocument::fromJson(m_buffer.left(newline), &parseError);
    const Kind kind = m_current.kind;
    const QJsonObject params = m_current.params;
    finishCurrent();
    if (parseError.error != QJsonParseError::NoError || !document.isObject()) {
        handleFailure(kind, QStringLiteral("invalid_response"), {});
        drainQueue();
        return;
    }
    const auto response = document.object();
    const auto result = response.value(QStringLiteral("result")).toObject();
    if (!response.value(QStringLiteral("ok")).toBool()) {
        handleFailure(kind, result.value(QStringLiteral("error")).toString(),
                      result.value(QStringLiteral("detail")).toString());
        drainQueue();
        return;
    }
    switch (kind) {
    case Kind::Status:
        if (!result.value(QStringLiteral("state")).isString()) {
            handleFailure(kind, QStringLiteral("invalid_response"), {});
            break;
        }
        // A rejected write stays visible until the next accepted one.
        if (!m_errorFromSet)
            setError({});
        applyStatus(result);
        break;
    case Kind::Reprobe:
        if (!m_errorFromSet)
            setError({});
        applyReprobe(result);
        break;
    case Kind::Set: {
        // The effective record answered by settings.set is the truth.
        m_sentPatch = {};
        for (const auto &queued : m_queue) {
            if (queued.kind == Kind::Set)
                m_sentPatch = queued.params.value(QStringLiteral("led")).toObject();
        }
        if (result.value(QStringLiteral("led")).isObject()) {
            m_errorFromSet = false;
            setError({});
            applySettings(result.value(QStringLiteral("led")).toObject());
        } else {
            // A daemon that accepted the call but has no `led` record.
            emit settingsChanged();
            setSupport(QStringLiteral("unsupported"));
        }
        setBusy(hasQueued(Kind::Set) || !m_patch.isEmpty());
        // enabled on/off moves the state; pick it up promptly.
        refresh();
        break;
    }
    case Kind::CanvasGet:
    case Kind::CanvasSet:
    case Kind::Identify:
        applyCanvasAnswer(kind, result, params);
        break;
    }
    drainQueue();
}

void LedSyncClient::finishCurrent() {
    m_timeout.stop();
    m_socket.disconnectFromServer();
    m_inFlight = false;
    if (m_current.kind == Kind::Reprobe) {
        m_reprobeInFlight = false;
        emit reprobeChanged();
    }
    m_current = {};
}

void LedSyncClient::handleFailure(Kind kind, const QString &error, const QString &detail) {
    // Canvas calls never change the LED sync support verdict: an older
    // daemon may have led.status but no canvas.
    if (isCanvasKind(kind)) {
        handleCanvasFailure(kind, error, detail);
        return;
    }
    if (error == QStringLiteral("unknown_method")) {
        // A daemon from before OpenRGB L3: no led.* methods.
        setError({});
        setSupport(QStringLiteral("unsupported"));
    } else if (error == QStringLiteral("led_unavailable")) {
        setError({});
        setSupport(QStringLiteral("unavailable"));
    } else if (error == QStringLiteral("invalid_response")) {
        setError(tr("The wallpaper service returned an invalid LED sync answer."));
    } else if (error == QStringLiteral("led_failed")) {
        setError(tr("The wallpaper service did not report LED sync in time. It will be asked again."));
    } else if (kind == Kind::Set) {
        setError(detail.isEmpty()
                     ? tr("The LED sync setting was not changed (%1).").arg(error)
                     : tr("The LED sync setting was not changed: %1").arg(detail));
    } else {
        setError(detail.isEmpty() ? error : tr("%1: %2").arg(error, detail));
    }
    m_errorFromSet = kind == Kind::Set;
    if (kind == Kind::Set) {
        // Rejected as a whole: fall back to the daemon's record and re-read.
        m_sentPatch = {};
        for (const auto &queued : m_queue) {
            if (queued.kind == Kind::Set)
                m_sentPatch = queued.params.value(QStringLiteral("led")).toObject();
        }
        emit settingsChanged();
        setBusy(hasQueued(Kind::Set) || !m_patch.isEmpty());
        refresh();
    }
}

void LedSyncClient::failTransport(const QString &error) {
    const Kind kind = m_current.kind;
    m_timeout.stop();
    m_socket.abort();
    m_inFlight = false;
    m_current = {};
    if (kind == Kind::Reprobe) {
        m_reprobeInFlight = false;
        emit reprobeChanged();
    }
    if (isCanvasKind(kind)) {
        if (kind == Kind::CanvasGet && m_canvasState == QStringLiteral("loading"))
            setCanvasState(QStringLiteral("failed"));
        setCanvasError(kind == Kind::Identify  ? tr("The channel could not be identified: %1").arg(error)
                       : kind == Kind::CanvasSet ? tr("The lighting layout was not saved: %1").arg(error)
                                                 : tr("The lighting layout could not be read: %1").arg(error));
        settleCanvas();
    }
    if (kind == Kind::Set) {
        // Not applied; the controls go back to the last confirmed values.
        m_sentPatch = {};
        for (const auto &queued : m_queue) {
            if (queued.kind == Kind::Set)
                m_sentPatch = queued.params.value(QStringLiteral("led")).toObject();
        }
        emit settingsChanged();
        setBusy(hasQueued(Kind::Set) || !m_patch.isEmpty());
    }
    m_errorFromSet = false;
    setError(error);
    setSupport(QStringLiteral("unreachable"));
    drainQueue();
}

void LedSyncClient::drainQueue() {
    if (m_inFlight || m_queue.isEmpty())
        return;
    begin(m_queue.takeFirst());
}

bool LedSyncClient::showsPaused() const {
    return m_state == QStringLiteral("off") && m_reason == QStringLiteral("paused");
}

QString LedSyncClient::audioHint() const {
    const QString currentMode = mode();
    const bool audioMode =
        currentMode == QStringLiteral("spectrum") || currentMode == QStringLiteral("ambient+pulse");
    // Capture runs only while LED sync is connected to OpenRGB in an audio
    // mode (C2, R1), so only then is missing audio worth a word.
    if (m_support != QStringLiteral("ready") || !enabled() || !audioMode || !m_hasWorkerStatus
        || m_state != QStringLiteral("active"))
        return {};
    if (!m_audioFresh)
        return QStringLiteral("no_audio");
    if (m_audioSilent)
        return QStringLiteral("nothing_playing");
    return {};
}

void LedSyncClient::applyStatus(const QJsonObject &status) {
    setSupport(QStringLiteral("ready"));
    // Every poll answers the whole status; notify only what changed, so
    // views bound to it (the device ListView) are not reset every 3 s.
    const auto before = std::make_tuple(m_state, m_reason, m_paused, m_hasWorkerStatus,
                                        m_protocolVersion, m_sdkPort, m_audioFresh, m_audioSilent,
                                        m_devicesTruncated, m_deviceCount, m_drivenCount,
                                        m_canvasStale, m_canvasLoadError);
    m_state = boundedText(status.value(QStringLiteral("state")));
    m_reason = boundedText(status.value(QStringLiteral("reason")));
    m_paused = status.value(QStringLiteral("paused")).toBool(false);

    const auto worker = status.value(QStringLiteral("worker_status"));
    m_hasWorkerStatus = worker.isObject();
    const auto workerStatus = worker.toObject();
    const auto server = workerStatus.value(QStringLiteral("server")).toObject();
    m_protocolVersion = server.value(QStringLiteral("protocol")).toInt(0);
    m_sdkPort = server.value(QStringLiteral("port")).toInt(0);
    const auto audio = workerStatus.value(QStringLiteral("audio")).toObject();
    m_audioFresh = audio.value(QStringLiteral("fresh")).toBool(false);
    // Additive (C1): an older worker never reports it (false).
    m_audioSilent = audio.value(QStringLiteral("silent")).toBool(false);
    m_devicesTruncated = workerStatus.value(QStringLiteral("devices_truncated")).toBool(false);
    // Additive (canvas C1): absent from an older worker or daemon.
    const auto canvas = workerStatus.value(QStringLiteral("canvas"));
    m_canvasStale = canvas.isObject()
        ? qMax(0, canvas.toObject().value(QStringLiteral("stale")).toInt(0)) : -1;
    m_canvasLoadError = canvas.isObject()
        ? boundedText(canvas.toObject().value(QStringLiteral("error"))) : QString();
    QVariantList devices;
    QSet<QString> zonesIncomplete;
    for (const auto &value : workerStatus.value(QStringLiteral("devices")).toArray()) {
        if (devices.size() >= MaxDevices) {
            m_devicesTruncated = true;
            break;
        }
        const auto device = value.toObject();
        const auto id = boundedText(device.value(QStringLiteral("id")));
        if (id.isEmpty())
            continue;
        QVariantMap entry;
        entry.insert(QStringLiteral("id"), id);
        auto name = boundedText(device.value(QStringLiteral("name")));
        entry.insert(QStringLiteral("name"), name.isEmpty() ? tr("Unnamed device") : name);
        entry.insert(QStringLiteral("vendor"), boundedText(device.value(QStringLiteral("vendor"))));
        entry.insert(QStringLiteral("leds"), device.value(QStringLiteral("leds")).toInt(0));
        entry.insert(QStringLiteral("controlled"),
                     device.value(QStringLiteral("controlled")).toBool(false));
        entry.insert(QStringLiteral("whiteActive"),
                     device.value(QStringLiteral("white")).toBool(false));
        // Lighting canvas: the zone index is its position in `zones`. `name`,
        // `leds_min` and `leds_max` are optional (older daemon); the kind is
        // `type` in the worker's status line (`kind` accepted too).
        QVariantList zones;
        if (device.value(QStringLiteral("zones_truncated")).toBool(false))
            zonesIncomplete.insert(id);
        for (const auto &zoneValue : device.value(QStringLiteral("zones")).toArray()) {
            if (zones.size() >= MaxZonesPerDevice) {
                zonesIncomplete.insert(id);
                break;
            }
            const auto zone = zoneValue.toObject();
            const int index = int(zones.size());
            QVariantMap zoneEntry;
            zoneEntry.insert(QStringLiteral("index"), index);
            const auto zoneName = boundedText(zone.value(QStringLiteral("name")));
            zoneEntry.insert(QStringLiteral("hasName"), !zoneName.isEmpty());
            zoneEntry.insert(QStringLiteral("name"),
                             zoneName.isEmpty() ? tr("Channel %1").arg(index + 1) : zoneName);
            auto kind = boundedText(zone.value(QStringLiteral("type")));
            if (kind.isEmpty())
                kind = boundedText(zone.value(QStringLiteral("kind")));
            if (kind != QStringLiteral("single") && kind != QStringLiteral("linear")
                && kind != QStringLiteral("matrix"))
                kind = QStringLiteral("unknown");
            zoneEntry.insert(QStringLiteral("kind"), kind);
            const int leds = qBound(0, zone.value(QStringLiteral("leds")).toInt(0), 100000);
            zoneEntry.insert(QStringLiteral("leds"), leds);
            zoneEntry.insert(QStringLiteral("ledsMin"), zone.value(QStringLiteral("leds_min")).toInt(leds));
            zoneEntry.insert(QStringLiteral("ledsMax"), zone.value(QStringLiteral("leds_max")).toInt(leds));
            const auto matrix = zone.value(QStringLiteral("matrix")).toArray();
            zoneEntry.insert(QStringLiteral("matrixHeight"),
                             matrix.size() == 2 ? qBound(0, matrix.at(0).toInt(0), 1024) : 0);
            zoneEntry.insert(QStringLiteral("matrixWidth"),
                             matrix.size() == 2 ? qBound(0, matrix.at(1).toInt(0), 1024) : 0);
            zones.push_back(zoneEntry);
        }
        entry.insert(QStringLiteral("zones"), zones);
        devices.push_back(entry);
    }
    m_deviceCount = workerStatus.value(QStringLiteral("device_count")).toInt(int(devices.size()));
    m_drivenCount = workerStatus.value(QStringLiteral("driven_count")).toInt(-1);
    m_zonesIncomplete = zonesIncomplete;
    const bool devicesDiffer = devices != m_devices;
    if (devicesDiffer) {
        m_devices = devices;
        ++m_devicesRevision;
    }
    const auto after = std::make_tuple(m_state, m_reason, m_paused, m_hasWorkerStatus,
                                       m_protocolVersion, m_sdkPort, m_audioFresh, m_audioSilent,
                                       m_devicesTruncated, m_deviceCount, m_drivenCount,
                                       m_canvasStale, m_canvasLoadError);
    if (devicesDiffer)
        emit devicesChanged();
    if (devicesDiffer || before != after)
        emit statusChanged();

    if (status.value(QStringLiteral("settings")).isObject())
        applySettings(status.value(QStringLiteral("settings")).toObject());
}

void LedSyncClient::applySettings(const QJsonObject &led) {
    QJsonObject settings;
    for (const auto &key : {QStringLiteral("enabled"), QStringLiteral("mode"),
                            QStringLiteral("brightness"), QStringLiteral("rate_hz"),
                            QStringLiteral("disabled_devices"),
                            QStringLiteral("off_when_display_off"),
                            QStringLiteral("game_mode"), QStringLiteral("white"),
                            QStringLiteral("white_devices"),
                            QStringLiteral("white_temperature"),
                            QStringLiteral("full_brightness")}) {
        if (led.contains(key))
            settings.insert(key, led.value(key));
    }
    if (settings == m_settings)
        return;
    m_settings = settings;
    emit settingsChanged();
}

void LedSyncClient::applyReprobe(const QJsonObject &result) {
    if (result.value(QStringLiteral("status")).isObject())
        applyStatus(result.value(QStringLiteral("status")).toObject());
    const bool accepted = result.value(QStringLiteral("accepted")).toBool(false);
    const auto reason = result.value(QStringLiteral("reason")).toString();
    int cooldown = 0;
    if (accepted) {
        // Matches the daemon's one-accepted-call-per-2 s limit, so a second
        // click is never answered with rate_limited.
        cooldown = ReprobeCooldownMilliseconds;
        // The new state arrives in a later led.status.
        m_followUp.start();
    } else if (reason == QStringLiteral("rate_limited")) {
        cooldown = result.value(QStringLiteral("retry_after_ms")).toInt(ReprobeCooldownMilliseconds);
    } else if (reason == QStringLiteral("worker_restarting")) {
        // Newer daemons say when the helper will be back; older ones do not.
        cooldown = result.value(QStringLiteral("retry_after_ms")).toInt(1000);
        m_followUp.start();
    }
    if (cooldown > 0) {
        m_reprobeCooldown.start(qBound(250, cooldown, MaxReprobeCooldownMilliseconds));
        emit reprobeChanged();
    }
}

void LedSyncClient::setBusy(bool busy) {
    if (m_busy == busy)
        return;
    m_busy = busy;
    emit busyChanged();
}

void LedSyncClient::setError(const QString &error) {
    if (m_errorMessage == error)
        return;
    m_errorMessage = error;
    emit errorMessageChanged();
}

void LedSyncClient::setSupport(const QString &support) {
    if (m_support == support)
        return;
    m_support = support;
    emit supportChanged();
}

// ---- Lighting canvas -------------------------------------------------------

bool LedSyncClient::isCanvasKind(Kind kind) {
    return kind == Kind::CanvasGet || kind == Kind::CanvasSet || kind == Kind::Identify;
}

QVariantList LedSyncClient::placements() const {
    QVariantList out;
    out.reserve(m_canvasLocal.size());
    for (const auto &value : m_canvasLocal)
        out.push_back(placementEntry(value.toObject()));
    return out;
}

namespace {
bool isPartOf(const QJsonObject &p, const QString &device, int zone) {
    return p.value(QStringLiteral("device")).toString() == device
        && p.value(QStringLiteral("zone")).toInt(-1) == zone;
}

PartRange rangeOf(const QJsonObject &p) {
    return PartRange{p.value(QStringLiteral("first")).toInt(0), p.value(QStringLiteral("count")).toInt(0)};
}

// The 1-based, inclusive LED range people count with ("LEDs 8–19").
QString rangeText(int first, int count) {
    if (count == 0)
        return LedSyncClient::tr("LEDs %1 to the end").arg(first + 1);
    if (count == 1)
        return LedSyncClient::tr("LED %1").arg(first + 1);
    return LedSyncClient::tr("LEDs %1–%2").arg(first + 1).arg(qint64(first) + count);
}

QString partName(const QString &label, int first, int count) {
    const auto range = rangeText(first, count);
    return label.isEmpty() ? range : LedSyncClient::tr("“%1” (%2)").arg(label, range);
}

QString conflictText(const QString &aLabel, PartRange a, const QString &bLabel, PartRange b) {
    if (a.first == b.first)
        return LedSyncClient::tr("%1 and %2 start at the same LED.")
            .arg(partName(aLabel, a.first, a.count), partName(bLabel, b.first, b.count));
    return LedSyncClient::tr("%1 and %2 overlap: a LED can belong to one strip only.")
        .arg(partName(aLabel, a.first, a.count), partName(bLabel, b.first, b.count));
}
} // namespace

int LedSyncClient::placementIndex(const QString &device, int zone, int first) const {
    for (qsizetype i = 0; i < m_canvasLocal.size(); ++i) {
        const auto p = m_canvasLocal.at(i).toObject();
        if (isPartOf(p, device, zone) && p.value(QStringLiteral("first")).toInt(0) == first)
            return int(i);
    }
    return -1;
}

QVariantMap LedSyncClient::placement(const QString &device, int zone, int first) const {
    const int index = placementIndex(device, zone, first);
    if (index < 0)
        return {};
    return placementEntry(m_canvasLocal.at(index).toObject());
}

bool LedSyncClient::isPlaced(const QString &device, int zone, int first) const {
    return placementIndex(device, zone, first) >= 0;
}

QVariantList LedSyncClient::zoneParts(const QString &device, int zone) const {
    QList<QJsonObject> parts;
    for (const auto &value : m_canvasLocal) {
        const auto p = value.toObject();
        if (isPartOf(p, device, zone))
            parts.push_back(p);
    }
    std::stable_sort(parts.begin(), parts.end(), [](const QJsonObject &a, const QJsonObject &b) {
        return a.value(QStringLiteral("first")).toInt(0) < b.value(QStringLiteral("first")).toInt(0);
    });
    QVariantList out;
    out.reserve(parts.size());
    for (const auto &p : parts)
        out.push_back(placementEntry(p));
    return out;
}

bool LedSyncClient::isZoneSplit(const QString &device, int zone) const {
    int parts = 0;
    for (const auto &value : m_canvasLocal) {
        const auto p = value.toObject();
        if (!isPartOf(p, device, zone))
            continue;
        const auto range = rangeOf(p);
        if (range.first != 0 || range.count != 0 || ++parts > 1)
            return true;
    }
    return false;
}

int LedSyncClient::zoneLeds(const QString &device, int zone) const {
    for (const auto &value : m_devices) {
        const auto entry = value.toMap();
        if (entry.value(QStringLiteral("id")).toString() != device)
            continue;
        const auto zones = entry.value(QStringLiteral("zones")).toList();
        if (zone >= 0 && zone < zones.size())
            return zones.at(zone).toMap().value(QStringLiteral("leds")).toInt();
        return -1;
    }
    return -1;
}

int LedSyncClient::partLedCount(const QString &device, int zone, int first) const {
    const int index = placementIndex(device, zone, first);
    const int leds = zoneLeds(device, zone);
    if (index < 0 || leds < 0)
        return -1;
    const auto range = rangeOf(m_canvasLocal.at(index).toObject());
    if (range.first >= leds)
        return 0;
    const int rest = leds - range.first;
    return range.count == 0 ? rest : qMin(range.count, rest);
}

bool LedSyncClient::isPartClamped(const QString &device, int zone, int first) const {
    const int index = placementIndex(device, zone, first);
    const int leds = zoneLeds(device, zone);
    if (index < 0 || leds < 0)
        return false;
    const auto range = rangeOf(m_canvasLocal.at(index).toObject());
    return range.count > 0 && range.first < leds && qint64(range.first) + range.count > leds;
}

bool LedSyncClient::isPlacementStale(const QString &device, int zone, int first) const {
    const int index = placementIndex(device, zone, first);
    if (index < 0)
        return false;
    const auto p = m_canvasLocal.at(index).toObject();
    const auto stored = p.value(QStringLiteral("zone_name")).toString();
    for (const auto &value : m_devices) {
        const auto entry = value.toMap();
        if (entry.value(QStringLiteral("id")).toString() != device)
            continue;
        const auto zones = entry.value(QStringLiteral("zones")).toList();
        if (zone >= zones.size())
            return !m_zonesIncomplete.contains(device);
        const auto zoneEntry = zones.at(zone).toMap();
        // Both sides are cut like the worker's `cut`.
        if (!stored.isEmpty() && zoneEntry.value(QStringLiteral("hasName")).toBool()
            && cutCodePoints(zoneEntry.value(QStringLiteral("name")).toString()) != stored)
            return true;
        // A part that starts beyond the zone's LEDs drives nothing.
        const auto range = rangeOf(p);
        return (range.first > 0 || range.count > 0)
            && range.first >= zoneEntry.value(QStringLiteral("leds")).toInt();
    }
    return false; // not connected right now: kept, not judged
}

void LedSyncClient::relinkPlacement(const QString &device, int zone) {
    if (m_canvasState != QStringLiteral("ready"))
        return;
    const QString name = cutCodePoints(zoneNameFor(device, zone));
    if (name.isEmpty())
        return;
    auto next = m_canvasLocal;
    bool changed = false;
    for (qsizetype i = 0; i < next.size(); ++i) {
        auto p = next.at(i).toObject();
        if (!isPartOf(p, device, zone) || p.value(QStringLiteral("zone_name")).toString() == name)
            continue;
        p.insert(QStringLiteral("zone_name"), name);
        next.replace(i, p);
        changed = true;
    }
    if (changed)
        editCanvas(next);
}

QString LedSyncClient::zoneNameFor(const QString &device, int zone) const {
    for (const auto &value : m_devices) {
        const auto entry = value.toMap();
        if (entry.value(QStringLiteral("id")).toString() != device)
            continue;
        const auto zones = entry.value(QStringLiteral("zones")).toList();
        if (zone >= 0 && zone < zones.size()) {
            const auto zoneEntry = zones.at(zone).toMap();
            if (zoneEntry.value(QStringLiteral("hasName")).toBool())
                return zoneEntry.value(QStringLiteral("name")).toString();
        }
    }
    return {};
}

int LedSyncClient::zoneNameIndex(const QString &device, int zone) const {
    for (qsizetype i = 0; i < m_zoneNamesLocal.size(); ++i) {
        const auto entry = m_zoneNamesLocal.at(i).toObject();
        if (entry.value(QStringLiteral("device")).toString() == device
            && entry.value(QStringLiteral("zone")).toInt(-1) == zone)
            return int(i);
    }
    return -1;
}

bool LedSyncClient::isChannelNameStale(const QString &device, int zone) const {
    const int index = zoneNameIndex(device, zone);
    if (index < 0)
        return false;
    const auto stored = m_zoneNamesLocal.at(index).toObject().value(QStringLiteral("zone_name")).toString();
    const auto listed = zoneNameFor(device, zone);
    // Same rule as a placement's zone_name: "" (either side) is a wildcard.
    return !stored.isEmpty() && !listed.isEmpty() && cutCodePoints(listed) != stored;
}

QString LedSyncClient::channelName(const QString &device, int zone) const {
    const int index = zoneNameIndex(device, zone);
    if (index < 0 || isChannelNameStale(device, zone))
        return {};
    return m_zoneNamesLocal.at(index).toObject().value(QStringLiteral("name")).toString();
}

void LedSyncClient::setChannelName(const QString &device, int zone, const QString &name) {
    if (m_canvasState != QStringLiteral("ready") || !deviceIdPattern().match(device).hasMatch()
        || zone < 0 || zone > MaxZoneIndex)
        return;
    const auto cut = cutCodePoints(name.trimmed());
    const int index = zoneNameIndex(device, zone);
    auto next = m_zoneNamesLocal;
    if (cut.isEmpty()) {
        if (index < 0)
            return;
        next.removeAt(index);
    } else {
        // The listed zone's name ties the entry to this zone (staleness);
        // unknown (not listed): what the entry already carried.
        QString zoneName = cutCodePoints(zoneNameFor(device, zone));
        if (zoneName.isEmpty() && index >= 0)
            zoneName = m_zoneNamesLocal.at(index).toObject().value(QStringLiteral("zone_name")).toString();
        const QJsonObject entry{{QStringLiteral("device"), device},
                                {QStringLiteral("zone"), zone},
                                {QStringLiteral("zone_name"), zoneName},
                                {QStringLiteral("name"), cut}};
        if (index >= 0) {
            if (m_zoneNamesLocal.at(index).toObject() == entry)
                return;
            next.replace(index, entry);
        } else {
            if (next.size() >= MaxZoneNames) {
                setCanvasError(tr("At most %1 channels can be named.").arg(MaxZoneNames));
                return;
            }
            next.push_back(entry);
        }
    }
    m_zoneNamesLocal = next;
    m_canvasDirty = true;
    canvasEdited();
    setCanvasBusy(true);
    m_canvasDebounce.start();
}

void LedSyncClient::loadCanvas() {
    if ((m_inFlight && m_current.kind == Kind::CanvasGet) || hasQueued(Kind::CanvasGet))
        return;
    if (m_canvasState != QStringLiteral("ready"))
        setCanvasState(QStringLiteral("loading"));
    enqueue(Pending{Kind::CanvasGet, {}});
}

void LedSyncClient::setPlacement(const QString &device, int zone, int first, double x, double y,
                                 double w, double h, int rotation, bool reverse,
                                 const QString &layout) {
    if (m_canvasState != QStringLiteral("ready"))
        return;
    const int index = placementIndex(device, zone, first);
    const auto existing = index >= 0 ? m_canvasLocal.at(index).toObject() : QJsonObject{};
    // The zone name is the daemon's staleness check: the listed name when
    // known, otherwise whatever the placement already carried.
    QString zoneName = zoneNameFor(device, zone);
    if (zoneName.isEmpty())
        zoneName = existing.value(QStringLiteral("zone_name")).toString();
    const int count = existing.value(QStringLiteral("count")).toInt(0);
    const auto normalised =
        normalisedPlacement(device, zone, zoneName, existing.value(QStringLiteral("label")).toString(),
                            first, count, x, y, w, h, rotation, reverse, layout);
    if (!normalised)
        return;
    auto next = m_canvasLocal;
    if (index >= 0) {
        if (next.at(index).toObject() == *normalised)
            return;
        next.replace(index, *normalised);
    } else {
        if (next.size() >= MaxPlacements) {
            setCanvasError(tr("At most %1 channels and strips can be placed.").arg(MaxPlacements));
            return;
        }
        const PartRange range{first, count};
        for (const auto &value : m_canvasLocal) {
            const auto p = value.toObject();
            if (isPartOf(p, device, zone) && rangeOf(p).overlaps(range)) {
                setCanvasError(tr("Not placed: %1")
                                   .arg(conflictText({}, range, p.value(QStringLiteral("label")).toString(),
                                                     rangeOf(p))));
                return;
            }
        }
        next.push_back(*normalised);
    }
    editCanvas(next);
}

void LedSyncClient::setPartLabel(const QString &device, int zone, int first, const QString &label) {
    if (m_canvasState != QStringLiteral("ready"))
        return;
    const int index = placementIndex(device, zone, first);
    if (index < 0)
        return;
    auto p = m_canvasLocal.at(index).toObject();
    const auto cut = partLabel(label);
    if (p.value(QStringLiteral("label")).toString() == cut)
        return;
    p.insert(QStringLiteral("label"), cut);
    auto next = m_canvasLocal;
    next.replace(index, p);
    editCanvas(next);
}

QString LedSyncClient::validateParts(const QString &device, int zone, const QVariantList &parts) const {
    if (!deviceIdPattern().match(device).hasMatch() || zone < 0 || zone > MaxZoneIndex)
        return tr("This channel cannot be placed.");
    const int leds = zoneLeds(device, zone);
    QList<std::pair<QString, PartRange>> ranges;
    for (const auto &value : parts) {
        const auto part = value.toMap();
        bool firstOk = false;
        bool countOk = false;
        const int first = part.value(QStringLiteral("first"), 0).toInt(&firstOk);
        const int count = part.value(QStringLiteral("count"), 0).toInt(&countOk);
        const auto label = partLabel(part.value(QStringLiteral("label")).toString());
        if (!firstOk || !countOk || !validPartRange(first, count))
            return tr("%1 is outside the LEDs a strip can cover.").arg(label.isEmpty() ? tr("A strip") : label);
        if (leds >= 0 && first >= leds)
            return tr("%1 starts at LED %2, but the channel has only %3 LEDs.")
                .arg(label.isEmpty() ? tr("A strip") : label).arg(first + 1).arg(leds);
        if (leds >= 0 && count > 0 && qint64(first) + count > leds)
            return tr("%1 ends at LED %2, but the channel has only %3 LEDs.")
                .arg(label.isEmpty() ? tr("A strip") : label).arg(qint64(first) + count).arg(leds);
        const PartRange range{first, count};
        for (const auto &[otherLabel, other] : ranges) {
            if (other.overlaps(range))
                return conflictText(otherLabel, other, label, range);
        }
        ranges.push_back({label, range});
    }
    qsizetype others = 0;
    for (const auto &value : m_canvasLocal) {
        if (!isPartOf(value.toObject(), device, zone))
            ++others;
    }
    if (others + ranges.size() > MaxPlacements)
        return tr("At most %1 channels and strips can be placed; %2 are placed elsewhere.")
            .arg(MaxPlacements).arg(others);
    return {};
}

QString LedSyncClient::splitZone(const QString &device, int zone, const QVariantList &parts) {
    if (m_canvasState != QStringLiteral("ready"))
        return tr("The lighting layout has not been read yet.");
    const auto error = validateParts(device, zone, parts);
    if (!error.isEmpty())
        return error;

    // The zone's current parts by first, and where the zone sits in the
    // canvas order (its parts stay together there).
    QHash<int, QJsonObject> current;
    QJsonArray others;
    qsizetype insertAt = -1;
    QString storedName;
    for (const auto &value : m_canvasLocal) {
        const auto p = value.toObject();
        if (isPartOf(p, device, zone)) {
            current.insert(p.value(QStringLiteral("first")).toInt(0), p);
            if (insertAt < 0)
                insertAt = others.size();
            if (storedName.isEmpty())
                storedName = p.value(QStringLiteral("zone_name")).toString();
        } else {
            others.push_back(p);
        }
    }
    if (insertAt < 0)
        insertAt = others.size();
    QString zoneName = zoneNameFor(device, zone);
    if (zoneName.isEmpty())
        zoneName = storedName;

    // Sorted by first: new parts are placed below the part before them.
    QList<QVariantMap> sorted;
    for (const auto &value : parts)
        sorted.push_back(value.toMap());
    std::stable_sort(sorted.begin(), sorted.end(), [](const QVariantMap &a, const QVariantMap &b) {
        return a.value(QStringLiteral("first")).toInt() < b.value(QStringLiteral("first")).toInt();
    });

    QList<std::pair<double, double>> taken;
    for (const auto &value : others) {
        const auto p = value.toObject();
        taken.push_back({p.value(QStringLiteral("x")).toDouble(), p.value(QStringLiteral("y")).toDouble()});
    }
    for (const auto &p : std::as_const(current)) {
        if (std::any_of(sorted.cbegin(), sorted.cend(), [&](const QVariantMap &part) {
                return part.value(QStringLiteral("first")).toInt() == p.value(QStringLiteral("first")).toInt(0);
            }))
            taken.push_back({p.value(QStringLiteral("x")).toDouble(), p.value(QStringLiteral("y")).toDouble()});
    }
    const auto isTaken = [&taken](double x, double y) {
        return std::any_of(taken.cbegin(), taken.cend(), [&](const auto &xy) {
            return std::abs(xy.first - x) < 0.01 && std::abs(xy.second - y) < 0.01;
        });
    };

    QJsonArray zoneParts;
    std::optional<QJsonObject> previous;
    for (const auto &part : sorted) {
        const int first = part.value(QStringLiteral("first")).toInt();
        const int count = part.value(QStringLiteral("count")).toInt();
        const auto label = part.value(QStringLiteral("label")).toString();
        std::optional<QJsonObject> normalised;
        if (current.contains(first)) {
            const auto p = current.value(first);
            normalised = normalisedPlacement(
                device, zone, zoneName.isEmpty() ? p.value(QStringLiteral("zone_name")).toString() : zoneName,
                label, first, count, p.value(QStringLiteral("x")).toDouble(),
                p.value(QStringLiteral("y")).toDouble(), p.value(QStringLiteral("w")).toDouble(),
                p.value(QStringLiteral("h")).toDouble(), p.value(QStringLiteral("rotation")).toInt(),
                p.value(QStringLiteral("reverse")).toBool(), p.value(QStringLiteral("layout")).toString());
        } else {
            // A default strip rectangle, below the previous part (or the
            // zone's old placement), never exactly on top of another one.
            std::optional<QJsonObject> anchor = previous;
            if (!anchor && !current.isEmpty())
                anchor = current.value(current.keys().first());
            const double w = anchor ? anchor->value(QStringLiteral("w")).toDouble() : 0.4;
            const double h = anchor ? qMin(0.3, anchor->value(QStringLiteral("h")).toDouble()) : 0.06;
            const double startX = anchor ? anchor->value(QStringLiteral("x")).toDouble() : 0.3;
            const double startY = anchor ? anchor->value(QStringLiteral("y")).toDouble() + h + 0.02 : 0.1;
            double x = startX;
            double y = startY;
            for (int i = 0; i < 100; ++i) {
                const double spanY = qMax(0.01, 1.0 - h);
                const double spanX = qMax(0.01, 1.0 - w);
                y = rounded(std::fmod(startY + (i % 10) * (h + 0.03), spanY));
                x = rounded(std::fmod(startX + (i / 10) * 0.05, spanX));
                if (!isTaken(x, y))
                    break;
            }
            normalised = normalisedPlacement(device, zone, zoneName, label, first, count, x, y, w, h, 0,
                                             false, QStringLiteral("auto"));
        }
        if (!normalised)
            return tr("This channel cannot be placed.");
        taken.push_back({normalised->value(QStringLiteral("x")).toDouble(),
                         normalised->value(QStringLiteral("y")).toDouble()});
        previous = *normalised;
        zoneParts.push_back(*normalised);
    }

    QJsonArray next;
    for (qsizetype i = 0; i <= others.size(); ++i) {
        if (i == insertAt) {
            for (const auto &p : zoneParts)
                next.push_back(p);
        }
        if (i < others.size())
            next.push_back(others.at(i));
    }
    if (next != m_canvasLocal)
        editCanvas(next);
    return {};
}

void LedSyncClient::mergeZone(const QString &device, int zone) {
    if (m_canvasState != QStringLiteral("ready") || !isZoneSplit(device, zone))
        return;
    // The lowest part's geometry becomes the whole zone's, in its place in
    // the canvas order.
    qsizetype keep = -1;
    int lowestFirst = std::numeric_limits<int>::max();
    for (qsizetype i = 0; i < m_canvasLocal.size(); ++i) {
        const auto p = m_canvasLocal.at(i).toObject();
        if (isPartOf(p, device, zone) && rangeOf(p).first < lowestFirst) {
            lowestFirst = rangeOf(p).first;
            keep = i;
        }
    }
    if (keep < 0)
        return;
    auto whole = m_canvasLocal.at(keep).toObject();
    const auto name = zoneNameFor(device, zone);
    if (!name.isEmpty())
        whole.insert(QStringLiteral("zone_name"), cutCodePoints(name));
    whole.insert(QStringLiteral("label"), QString());
    whole.insert(QStringLiteral("first"), 0);
    whole.insert(QStringLiteral("count"), 0);
    QJsonArray next;
    bool placed = false;
    for (const auto &value : m_canvasLocal) {
        if (!isPartOf(value.toObject(), device, zone)) {
            next.push_back(value);
        } else if (!placed) {
            next.push_back(whole);
            placed = true;
        }
    }
    editCanvas(next);
}

void LedSyncClient::removePlacement(const QString &device, int zone, int first) {
    if (m_canvasState != QStringLiteral("ready"))
        return;
    const int index = placementIndex(device, zone, first);
    if (index < 0)
        return;
    auto next = m_canvasLocal;
    next.removeAt(index);
    editCanvas(next);
}

void LedSyncClient::resetCanvas() {
    if (m_canvasState != QStringLiteral("ready") || m_canvasLocal.isEmpty())
        return;
    editCanvas({});
    flushCanvas();
}

void LedSyncClient::editCanvas(QJsonArray placements) {
    m_canvasLocal = std::move(placements);
    m_canvasDirty = true;
    canvasEdited();
    setCanvasBusy(true);
    m_canvasDebounce.start();
}

void LedSyncClient::flushCanvas() {
    m_canvasDebounce.stop();
    if (!m_canvasDirty)
        return;
    m_canvasDirty = false;
    QJsonArray wire;
    for (const auto &value : m_canvasLocal)
        wire.push_back(wirePlacement(value.toObject()));
    QJsonObject canvas{{QStringLiteral("version"), 1}, {QStringLiteral("placements"), wire}};
    // A daemon older than zone names rejects the key (unknown field), so it
    // is sent only while there is a name; absent = no names.
    if (!m_zoneNamesLocal.isEmpty())
        canvas.insert(QStringLiteral("zone_names"), m_zoneNamesLocal);
    const QJsonObject params{{QStringLiteral("canvas"), canvas}};
    // The whole canvas is sent each time, so one queued write is enough:
    // a newer edit replaces the older queued one.
    for (auto &queued : m_queue) {
        if (queued.kind == Kind::CanvasSet) {
            queued.params = params;
            return;
        }
    }
    setCanvasBusy(true);
    enqueue(Pending{Kind::CanvasSet, params});
}

void LedSyncClient::identify(const QString &device, int zone, int first, int count) {
    if (!deviceIdPattern().match(device).hasMatch() || zone < 0 || zone > MaxZoneIndex
        || !validPartRange(first, count))
        return;
    // One identify waits at most; a second click replaces its target. A
    // whole zone sends no range (older daemons reject unknown fields).
    QJsonObject params{{QStringLiteral("device"), device}, {QStringLiteral("zone"), zone}};
    if (first != 0 || count != 0) {
        params.insert(QStringLiteral("first"), first);
        params.insert(QStringLiteral("count"), count);
    }
    for (auto &queued : m_queue) {
        if (queued.kind == Kind::Identify) {
            queued.params = params;
            return;
        }
    }
    enqueue(Pending{Kind::Identify, params});
}

void LedSyncClient::applyCanvasAnswer(Kind kind, const QJsonObject &result,
                                      const QJsonObject &params) {
    if (kind == Kind::Identify) {
        if (result.value(QStringLiteral("sent")).toBool(false)) {
            setCanvasError({});
            emit identifySent(params.value(QStringLiteral("device")).toString(),
                              params.value(QStringLiteral("zone")).toInt());
        } else {
            setCanvasError(tr("LED sync did not flash the channel. Is it connected to OpenRGB?"));
        }
        return;
    }
    const auto parsed = parsedCanvas(result);
    if (!parsed) {
        handleCanvasFailure(kind, QStringLiteral("invalid_response"), {});
        return;
    }
    m_canvasConfirmed = *parsed;
    m_zoneNamesConfirmed = parsedZoneNames(result.value(QStringLiteral("canvas")).toObject());
    if (kind == Kind::CanvasSet)
        setCanvasError({});
    else if (m_canvasState != QStringLiteral("ready") && m_canvasError.isEmpty())
        setCanvasError({});
    setCanvasState(QStringLiteral("ready"));
    settleCanvas();
}

// With no edit pending, the local view becomes the daemon's canvas.
void LedSyncClient::settleCanvas() {
    const bool pending = m_canvasDirty || hasQueued(Kind::CanvasSet)
        || (m_inFlight && m_current.kind == Kind::CanvasSet);
    // A value-equal answer (f32 round trip) changes nothing: no signal, so
    // a drag that started meanwhile is not disturbed.
    if (!pending
        && (!sameCanvas(m_canvasLocal, m_canvasConfirmed) || m_zoneNamesLocal != m_zoneNamesConfirmed)) {
        m_canvasLocal = m_canvasConfirmed;
        m_zoneNamesLocal = m_zoneNamesConfirmed;
        canvasEdited();
    }
    setCanvasBusy(pending);
}

// Keys first: a Repeater keyed on placementKeys has its delegates for the
// new set before their bindings re-read the placements.
void LedSyncClient::canvasEdited() {
    QStringList keys;
    keys.reserve(m_canvasLocal.size());
    for (const auto &value : m_canvasLocal) {
        const auto p = value.toObject();
        keys.push_back(placementKey(p.value(QStringLiteral("device")).toString(),
                                    p.value(QStringLiteral("zone")).toInt(-1),
                                    p.value(QStringLiteral("first")).toInt(0)));
    }
    if (keys != m_placementKeys) {
        m_placementKeys = keys;
        emit placementKeysChanged();
    }
    ++m_canvasRevision;
    emit canvasChanged();
}

bool LedSyncClient::writesPending() const {
    const bool currentIsWrite =
        m_inFlight && (m_current.kind == Kind::Set || m_current.kind == Kind::CanvasSet);
    return currentIsWrite || hasQueued(Kind::Set) || hasQueued(Kind::CanvasSet) || m_canvasDirty
        || !m_patch.isEmpty();
}

bool LedSyncClient::flushPending(int timeoutMilliseconds) {
    flush();
    if (!writesPending())
        return true;
    // Reads and identify queued ahead of the writes would only delay them.
    m_queue.removeIf([](const Pending &pending) {
        return pending.kind == Kind::Status || pending.kind == Kind::CanvasGet
            || pending.kind == Kind::Identify;
    });
    QEventLoop loop;
    QTimer deadline;
    deadline.setSingleShot(true);
    connect(&deadline, &QTimer::timeout, &loop, &QEventLoop::quit);
    // Answers settle busy/canvasBusy; the poll is a backstop for paths that
    // end a write without changing either flag.
    QTimer poll;
    poll.setInterval(20);
    connect(&poll, &QTimer::timeout, &loop, [this, &loop] {
        if (!writesPending())
            loop.quit();
    });
    deadline.start(qMax(0, timeoutMilliseconds));
    poll.start();
    loop.exec();
    return !writesPending();
}

void LedSyncClient::handleCanvasFailure(Kind kind, const QString &error, const QString &detail) {
    if (error == QStringLiteral("unknown_method")) {
        if (kind == Kind::Identify) {
            setCanvasError(tr("Identifying channels needs a newer wallpaper service."));
        } else {
            setCanvasState(QStringLiteral("unsupported"));
            setCanvasError({});
        }
        settleCanvas();
        return;
    }
    QString message;
    if (error == QStringLiteral("invalid_response")) {
        message = tr("The wallpaper service returned an invalid lighting layout answer.");
    } else if (kind == Kind::Identify) {
        message = detail.isEmpty()
            ? tr("The channel could not be identified (%1). LED sync needs to be connected to OpenRGB.").arg(error)
            : tr("The channel could not be identified: %1").arg(detail);
    } else if (kind == Kind::CanvasSet) {
        message = detail.isEmpty() ? tr("The lighting layout was not saved (%1).").arg(error)
                                   : tr("The lighting layout was not saved: %1").arg(detail);
    } else {
        message = detail.isEmpty() ? tr("The lighting layout could not be read (%1).").arg(error)
                                   : tr("The lighting layout could not be read: %1").arg(detail);
    }
    setCanvasError(message);
    if (kind == Kind::CanvasGet && m_canvasState == QStringLiteral("loading"))
        setCanvasState(QStringLiteral("failed"));
    // A rejected write falls back to the daemon's canvas.
    settleCanvas();
}

void LedSyncClient::setCanvasState(const QString &state) {
    if (m_canvasState == state)
        return;
    m_canvasState = state;
    emit canvasStateChanged();
}

void LedSyncClient::setCanvasBusy(bool busy) {
    if (m_canvasBusy == busy)
        return;
    m_canvasBusy = busy;
    emit canvasBusyChanged();
}

void LedSyncClient::setCanvasError(const QString &error) {
    if (m_canvasError == error)
        return;
    m_canvasError = error;
    emit canvasErrorChanged();
}
