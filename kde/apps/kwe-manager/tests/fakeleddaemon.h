// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLocalServer>
#include <QLocalSocket>
#include <QSet>
#include <QStringList>

#include <limits>

// Daemon stand-in for led.status / led.reprobe / settings.set {led}, shaped
// after docs/SUPERVISOR_API_V1.md "LED sync".
class FakeLedDaemon final : public QObject {
    Q_OBJECT
public:
    FakeLedDaemon() {
        connect(&m_server, &QLocalServer::newConnection, this, &FakeLedDaemon::onConnection);
        reset();
    }
    bool listen(const QString &path) { return m_server.listen(path); }
    void close() { m_server.close(); }

    void reset() {
        legacy = false;
        noSupervisor = false;
        led = QJsonObject{{QStringLiteral("enabled"), true},
                          {QStringLiteral("mode"), QStringLiteral("ambient")},
                          {QStringLiteral("brightness"), 100},
                          {QStringLiteral("rate_hz"), 10},
                          {QStringLiteral("disabled_devices"), QJsonArray{}}};
        state = QStringLiteral("server_absent");
        reason = QJsonValue::Null;
        paused = false;
        workerStatus = QJsonValue::Null;
        reprobeReply = {};
        sets.clear();
        statusCalls = 0;
        reprobeCalls = 0;
        canvas = QJsonArray{};
        noCanvas = false;
        rejectCanvas = false;
        identifyConnected = true;
        canvasSets.clear();
        canvasGets = 0;
        identifies.clear();
        canvasJitter = 0.0;
        noParts = false;
        zoneNames = QJsonArray{};
        noZoneNames = false;
        noWhite = false;
    }

    bool legacy = false;
    bool noSupervisor = false;
    QJsonObject led;
    QString state;
    QJsonValue reason;
    bool paused = false;
    QJsonValue workerStatus;
    // Overrides {accepted, action, reason, retry_after_ms}; empty = accepted.
    QJsonObject reprobeReply;
    QList<QJsonObject> sets;
    int statusCalls = 0;
    int reprobeCalls = 0;
    // Lighting canvas (led.canvas.get / led.canvas.set / led.identify).
    QJsonArray canvas;
    bool noCanvas = false;      // daemon from before the canvas: unknown_method
    bool rejectCanvas = false;  // every led.canvas.set fails with invalid_params
    bool identifyConnected = true;
    QList<QJsonObject> canvasSets;
    int canvasGets = 0;
    QList<QJsonObject> identifies;
    // Added to every x of a led.canvas.set answer: the f32 round trip.
    double canvasJitter = 0.0;
    // A daemon from before parts: label/first/count are unknown fields
    // (rejected) and never answered.
    bool noParts = false;
    // Canvas zone_names (user channel names).
    QJsonArray zoneNames;
    // A daemon from before zone names (release 18): `zone_names` is an
    // unknown field (rejected) and never answered.
    bool noZoneNames = false;
    // A daemon from before the white light hold: `white` and `white_devices`
    // are unknown fields. The default record above has neither (both are
    // optional to the manager), so loading it covers that daemon too.
    bool noWhite = false;

    QJsonObject canvasResult() const {
        QJsonObject value{{QStringLiteral("version"), 1}, {QStringLiteral("placements"), canvas}};
        if (!noZoneNames)
            value.insert(QStringLiteral("zone_names"), zoneNames);
        return QJsonObject{{QStringLiteral("canvas"), value}};
    }

    // The daemon contract's bounds; any violation rejects the whole canvas.
    QString validateCanvas(const QJsonObject &params) const {
        const auto value = params.value(QStringLiteral("canvas")).toObject();
        if (value.value(QStringLiteral("version")).toInt() != 1)
            return QStringLiteral("canvas.version must be 1");
        if (value.contains(QStringLiteral("zone_names"))) {
            if (noZoneNames)
                return QStringLiteral("unknown field `zone_names`");
            const auto names = value.value(QStringLiteral("zone_names")).toArray();
            if (names.size() > 256)
                return QStringLiteral("more than 256 zone names");
            QSet<QString> named;
            for (const auto &entry : names) {
                const auto n = entry.toObject();
                const auto length = n.value(QStringLiteral("name")).toString().toUcs4().size();
                if (length < 1 || length > 80)
                    return QStringLiteral("zone name: name must be 1..=80 chars");
                const auto key = n.value(QStringLiteral("device")).toString() + QLatin1Char('/')
                    + QString::number(n.value(QStringLiteral("zone")).toInt());
                if (named.contains(key))
                    return QStringLiteral("zone name: duplicate device/zone");
                named.insert(key);
            }
        }
        const auto placements = value.value(QStringLiteral("placements")).toArray();
        if (placements.size() > 256)
            return QStringLiteral("at most 256 placements");
        QSet<QString> seen;
        QList<std::pair<QString, std::pair<qint64, qint64>>> ranges;
        for (const auto &entry : placements) {
            const auto p = entry.toObject();
            const double x = p.value(QStringLiteral("x")).toDouble(-1);
            const double y = p.value(QStringLiteral("y")).toDouble(-1);
            const double w = p.value(QStringLiteral("w")).toDouble(-1);
            const double h = p.value(QStringLiteral("h")).toDouble(-1);
            if (x < 0 || y < 0 || w < 0.01 || h < 0.01 || x + w > 1.0 + 1e-9 || y + h > 1.0 + 1e-9)
                return QStringLiteral("rect out of bounds");
            const int rotation = p.value(QStringLiteral("rotation")).toInt(-1);
            if (rotation != 0 && rotation != 90 && rotation != 180 && rotation != 270)
                return QStringLiteral("bad rotation");
            const auto layout = p.value(QStringLiteral("layout")).toString();
            if (layout != QStringLiteral("auto") && layout != QStringLiteral("line")
                && layout != QStringLiteral("ring"))
                return QStringLiteral("bad layout");
            for (const auto &field : {QStringLiteral("label"), QStringLiteral("first"), QStringLiteral("count")}) {
                if (noParts && p.contains(field))
                    return QStringLiteral("unknown field `%1`").arg(field);
            }
            if (p.value(QStringLiteral("label")).toString().toUcs4().size() > 80)
                return QStringLiteral("label longer than 80 code points");
            const int first = p.value(QStringLiteral("first")).toInt(0);
            const int count = p.value(QStringLiteral("count")).toInt(0);
            if (first < 0 || first > 8191 || count < 0 || count > 8192)
                return QStringLiteral("first/count out of bounds");
            const auto zoneKey = p.value(QStringLiteral("device")).toString() + QLatin1Char('/')
                + QString::number(p.value(QStringLiteral("zone")).toInt());
            const auto key = zoneKey + QLatin1Char('/') + QString::number(first);
            if (seen.contains(key))
                return QStringLiteral("duplicate placement");
            seen.insert(key);
            // Parts of one zone never overlap; count 0 runs to infinity.
            const qint64 end = count == 0 ? std::numeric_limits<qint64>::max() : qint64(first) + count;
            for (const auto &[otherZone, range] : std::as_const(ranges)) {
                if (otherZone == zoneKey && first < range.second && range.first < end)
                    return QStringLiteral("parts of %1 overlap").arg(zoneKey);
            }
            ranges.push_back({zoneKey, {first, end}});
        }
        return {};
    }

    // The stored placement as a parts-aware daemon answers it: label,
    // first and count always present.
    QJsonObject stored(QJsonObject p) const {
        if (noParts)
            return p;
        p.insert(QStringLiteral("label"), p.value(QStringLiteral("label")).toString());
        p.insert(QStringLiteral("first"), p.value(QStringLiteral("first")).toInt(0));
        p.insert(QStringLiteral("count"), p.value(QStringLiteral("count")).toInt(0));
        return p;
    }

    QJsonObject status() const {
        return QJsonObject{{QStringLiteral("enabled"), led.value(QStringLiteral("enabled"))},
                           {QStringLiteral("state"), state},
                           {QStringLiteral("reason"), reason},
                           {QStringLiteral("paused"), paused},
                           {QStringLiteral("settings"), led},
                           {QStringLiteral("worker"), QJsonObject{}},
                           {QStringLiteral("worker_status"), workerStatus},
                           {QStringLiteral("tee"), QJsonObject{}}};
    }

private:
    QLocalServer m_server;

    // Daemon-side bounds; an out-of-bounds value rejects the whole request.
    static QString validate(const QJsonObject &patch) {
        static const QStringList fields{QStringLiteral("enabled"), QStringLiteral("mode"),
                                        QStringLiteral("brightness"), QStringLiteral("rate_hz"),
                                        QStringLiteral("disabled_devices"),
                                        QStringLiteral("off_when_display_off"),
                                        QStringLiteral("game_mode"),
                                        QStringLiteral("white"),
                                        QStringLiteral("white_devices"),
                                        QStringLiteral("white_temperature"),
                                        QStringLiteral("full_brightness")};
        if (patch.isEmpty())
            return QStringLiteral("settings.set needs at least one of ...");
        for (auto it = patch.begin(); it != patch.end(); ++it) {
            if (!fields.contains(it.key()))
                return QStringLiteral("unknown field `%1`").arg(it.key());
        }
        if (patch.contains(QStringLiteral("brightness")) &&
            patch.value(QStringLiteral("brightness")).toInt(-1) > 100)
            return QStringLiteral("led.brightness must be 0..=100");
        if (patch.contains(QStringLiteral("rate_hz"))) {
            const int rate = patch.value(QStringLiteral("rate_hz")).toInt(0);
            if (rate < 1 || rate > 20)
                return QStringLiteral("led.rate_hz must be 1..=20");
        }
        if (patch.value(QStringLiteral("disabled_devices")).toArray().size() > 128)
            return QStringLiteral("led.disabled_devices holds at most 128 ids");
        if (patch.value(QStringLiteral("white_devices")).toArray().size() > 32)
            return QStringLiteral("led.white_devices holds at most 32 ids");
        return {};
    }

    void onConnection() {
        auto *socket = m_server.nextPendingConnection();
        connect(socket, &QLocalSocket::readyRead, this, [this, socket] {
            const auto newline = socket->peek(64 * 1024).indexOf('\n');
            if (newline < 0)
                return;
            const auto request = QJsonDocument::fromJson(socket->read(newline + 1)).object();
            const auto method = request.value(QStringLiteral("method")).toString();
            const auto params = request.value(QStringLiteral("params")).toObject();
            QJsonObject result;
            bool ok = true;
            auto fail = [&](const QString &error, const QString &detail = {}) {
                ok = false;
                result = QJsonObject{{QStringLiteral("error"), error}};
                if (!detail.isEmpty())
                    result.insert(QStringLiteral("detail"), detail);
            };
            if (method == QStringLiteral("led.status") && !legacy) {
                ++statusCalls;
                if (noSupervisor)
                    fail(QStringLiteral("led_unavailable"));
                else
                    result = status();
            } else if (method == QStringLiteral("led.reprobe") && !legacy) {
                ++reprobeCalls;
                result = QJsonObject{{QStringLiteral("accepted"), true},
                                     {QStringLiteral("action"), QStringLiteral("reprobe")},
                                     {QStringLiteral("reason"), QJsonValue::Null},
                                     {QStringLiteral("retry_after_ms"), QJsonValue::Null}};
                for (auto it = reprobeReply.begin(); it != reprobeReply.end(); ++it)
                    result.insert(it.key(), it.value());
                result.insert(QStringLiteral("status"), status());
            } else if (method == QStringLiteral("led.canvas.get") && !legacy && !noCanvas) {
                ++canvasGets;
                result = canvasResult();
            } else if (method == QStringLiteral("led.canvas.set") && !legacy && !noCanvas) {
                canvasSets.push_back(params);
                const auto error = rejectCanvas ? QStringLiteral("rejected by test") : validateCanvas(params);
                if (!error.isEmpty()) {
                    fail(QStringLiteral("invalid_params"), error);
                } else {
                    canvas = {};
                    zoneNames = params.value(QStringLiteral("canvas")).toObject()
                                    .value(QStringLiteral("zone_names")).toArray();
                    for (const auto &entry : params.value(QStringLiteral("canvas")).toObject()
                                                 .value(QStringLiteral("placements")).toArray())
                        canvas.push_back(stored(entry.toObject()));
                    result = canvasResult();
                    if (canvasJitter != 0.0) {
                        QJsonArray jittered;
                        for (const auto &entry : canvas) {
                            auto p = entry.toObject();
                            p.insert(QStringLiteral("x"),
                                     p.value(QStringLiteral("x")).toDouble() + canvasJitter);
                            jittered.push_back(p);
                        }
                        result = QJsonObject{{QStringLiteral("canvas"),
                                              QJsonObject{{QStringLiteral("version"), 1},
                                                          {QStringLiteral("placements"), jittered}}}};
                    }
                }
            } else if (method == QStringLiteral("led.identify") && !legacy && !noCanvas) {
                identifies.push_back(params);
                if (noParts && (params.contains(QStringLiteral("first")) || params.contains(QStringLiteral("count"))))
                    fail(QStringLiteral("invalid_params"), QStringLiteral("unknown field `first`"));
                else if (!identifyConnected)
                    fail(QStringLiteral("led_not_connected"),
                         QStringLiteral("LED sync is not connected to OpenRGB"));
                else
                    result = QJsonObject{{QStringLiteral("sent"), true}};
            } else if (method == QStringLiteral("settings.set")) {
                sets.push_back(params);
                if (legacy) {
                    fail(QStringLiteral("invalid_params"), QStringLiteral("unknown field `led`"));
                } else {
                    const auto patch = params.value(QStringLiteral("led")).toObject();
                    auto error = validate(patch);
                    for (const auto &field : {QStringLiteral("white"), QStringLiteral("white_devices")}) {
                        if (noWhite && patch.contains(field))
                            error = QStringLiteral("unknown field `%1`").arg(field);
                    }
                    if (!error.isEmpty()) {
                        fail(QStringLiteral("invalid_params"), error);
                    } else {
                        for (auto it = patch.begin(); it != patch.end(); ++it)
                            led.insert(it.key(), it.value());
                        if (patch.contains(QStringLiteral("enabled")))
                            state = led.value(QStringLiteral("enabled")).toBool()
                                        ? QStringLiteral("starting")
                                        : QStringLiteral("disabled");
                        result = QJsonObject{{QStringLiteral("audio_output"), true},
                                             {QStringLiteral("pause_when_covered"), false},
                                             {QStringLiteral("pause_when_display_off"), false},
                                             {QStringLiteral("led"), led}};
                    }
                }
            } else {
                fail(QStringLiteral("unknown_method"));
            }
            socket->write(QJsonDocument(QJsonObject{
                              {QStringLiteral("version"), 1},
                              {QStringLiteral("id"), request.value(QStringLiteral("id"))},
                              {QStringLiteral("ok"), ok},
                              {QStringLiteral("result"), result},
                          }).toJson(QJsonDocument::Compact) + '\n');
            socket->flush();
        });
    }
};
