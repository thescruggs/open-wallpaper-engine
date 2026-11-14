// SPDX-License-Identifier: GPL-3.0-or-later
#include "../src/ledsyncclient.h"

#include <QElapsedTimer>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLocalServer>
#include <QLocalSocket>
#include <QSet>
#include <QSignalSpy>
#include <QTemporaryDir>
#include <QtTest>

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

    QJsonObject canvasResult() const {
        return QJsonObject{{QStringLiteral("canvas"),
                            QJsonObject{{QStringLiteral("version"), 1},
                                        {QStringLiteral("placements"), canvas}}}};
    }

    // The daemon contract's bounds; any violation rejects the whole canvas.
    QString validateCanvas(const QJsonObject &params) const {
        const auto value = params.value(QStringLiteral("canvas")).toObject();
        if (value.value(QStringLiteral("version")).toInt() != 1)
            return QStringLiteral("canvas.version must be 1");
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
                                        QStringLiteral("disabled_devices")};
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
                    const auto error = validate(patch);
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

namespace {
QJsonObject device(const QString &id, const QString &name, const QString &vendor, int leds) {
    return QJsonObject{{QStringLiteral("id"), id},
                       {QStringLiteral("name"), name},
                       {QStringLiteral("vendor"), vendor},
                       {QStringLiteral("serial"), QString()},
                       {QStringLiteral("location"), QString()},
                       {QStringLiteral("type"), 5},
                       {QStringLiteral("leds"), leds},
                       {QStringLiteral("enabled"), true},
                       {QStringLiteral("controlled"), true},
                       {QStringLiteral("zones"), QJsonArray{}},
                       {QStringLiteral("zones_truncated"), false}};
}

QJsonObject zone(const QString &name, const QString &type, int leds, int ledsMin, int ledsMax) {
    QJsonObject z{{QStringLiteral("type"), type}, {QStringLiteral("leds"), leds}};
    if (!name.isEmpty())
        z.insert(QStringLiteral("name"), name);
    if (ledsMin >= 0)
        z.insert(QStringLiteral("leds_min"), ledsMin);
    if (ledsMax >= 0)
        z.insert(QStringLiteral("leds_max"), ledsMax);
    return z;
}

QJsonObject placementJson(const QString &device, int zone, const QString &zoneName, double x,
                          double y, double w, double h, int rotation = 0, bool reverse = false,
                          const QString &layout = QStringLiteral("auto")) {
    return QJsonObject{{QStringLiteral("device"), device}, {QStringLiteral("zone"), zone},
                       {QStringLiteral("zone_name"), zoneName}, {QStringLiteral("x"), x},
                       {QStringLiteral("y"), y}, {QStringLiteral("w"), w},
                       {QStringLiteral("h"), h}, {QStringLiteral("rotation"), rotation},
                       {QStringLiteral("reverse"), reverse}, {QStringLiteral("layout"), layout}};
}

QJsonObject partJson(const QString &device, int zone, const QString &zoneName, const QString &label,
                     int first, int count, double x, double y, double w, double h, int rotation = 0,
                     bool reverse = false, const QString &layout = QStringLiteral("auto")) {
    auto p = placementJson(device, zone, zoneName, x, y, w, h, rotation, reverse, layout);
    p.insert(QStringLiteral("label"), label);
    p.insert(QStringLiteral("first"), first);
    p.insert(QStringLiteral("count"), count);
    return p;
}

// The user's ARGB hub: one device, four channels (zones).
QJsonObject hubDevice() {
    auto hub = device(QStringLiteral("0123456789abcdef"), QStringLiteral("ARGB Hub"), QString(), 75);
    hub.insert(QStringLiteral("zones"),
               QJsonArray{zone(QStringLiteral("Channel A1"), QStringLiteral("linear"), 19, 0, 120),
                          zone(QStringLiteral("Channel A2"), QStringLiteral("linear"), 10, 0, 120),
                          zone(QStringLiteral("Channel B7"), QStringLiteral("linear"), 28, 0, 120),
                          zone(QStringLiteral("Channel B8"), QStringLiteral("linear"), 18, 0, 120)});
    return hub;
}

QJsonObject workerStatus(const QString &state, const QJsonArray &devices, bool truncated,
                         int deviceCount, bool audioFresh) {
    return QJsonObject{
        {QStringLiteral("version"), 1},
        {QStringLiteral("type"), QStringLiteral("led_status")},
        {QStringLiteral("seq"), 3},
        {QStringLiteral("state"), state},
        {QStringLiteral("reason"), QJsonValue::Null},
        {QStringLiteral("server"),
         QJsonObject{{QStringLiteral("port"), 6742},
                     {QStringLiteral("reachable"), state == QStringLiteral("active")},
                     {QStringLiteral("protocol"), 4},
                     {QStringLiteral("server_protocol"), 5}}},
        {QStringLiteral("audio"),
         QJsonObject{{QStringLiteral("fresh"), audioFresh},
                     {QStringLiteral("bands"), audioFresh ? QJsonValue(32) : QJsonValue()}}},
        {QStringLiteral("device_count"), deviceCount},
        {QStringLiteral("devices"), devices},
        {QStringLiteral("devices_truncated"), truncated},
    };
}

const QString KeyboardId = QStringLiteral("9d0c2b7e5a1f3c44");
const QString StripId = QStringLiteral("0123456789abcdef");
} // namespace

class LedSyncClientTest final : public QObject {
    Q_OBJECT

private slots:
    void initTestCase() {
        QVERIFY(m_root.isValid());
        m_socketPath = m_root.path() + QStringLiteral("/daemon.sock");
        QVERIFY(m_daemon.listen(m_socketPath));
    }

    void init() { m_daemon.reset(); }

    void startsLoadingAndReadsServerAbsent() {
        LedSyncClient client(m_socketPath);
        QCOMPARE(client.support(), QStringLiteral("loading"));
        // No request until the page asks (polling is page-driven).
        QTest::qWait(50);
        QCOMPARE(m_daemon.statusCalls, 0);
        client.refresh();
        QTRY_COMPARE(client.support(), QStringLiteral("ready"));
        QCOMPARE(client.state(), QStringLiteral("server_absent"));
        QCOMPARE(client.reason(), QString());
        QVERIFY(!client.hasWorkerStatus());
        QVERIFY(client.devices().isEmpty());
        QVERIFY(client.enabled());
        QCOMPARE(client.mode(), QStringLiteral("ambient"));
        QCOMPARE(client.brightness(), 100);
        QCOMPARE(client.rateHz(), 10);
        QVERIFY(client.errorMessage().isEmpty());
    }

    void parsesEveryDaemonState_data() {
        QTest::addColumn<QString>("state");
        QTest::addColumn<QString>("reason");
        QTest::addColumn<bool>("paused");
        QTest::newRow("disabled") << "disabled" << QString() << false;
        QTest::newRow("not_installed") << "worker_unavailable" << "not_installed" << false;
        QTest::newRow("not_configured") << "worker_unavailable" << "not_configured" << false;
        QTest::newRow("budget") << "worker_unavailable" << "restart_budget_exhausted" << false;
        QTest::newRow("starting") << "starting" << QString() << false;
        QTest::newRow("restarting") << "starting" << "restarting" << false;
        QTest::newRow("worker_stopping") << "starting" << "worker_stopping" << false;
        QTest::newRow("connecting") << "connecting" << QString() << false;
        QTest::newRow("server_absent") << "server_absent" << QString() << false;
        QTest::newRow("active") << "active" << QString() << false;
        QTest::newRow("active_waiting") << "active" << "waiting_for_source" << false;
        QTest::newRow("off_paused") << "off" << "paused" << true;
        QTest::newRow("off_user") << "off" << QString() << false;
        QTest::newRow("degraded") << "degraded" << "timeout" << false;
        QTest::newRow("unresponsive") << "degraded" << "worker_unresponsive" << false;
    }

    void parsesEveryDaemonState() {
        QFETCH(QString, state);
        QFETCH(QString, reason);
        QFETCH(bool, paused);
        m_daemon.state = state;
        m_daemon.reason = reason.isEmpty() ? QJsonValue(QJsonValue::Null) : QJsonValue(reason);
        m_daemon.paused = paused;
        LedSyncClient client(m_socketPath);
        client.refresh();
        QTRY_COMPARE(client.support(), QStringLiteral("ready"));
        QCOMPARE(client.state(), state);
        QCOMPARE(client.reason(), reason);
        QCOMPARE(client.paused(), paused);
    }

    // Review fixes C2 (R7): the daemon reports the raw pause verdict in
    // `paused` whatever the mode; mode Off chosen by the user is `off` with
    // a null reason and must not read as "Paused".
    void offWhilePausedVerdictIsTheUsersModeOff() {
        m_daemon.state = QStringLiteral("off");
        m_daemon.reason = QJsonValue(QJsonValue::Null);
        m_daemon.paused = true;
        m_daemon.led.insert(QStringLiteral("mode"), QStringLiteral("off"));
        LedSyncClient client(m_socketPath);
        client.refresh();
        QTRY_COMPARE(client.state(), QStringLiteral("off"));
        QVERIFY(client.paused());
        QVERIFY(!client.showsPaused());
        // The pause policy holding a lighting mode off: "Paused".
        m_daemon.reason = QStringLiteral("paused");
        m_daemon.led.insert(QStringLiteral("mode"), QStringLiteral("ambient"));
        client.refresh();
        QTRY_COMPARE(client.reason(), QStringLiteral("paused"));
        QVERIFY(client.showsPaused());
    }

    // Review fixes C2 (R1): the hint tells "nothing is playing" (fresh and
    // silent frames) from "no audio is reaching LED sync" (no fresh frames),
    // and is shown only while connected in an audio mode.
    void audioHintTellsSilenceFromMissingAudio_data() {
        QTest::addColumn<QString>("mode");
        QTest::addColumn<QString>("state");
        QTest::addColumn<bool>("fresh");
        QTest::addColumn<bool>("silent");
        QTest::addColumn<QString>("hint");
        QTest::newRow("spectrum no frames") << "spectrum" << "active" << false << false << "no_audio";
        QTest::newRow("spectrum silence") << "spectrum" << "active" << true << true << "nothing_playing";
        QTest::newRow("spectrum playing") << "spectrum" << "active" << true << false << "";
        QTest::newRow("pulse silence") << "ambient+pulse" << "active" << true << true << "nothing_playing";
        QTest::newRow("pulse no frames") << "ambient+pulse" << "active" << false << false << "no_audio";
        QTest::newRow("ambient never") << "ambient" << "active" << false << false << "";
        QTest::newRow("not connected") << "spectrum" << "server_absent" << false << false << "";
        QTest::newRow("degraded") << "spectrum" << "degraded" << false << false << "";
        QTest::newRow("paused off") << "spectrum" << "off" << false << false << "";
    }

    void audioHintTellsSilenceFromMissingAudio() {
        QFETCH(QString, mode);
        QFETCH(QString, state);
        QFETCH(bool, fresh);
        QFETCH(bool, silent);
        QFETCH(QString, hint);
        m_daemon.state = state;
        m_daemon.led.insert(QStringLiteral("mode"), mode);
        auto line = workerStatus(state, QJsonArray{}, false, 1, fresh);
        auto audio = line.value(QStringLiteral("audio")).toObject();
        audio.insert(QStringLiteral("silent"), silent);
        line.insert(QStringLiteral("audio"), audio);
        m_daemon.workerStatus = line;
        LedSyncClient client(m_socketPath);
        QSignalSpy hintChanged(&client, &LedSyncClient::audioHintChanged);
        client.refresh();
        QTRY_COMPARE(client.state(), state);
        QCOMPARE(client.audioFresh(), fresh);
        QCOMPARE(client.audioSilent(), silent);
        QCOMPARE(client.audioHint(), hint);
        QVERIFY(hintChanged.count() > 0);
        // Turning LED sync off clears the hint.
        if (!hint.isEmpty()) {
            client.setEnabled(false);
            QCOMPARE(client.audioHint(), QString());
        }
    }

    void activeWithTwoDevices() {
        m_daemon.state = QStringLiteral("active");
        m_daemon.led.insert(QStringLiteral("disabled_devices"), QJsonArray{StripId});
        m_daemon.workerStatus = workerStatus(
            QStringLiteral("active"),
            QJsonArray{device(KeyboardId, QStringLiteral("Keyboard"), QStringLiteral("Vendor A"), 104),
                       device(StripId, QStringLiteral("Strip"), QString(), 30)},
            false, 2, false);
        LedSyncClient client(m_socketPath);
        client.refresh();
        QTRY_COMPARE(client.state(), QStringLiteral("active"));
        QVERIFY(client.hasWorkerStatus());
        QCOMPARE(client.protocolVersion(), 4);
        QCOMPARE(client.sdkPort(), 6742);
        QCOMPARE(client.deviceCount(), 2);
        QCOMPARE(client.drivenCount(), -1); // not reported by this worker line
        QVERIFY(!client.devicesTruncated());
        QVERIFY(!client.audioFresh());
        const auto devices = client.devices();
        QCOMPARE(devices.size(), 2);
        const auto first = devices.at(0).toMap();
        QCOMPARE(first.value(QStringLiteral("id")).toString(), KeyboardId);
        QCOMPARE(first.value(QStringLiteral("name")).toString(), QStringLiteral("Keyboard"));
        QCOMPARE(first.value(QStringLiteral("vendor")).toString(), QStringLiteral("Vendor A"));
        QCOMPARE(first.value(QStringLiteral("leds")).toInt(), 104);
        QCOMPARE(devices.at(1).toMap().value(QStringLiteral("vendor")).toString(), QString());
        QVERIFY(client.isDeviceEnabled(KeyboardId));
        QVERIFY(!client.isDeviceEnabled(StripId));
    }

    void drivenCountIsTheWorkersExactNumber() {
        m_daemon.state = QStringLiteral("active");
        auto line = workerStatus(
            QStringLiteral("active"),
            QJsonArray{device(KeyboardId, QStringLiteral("Keyboard"), QString(), 104),
                       device(StripId, QStringLiteral("Strip"), QString(), 30)},
            false, 2, false);
        line.insert(QStringLiteral("driven_count"), 1);
        m_daemon.workerStatus = line;
        LedSyncClient client(m_socketPath);
        client.refresh();
        QTRY_COMPARE(client.drivenCount(), 1);
        QCOMPARE(client.deviceCount(), 2);
        // Waiting for a source: connected, nothing driven.
        m_daemon.reason = QStringLiteral("waiting_for_source");
        line.insert(QStringLiteral("driven_count"), 0);
        line.insert(QStringLiteral("reason"), QStringLiteral("waiting_for_source"));
        m_daemon.workerStatus = line;
        client.refresh();
        QTRY_COMPARE(client.reason(), QStringLiteral("waiting_for_source"));
        QCOMPARE(client.drivenCount(), 0);
    }

    void truncatedDeviceListIsFlagged() {
        m_daemon.state = QStringLiteral("active");
        QJsonArray devices;
        for (int i = 0; i < 32; ++i)
            devices.push_back(device(QStringLiteral("%1").arg(i, 16, 16, QLatin1Char('0')),
                                     QStringLiteral("Device %1").arg(i), QString(), 1));
        m_daemon.workerStatus = workerStatus(QStringLiteral("active"), devices, true, 40, true);
        LedSyncClient client(m_socketPath);
        client.refresh();
        QTRY_COMPARE(client.devices().size(), 32);
        QVERIFY(client.devicesTruncated());
        QCOMPARE(client.deviceCount(), 40);
        QVERIFY(client.audioFresh());
    }

    void writesOnlyTheChangedFields() {
        LedSyncClient client(m_socketPath);
        client.refresh();
        QTRY_COMPARE(client.support(), QStringLiteral("ready"));

        client.setMode(QStringLiteral("spectrum"));
        // Optimistic, then authoritative.
        QCOMPARE(client.mode(), QStringLiteral("spectrum"));
        QTRY_COMPARE(m_daemon.sets.size(), 1);
        QCOMPARE(m_daemon.sets.at(0),
                 (QJsonObject{{QStringLiteral("led"),
                               QJsonObject{{QStringLiteral("mode"), QStringLiteral("spectrum")}}}}));
        QTRY_VERIFY(!client.busy());
        QCOMPARE(client.mode(), QStringLiteral("spectrum"));
        QCOMPARE(m_daemon.led.value(QStringLiteral("brightness")).toInt(), 100);

        client.setEnabled(false);
        QTRY_COMPARE(m_daemon.sets.size(), 2);
        QCOMPARE(m_daemon.sets.at(1).value(QStringLiteral("led")).toObject(),
                 (QJsonObject{{QStringLiteral("enabled"), false}}));
        QTRY_COMPARE(client.state(), QStringLiteral("disabled"));
        QVERIFY(!client.enabled());
        QVERIFY(client.errorMessage().isEmpty());

        client.setMode(QStringLiteral("rainbow")); // not a mode: ignored
        QTest::qWait(LedSyncClient::DebounceMilliseconds + 100);
        QCOMPARE(m_daemon.sets.size(), 2);
    }

    void sliderDragIsDebouncedIntoOneWrite() {
        LedSyncClient client(m_socketPath);
        client.refresh();
        QTRY_COMPARE(client.support(), QStringLiteral("ready"));
        for (int value = 100; value >= 40; value -= 5) {
            client.setBrightness(value);
            QTest::qWait(10);
        }
        client.setRateHz(15);
        QCOMPARE(client.brightness(), 40);
        QCOMPARE(m_daemon.sets.size(), 0);
        QTRY_COMPARE(m_daemon.sets.size(), 1);
        QCOMPARE(m_daemon.sets.at(0).value(QStringLiteral("led")).toObject(),
                 (QJsonObject{{QStringLiteral("brightness"), 40}, {QStringLiteral("rate_hz"), 15}}));
        QTRY_VERIFY(!client.busy());
        QCOMPARE(client.brightness(), 40);
        QCOMPARE(client.rateHz(), 15);
        // Clamped to the documented bounds before sending.
        client.setRateHz(99);
        client.flush();
        QTRY_COMPARE(m_daemon.sets.size(), 2);
        QCOMPARE(m_daemon.sets.at(1).value(QStringLiteral("led")).toObject(),
                 (QJsonObject{{QStringLiteral("rate_hz"), 20}}));
    }

    void deviceToggleReplacesTheWholeListKeepingUnknownIds() {
        const QString absentId = QStringLiteral("ffffffffffffffff");
        m_daemon.state = QStringLiteral("active");
        m_daemon.led.insert(QStringLiteral("disabled_devices"), QJsonArray{absentId});
        m_daemon.workerStatus = workerStatus(
            QStringLiteral("active"),
            QJsonArray{device(KeyboardId, QStringLiteral("Keyboard"), QString(), 104)}, false, 1, false);
        LedSyncClient client(m_socketPath);
        client.refresh();
        QTRY_COMPARE(client.devices().size(), 1);

        client.setDeviceEnabled(KeyboardId, false);
        QTRY_COMPARE(m_daemon.sets.size(), 1);
        QCOMPARE(m_daemon.sets.at(0).value(QStringLiteral("led")).toObject(),
                 (QJsonObject{{QStringLiteral("disabled_devices"), QJsonArray{KeyboardId, absentId}}}));
        QTRY_VERIFY(!client.busy());
        QVERIFY(!client.isDeviceEnabled(KeyboardId));

        client.setDeviceEnabled(KeyboardId, true);
        QTRY_COMPARE(m_daemon.sets.size(), 2);
        QCOMPARE(m_daemon.sets.at(1).value(QStringLiteral("led")).toObject(),
                 (QJsonObject{{QStringLiteral("disabled_devices"), QJsonArray{absentId}}}));

        client.setDeviceEnabled(QStringLiteral("NOT-AN-ID"), false); // ignored
        QTest::qWait(LedSyncClient::DebounceMilliseconds + 100);
        QCOMPARE(m_daemon.sets.size(), 2);
    }

    void rejectedValueIsSurfacedAndRevertsToTheDaemonRecord() {
        m_daemon.led.insert(QStringLiteral("disabled_devices"), [] {
            QJsonArray ids;
            for (int i = 0; i < 128; ++i)
                ids.push_back(QStringLiteral("%1").arg(i + 1, 16, 16, QLatin1Char('0')));
            return ids;
        }());
        LedSyncClient client(m_socketPath);
        client.refresh();
        QTRY_COMPARE(client.support(), QStringLiteral("ready"));
        QCOMPARE(client.disabledDevices().size(), 128);

        // The 129th id exceeds the daemon's bound: the whole patch is refused.
        client.setDeviceEnabled(KeyboardId, false);
        QCOMPARE(client.disabledDevices().size(), 129);
        QTRY_VERIFY(!client.errorMessage().isEmpty());
        QVERIFY(client.errorMessage().contains(QStringLiteral("at most 128")));
        QTRY_COMPARE(client.disabledDevices().size(), 128);
        QVERIFY(client.isDeviceEnabled(KeyboardId));
        QCOMPARE(m_daemon.led.value(QStringLiteral("disabled_devices")).toArray().size(), 128);
        QCOMPARE(client.support(), QStringLiteral("ready"));
    }

    void reprobeAcceptedThenRateLimited() {
        LedSyncClient client(m_socketPath);
        client.refresh();
        QTRY_COMPARE(client.support(), QStringLiteral("ready"));
        QVERIFY(client.canReprobe());

        client.reprobe();
        QVERIFY(!client.canReprobe());
        QTRY_COMPARE(m_daemon.reprobeCalls, 1);
        // Our own 2 s cooldown matches the daemon's limit: a second click
        // during it sends nothing.
        QTest::qWait(100);
        QVERIFY(!client.canReprobe());
        client.reprobe();
        QTest::qWait(100);
        QCOMPARE(m_daemon.reprobeCalls, 1);
        // The follow-up status poll picks up the new state.
        const int before = m_daemon.statusCalls;
        QTRY_VERIFY(m_daemon.statusCalls > before);
        QTRY_VERIFY_WITH_TIMEOUT(client.canReprobe(), LedSyncClient::ReprobeCooldownMilliseconds + 1000);

        // The daemon says rate_limited (e.g. another manager clicked): the
        // button is disabled for retry_after_ms, no error is shown.
        m_daemon.reprobeReply = QJsonObject{{QStringLiteral("accepted"), false},
                                            {QStringLiteral("action"), QJsonValue::Null},
                                            {QStringLiteral("reason"), QStringLiteral("rate_limited")},
                                            {QStringLiteral("retry_after_ms"), 600}};
        client.reprobe();
        QTRY_COMPARE(m_daemon.reprobeCalls, 2);
        QTest::qWait(150);
        QVERIFY(!client.canReprobe());
        QVERIFY(client.errorMessage().isEmpty());
        QTRY_VERIFY_WITH_TIMEOUT(client.canReprobe(), 1500);
    }

    void reprobeWhileRestartingHonoursRetryAfter() {
        LedSyncClient client(m_socketPath);
        client.refresh();
        QTRY_COMPARE(client.support(), QStringLiteral("ready"));
        // The daemon names the wait (review fixes B): the button stays
        // disabled for retry_after_ms, not the old fixed 1 s.
        m_daemon.reprobeReply = QJsonObject{{QStringLiteral("accepted"), false},
                                            {QStringLiteral("action"), QJsonValue::Null},
                                            {QStringLiteral("reason"), QStringLiteral("worker_restarting")},
                                            {QStringLiteral("retry_after_ms"), 2500}};
        client.reprobe();
        QTRY_COMPARE(m_daemon.reprobeCalls, 1);
        QTest::qWait(1500);
        QVERIFY2(!client.canReprobe(), "still inside retry_after_ms");
        QVERIFY(client.errorMessage().isEmpty());
        QTRY_VERIFY_WITH_TIMEOUT(client.canReprobe(), 2500);

        // An older daemon without the field: the 1 s fallback.
        m_daemon.reprobeReply = QJsonObject{{QStringLiteral("accepted"), false},
                                            {QStringLiteral("action"), QJsonValue::Null},
                                            {QStringLiteral("reason"), QStringLiteral("worker_restarting")},
                                            {QStringLiteral("retry_after_ms"), QJsonValue::Null}};
        client.reprobe();
        QTRY_COMPARE(m_daemon.reprobeCalls, 2);
        QTest::qWait(150);
        QVERIFY(!client.canReprobe());
        QTRY_VERIFY_WITH_TIMEOUT(client.canReprobe(), 1500);
    }

    void olderDaemonWithoutLedSupport() {
        m_daemon.legacy = true;
        LedSyncClient client(m_socketPath);
        client.refresh();
        QTRY_COMPARE(client.support(), QStringLiteral("unsupported"));
        QVERIFY(client.errorMessage().isEmpty());
        client.reprobe();
        QTRY_VERIFY(client.canReprobe());
        QCOMPARE(client.support(), QStringLiteral("unsupported"));
    }

    void daemonWithoutSupervisor() {
        m_daemon.noSupervisor = true;
        LedSyncClient client(m_socketPath);
        client.refresh();
        QTRY_COMPARE(client.support(), QStringLiteral("unavailable"));
    }

    void unreachableDaemonThenRecovery() {
        QTemporaryDir dir;
        const QString path = dir.path() + QStringLiteral("/absent.sock");
        LedSyncClient client(path);
        client.refresh();
        QTRY_COMPARE(client.support(), QStringLiteral("unreachable"));
        QVERIFY(!client.errorMessage().isEmpty());
        // An edit while unreachable is not applied: the control returns to
        // the last confirmed value and the error stays visible.
        client.setEnabled(false);
        QTRY_VERIFY(client.enabled());
        QVERIFY(!client.busy());

        FakeLedDaemon late;
        QVERIFY(late.listen(path));
        client.refresh();
        QTRY_COMPARE(client.support(), QStringLiteral("ready"));
        QVERIFY(client.errorMessage().isEmpty());
        QCOMPARE(client.state(), QStringLiteral("server_absent"));
    }

    // ---- Lighting canvas -------------------------------------------------

    void zonesAreParsedWithOptionalFields() {
        m_daemon.state = QStringLiteral("active");
        auto strip = device(StripId, QStringLiteral("Strip"), QString(), 50);
        auto matrix = zone(QStringLiteral("Keys"), QStringLiteral("matrix"), 104, -1, -1);
        matrix.insert(QStringLiteral("matrix"), QJsonArray{6, 22});
        strip.insert(QStringLiteral("zones"),
                     QJsonArray{zone(QStringLiteral("Channel A1"), QStringLiteral("linear"), 30, 0, 120),
                                zone(QString(), QStringLiteral("single"), 1, -1, -1), matrix});
        m_daemon.workerStatus = workerStatus(QStringLiteral("active"), QJsonArray{strip}, false, 1, false);
        LedSyncClient client(m_socketPath);
        client.refresh();
        QTRY_COMPARE(client.devices().size(), 1);
        const auto zones = client.devices().at(0).toMap().value(QStringLiteral("zones")).toList();
        QCOMPARE(zones.size(), 3);
        const auto a1 = zones.at(0).toMap();
        QCOMPARE(a1.value(QStringLiteral("index")).toInt(), 0);
        QCOMPARE(a1.value(QStringLiteral("name")).toString(), QStringLiteral("Channel A1"));
        QVERIFY(a1.value(QStringLiteral("hasName")).toBool());
        QCOMPARE(a1.value(QStringLiteral("kind")).toString(), QStringLiteral("linear"));
        QCOMPARE(a1.value(QStringLiteral("leds")).toInt(), 30);
        QCOMPARE(a1.value(QStringLiteral("ledsMin")).toInt(), 0);
        QCOMPARE(a1.value(QStringLiteral("ledsMax")).toInt(), 120);
        // Older daemon: no name, no min/max.
        const auto unnamed = zones.at(1).toMap();
        QVERIFY(!unnamed.value(QStringLiteral("hasName")).toBool());
        QCOMPARE(unnamed.value(QStringLiteral("name")).toString(), QStringLiteral("Zone 2"));
        QCOMPARE(unnamed.value(QStringLiteral("ledsMin")).toInt(), 1);
        QCOMPARE(unnamed.value(QStringLiteral("ledsMax")).toInt(), 1);
        const auto keys = zones.at(2).toMap();
        QCOMPARE(keys.value(QStringLiteral("kind")).toString(), QStringLiteral("matrix"));
        QCOMPARE(keys.value(QStringLiteral("matrixHeight")).toInt(), 6);
        QCOMPARE(keys.value(QStringLiteral("matrixWidth")).toInt(), 22);
    }

    void canvasLoadsAndEditsWaitForIt() {
        m_daemon.canvas = QJsonArray{placementJson(StripId, 0, QStringLiteral("Channel A1"), 0.0, 0.9, 1.0, 0.1, 90, true, QStringLiteral("line"))};
        LedSyncClient client(m_socketPath);
        QCOMPARE(client.canvasState(), QStringLiteral("idle"));
        // Not loaded yet: an edit would replace a canvas never seen.
        client.setPlacement(KeyboardId, 0, 0, 0, 0, 0.5, 0.5, 0, false, QStringLiteral("auto"));
        client.flushCanvas();
        QVERIFY(client.placements().isEmpty());
        client.loadCanvas();
        QCOMPARE(client.canvasState(), QStringLiteral("loading"));
        QTRY_COMPARE(client.canvasState(), QStringLiteral("ready"));
        QCOMPARE(m_daemon.canvasSets.size(), 0);
        QCOMPARE(client.placements().size(), 1);
        const auto p = client.placements().at(0).toMap();
        QCOMPARE(p.value(QStringLiteral("device")).toString(), StripId);
        QCOMPARE(p.value(QStringLiteral("zone")).toInt(), 0);
        QCOMPARE(p.value(QStringLiteral("zoneName")).toString(), QStringLiteral("Channel A1"));
        QCOMPARE(p.value(QStringLiteral("y")).toDouble(), 0.9);
        QCOMPARE(p.value(QStringLiteral("rotation")).toInt(), 90);
        QVERIFY(p.value(QStringLiteral("reverse")).toBool());
        QCOMPARE(p.value(QStringLiteral("layout")).toString(), QStringLiteral("line"));
        QVERIFY(client.isPlaced(StripId, 0, 0));
        QVERIFY(!client.isPlaced(StripId, 1, 0));
        QCOMPARE(client.placement(StripId, 0, 0).value(QStringLiteral("h")).toDouble(), 0.1);
        QVERIFY(client.placement(StripId, 1, 0).isEmpty());
    }

    void setPlacementClampsAndSendsTheWholeCanvas() {
        m_daemon.state = QStringLiteral("active");
        auto strip = device(StripId, QStringLiteral("Strip"), QString(), 50);
        strip.insert(QStringLiteral("zones"),
                     QJsonArray{zone(QStringLiteral("Channel A1"), QStringLiteral("linear"), 30, 0, 120)});
        m_daemon.workerStatus = workerStatus(QStringLiteral("active"), QJsonArray{strip}, false, 1, false);
        // A placement of a device not listed right now (unplugged).
        const QString absentId = QStringLiteral("ffffffffffffffff");
        m_daemon.canvas = QJsonArray{placementJson(absentId, 2, QStringLiteral("Fan"), 0.1, 0.1, 0.2, 0.2, 0, false, QStringLiteral("ring"))};
        LedSyncClient client(m_socketPath);
        client.refresh();
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("ready"));
        QTRY_COMPARE(client.devices().size(), 1);

        // Out of the frame, odd rotation, unknown layout: clamped/snapped.
        client.setPlacement(StripId, 0, 0, 0.95, -0.2, 0.3, 0.005, 100, true, QStringLiteral("spiral"));
        QVERIFY(client.canvasBusy());
        QCOMPARE(client.placements().size(), 2); // optimistic
        QCOMPARE(m_daemon.canvasSets.size(), 0);  // debounced
        QTRY_COMPARE(m_daemon.canvasSets.size(), 1);
        const auto sent = m_daemon.canvasSets.at(0).value(QStringLiteral("canvas")).toObject();
        QCOMPARE(sent.value(QStringLiteral("version")).toInt(), 1);
        const auto placements = sent.value(QStringLiteral("placements")).toArray();
        QCOMPARE(placements.size(), 2);
        QCOMPARE(placements.at(0).toObject().value(QStringLiteral("device")).toString(), absentId);
        const auto placed = placements.at(1).toObject();
        QCOMPARE(placed.value(QStringLiteral("zone_name")).toString(), QStringLiteral("Channel A1"));
        QCOMPARE(placed.value(QStringLiteral("w")).toDouble(), 0.3);
        QCOMPARE(placed.value(QStringLiteral("h")).toDouble(), 0.01);
        QCOMPARE(placed.value(QStringLiteral("x")).toDouble(), 0.7);
        QCOMPARE(placed.value(QStringLiteral("y")).toDouble(), 0.0);
        QCOMPARE(placed.value(QStringLiteral("rotation")).toInt(), 90);
        QVERIFY(placed.value(QStringLiteral("reverse")).toBool());
        QCOMPARE(placed.value(QStringLiteral("layout")).toString(), QStringLiteral("auto"));
        QTRY_VERIFY(!client.canvasBusy());
        QVERIFY(client.canvasError().isEmpty());
        QCOMPARE(client.placements().size(), 2);

        // Remove keeps the unlisted device's placement.
        client.removePlacement(StripId, 0, 0);
        client.flush();
        QTRY_COMPARE(m_daemon.canvasSets.size(), 2);
        QCOMPARE(m_daemon.canvasSets.at(1).value(QStringLiteral("canvas")).toObject()
                     .value(QStringLiteral("placements")).toArray(),
                 (QJsonArray{placementJson(absentId, 2, QStringLiteral("Fan"), 0.1, 0.1, 0.2, 0.2, 0, false, QStringLiteral("ring"))}));
        QTRY_VERIFY(!client.canvasBusy());
        // Removing something not placed sends nothing.
        client.removePlacement(StripId, 0, 0);
        QTest::qWait(LedSyncClient::DebounceMilliseconds + 100);
        QCOMPARE(m_daemon.canvasSets.size(), 2);

        // Reset all empties the canvas at once.
        client.resetCanvas();
        QTRY_COMPARE(m_daemon.canvasSets.size(), 3);
        QVERIFY(m_daemon.canvasSets.at(2).value(QStringLiteral("canvas")).toObject()
                    .value(QStringLiteral("placements")).toArray().isEmpty());
        QTRY_VERIFY(!client.canvasBusy());
        QVERIFY(client.placements().isEmpty());
    }

    void dragIsDebouncedIntoOneCanvasWrite() {
        LedSyncClient client(m_socketPath);
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("ready"));
        for (int step = 0; step <= 10; ++step) {
            client.setPlacement(KeyboardId, 0, 0, step * 0.05, 0.2, 0.3, 0.3, 0, false, QStringLiteral("auto"));
            QTest::qWait(10);
        }
        QCOMPARE(m_daemon.canvasSets.size(), 0);
        QCOMPARE(client.placement(KeyboardId, 0, 0).value(QStringLiteral("x")).toDouble(), 0.5);
        QTRY_COMPARE(m_daemon.canvasSets.size(), 1);
        QCOMPARE(m_daemon.canvasSets.at(0).value(QStringLiteral("canvas")).toObject()
                     .value(QStringLiteral("placements")).toArray().at(0).toObject()
                     .value(QStringLiteral("x")).toDouble(), 0.5);
        QTRY_VERIFY(!client.canvasBusy());
        // flush() sends a pending canvas edit right away (page hide).
        client.setPlacement(KeyboardId, 0, 0, 0.1, 0.1, 0.3, 0.3, 270, false, QStringLiteral("ring"));
        client.flush();
        QTRY_COMPARE(m_daemon.canvasSets.size(), 2);
        // A second edit while the first write is in flight sends the latest
        // whole canvas afterwards, not a lost update.
        client.setPlacement(KeyboardId, 1, 0, 0.0, 0.0, 0.1, 0.1, 0, false, QStringLiteral("auto"));
        client.flush();
        client.setPlacement(KeyboardId, 2, 0, 0.5, 0.5, 0.1, 0.1, 0, false, QStringLiteral("auto"));
        client.flush();
        QTRY_VERIFY(!client.canvasBusy());
        QCOMPARE(m_daemon.canvas.size(), 3);
        QCOMPARE(client.placements().size(), 3);
    }

    void rejectedCanvasRevertsToTheDaemonCanvas() {
        m_daemon.canvas = QJsonArray{placementJson(StripId, 0, QStringLiteral("A"), 0, 0, 0.5, 0.5)};
        LedSyncClient client(m_socketPath);
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("ready"));
        m_daemon.rejectCanvas = true;
        client.setPlacement(StripId, 0, 0, 0.5, 0.5, 0.5, 0.5, 0, false, QStringLiteral("auto"));
        QCOMPARE(client.placement(StripId, 0, 0).value(QStringLiteral("x")).toDouble(), 0.5);
        QTRY_VERIFY(!client.canvasError().isEmpty());
        QVERIFY(client.canvasError().contains(QStringLiteral("rejected by test")));
        QTRY_COMPARE(client.placement(StripId, 0, 0).value(QStringLiteral("x")).toDouble(), 0.0);
        QVERIFY(!client.canvasBusy());
        // LED sync support itself is untouched by a canvas failure.
        QVERIFY(client.support() != QStringLiteral("unsupported"));
        // The next accepted write clears the error.
        m_daemon.rejectCanvas = false;
        client.setPlacement(StripId, 0, 0, 0.25, 0.25, 0.5, 0.5, 0, false, QStringLiteral("auto"));
        client.flush();
        QTRY_VERIFY(client.canvasError().isEmpty());
        QCOMPARE(m_daemon.canvas.at(0).toObject().value(QStringLiteral("x")).toDouble(), 0.25);
    }

    void invalidPlacementsFromTheDaemonAreSkipped() {
        m_daemon.canvas = QJsonArray{
            placementJson(QStringLiteral("NOT-AN-ID"), 0, QString(), 0, 0, 0.5, 0.5),
            placementJson(StripId, 0, QStringLiteral("A"), 0, 0, 0.5, 0.5),
            placementJson(StripId, 0, QStringLiteral("A"), 0.5, 0.5, 0.5, 0.5), // duplicate
        };
        LedSyncClient client(m_socketPath);
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("ready"));
        QCOMPARE(client.placements().size(), 1);
        QCOMPARE(client.placement(StripId, 0, 0).value(QStringLiteral("x")).toDouble(), 0.0);
    }

    void olderDaemonWithoutCanvas() {
        m_daemon.noCanvas = true;
        LedSyncClient client(m_socketPath);
        client.refresh();
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("unsupported"));
        QCOMPARE(client.support(), QStringLiteral("ready"));
        QVERIFY(client.canvasError().isEmpty());
        client.setPlacement(StripId, 0, 0, 0, 0, 0.5, 0.5, 0, false, QStringLiteral("auto"));
        client.flush();
        QTest::qWait(100);
        QVERIFY(client.placements().isEmpty());
    }

    void unreachableDaemonFailsTheCanvasLoad() {
        QTemporaryDir dir;
        LedSyncClient client(dir.path() + QStringLiteral("/absent.sock"));
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("failed"));
        QVERIFY(!client.canvasError().isEmpty());
        QCOMPARE(client.support(), QStringLiteral("unreachable"));
    }

    void identifySendsDeviceAndZone() {
        LedSyncClient client(m_socketPath);
        QSignalSpy sent(&client, &LedSyncClient::identifySent);
        client.identify(StripId, 3);
        QTRY_COMPARE(sent.count(), 1);
        QCOMPARE(sent.at(0).at(0).toString(), StripId);
        QCOMPARE(sent.at(0).at(1).toInt(), 3);
        QCOMPARE(m_daemon.identifies.size(), 1);
        QCOMPARE(m_daemon.identifies.at(0),
                 (QJsonObject{{QStringLiteral("device"), StripId}, {QStringLiteral("zone"), 3}}));
        QVERIFY(client.canvasError().isEmpty());
        client.identify(QStringLiteral("bad"), 0); // ignored
        client.identify(StripId, -1);              // ignored
        QTest::qWait(100);
        QCOMPARE(m_daemon.identifies.size(), 1);
        // Not connected: the daemon's detail is surfaced.
        m_daemon.identifyConnected = false;
        client.identify(StripId, 0);
        QTRY_VERIFY(!client.canvasError().isEmpty());
        QVERIFY(client.canvasError().contains(QStringLiteral("not connected")));
        QCOMPARE(sent.count(), 1);
    }

    // ---- Review fixes (Lighting canvas) -----------------------------------

    // 5: an unchanged poll notifies nothing, so the device ListView is not
    // reset every 3 s; a real change still does.
    void unchangedStatusPollsDoNotNotify() {
        m_daemon.state = QStringLiteral("active");
        auto strip = device(StripId, QStringLiteral("Strip"), QString(), 30);
        strip.insert(QStringLiteral("zones"),
                     QJsonArray{zone(QStringLiteral("Channel A1"), QStringLiteral("linear"), 30, 0, 120)});
        m_daemon.workerStatus = workerStatus(QStringLiteral("active"), QJsonArray{strip}, false, 1, false);
        LedSyncClient client(m_socketPath);
        QSignalSpy devices(&client, &LedSyncClient::devicesChanged);
        QSignalSpy status(&client, &LedSyncClient::statusChanged);
        client.refresh();
        QTRY_COMPARE(devices.count(), 1);
        QCOMPARE(status.count(), 1);
        const int revision = client.devicesRevision();
        for (int i = 0; i < 3; ++i) {
            const int calls = m_daemon.statusCalls;
            client.refresh();
            QTRY_VERIFY(m_daemon.statusCalls > calls);
            QTest::qWait(20);
        }
        QCOMPARE(devices.count(), 1);
        QCOMPARE(status.count(), 1);
        QCOMPARE(client.devicesRevision(), revision);
        // A state change alone: statusChanged, the list keeps its identity.
        m_daemon.state = QStringLiteral("degraded");
        client.refresh();
        QTRY_COMPARE(status.count(), 2);
        QCOMPARE(devices.count(), 1);
        // A renamed zone: the list changes.
        strip.insert(QStringLiteral("zones"),
                     QJsonArray{zone(QStringLiteral("Desk"), QStringLiteral("linear"), 30, 0, 120)});
        m_daemon.workerStatus = workerStatus(QStringLiteral("active"), QJsonArray{strip}, false, 1, false);
        client.refresh();
        QTRY_COMPARE(devices.count(), 2);
        QCOMPARE(client.devicesRevision(), revision + 1);
    }

    // 6: a save answer equal to the local canvas (f32 jitter) emits no
    // canvasChanged, and a geometry edit keeps the placement keys.
    void valueEqualSaveAnswerDoesNotNotify() {
        LedSyncClient client(m_socketPath);
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("ready"));
        QSignalSpy canvas(&client, &LedSyncClient::canvasChanged);
        QSignalSpy keys(&client, &LedSyncClient::placementKeysChanged);
        client.setPlacement(KeyboardId, 0, 0, 0.25, 0.2, 0.3, 0.3, 0, false, QStringLiteral("auto"));
        QCOMPARE(canvas.count(), 1);
        QCOMPARE(keys.count(), 1);
        QCOMPARE(client.placementKeys(), QStringList{KeyboardId + QStringLiteral("/0/0")});
        QTRY_VERIFY(!client.canvasBusy());
        m_daemon.canvasJitter = 0.00002;
        client.setPlacement(KeyboardId, 0, 0, 0.3, 0.2, 0.3, 0.3, 0, false, QStringLiteral("auto"));
        QCOMPARE(canvas.count(), 2);
        QTRY_COMPARE(m_daemon.canvasSets.size(), 2);
        QTRY_VERIFY(!client.canvasBusy());
        QCOMPARE(canvas.count(), 2); // the answer settled silently
        QCOMPARE(keys.count(), 1);   // geometry only: same keys
        QCOMPARE(client.placement(KeyboardId, 0, 0).value(QStringLiteral("x")).toDouble(), 0.3);
        // A different answer (the daemon changed it) still replaces it.
        m_daemon.canvasJitter = 0.01;
        client.setPlacement(KeyboardId, 0, 0, 0.4, 0.2, 0.3, 0.3, 0, false, QStringLiteral("auto"));
        QTRY_COMPARE(m_daemon.canvasSets.size(), 3);
        QTRY_COMPARE(client.placement(KeyboardId, 0, 0).value(QStringLiteral("x")).toDouble(), 0.41);
        QCOMPARE(canvas.count(), 4);
        QCOMPARE(keys.count(), 1);
        client.setPlacement(StripId, 1, 0, 0, 0, 0.5, 0.1, 0, false, QStringLiteral("auto"));
        QCOMPARE(keys.count(), 2);
        QCOMPARE(client.placementKeys().size(), 2);
    }

    // 7: edits still inside the debounce window are sent by flushPending
    // (quit), and it never waits past its bound.
    void flushPendingSendsDebouncedEditsAndIsBounded() {
        LedSyncClient client(m_socketPath);
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("ready"));
        client.setPlacement(KeyboardId, 0, 0, 0.1, 0.1, 0.3, 0.3, 0, false, QStringLiteral("auto"));
        client.setBrightness(40);
        QCOMPARE(m_daemon.canvasSets.size(), 0);
        QVERIFY(client.flushPending(3000));
        QCOMPARE(m_daemon.canvasSets.size(), 1);
        QCOMPARE(m_daemon.sets.size(), 1);
        QCOMPARE(m_daemon.led.value(QStringLiteral("brightness")).toInt(), 40);
        QVERIFY(client.flushPending(10)); // nothing pending: at once

        // A daemon that accepts but never answers: bounded.
        QTemporaryDir dir;
        QLocalServer silent;
        QVERIFY(silent.listen(dir.path() + QStringLiteral("/silent.sock")));
        QList<QLocalSocket *> held;
        connect(&silent, &QLocalServer::newConnection, this, [&] { held.push_back(silent.nextPendingConnection()); });
        LedSyncClient stuck(silent.fullServerName());
        stuck.setBrightness(10);
        QElapsedTimer timer;
        timer.start();
        QVERIFY(!stuck.flushPending(300));
        QVERIFY(timer.elapsed() < 2000);
    }

    // 8: zone indexes follow the protocol (0..=63).
    void zoneIndexBoundIsTheProtocols() {
        LedSyncClient client(m_socketPath);
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("ready"));
        client.setPlacement(StripId, 63, 0, 0, 0, 0.5, 0.5, 0, false, QStringLiteral("auto"));
        client.setPlacement(StripId, 64, 0, 0, 0, 0.5, 0.5, 0, false, QStringLiteral("auto"));
        QVERIFY(client.isPlaced(StripId, 63, 0));
        QVERIFY(!client.isPlaced(StripId, 64, 0));
        client.flush();
        QTRY_COMPARE(m_daemon.canvasSets.size(), 1);
        QTRY_VERIFY(!client.canvasBusy());
        QVERIFY(client.canvasError().isEmpty());
        client.identify(StripId, 64);
        client.identify(StripId, 63);
        QTRY_COMPARE(m_daemon.identifies.size(), 1);
        QCOMPARE(m_daemon.identifies.at(0).value(QStringLiteral("zone")).toInt(), 63);
        // A stored placement beyond the bound is dropped on load.
        m_daemon.canvas = QJsonArray{placementJson(StripId, 64, QString(), 0, 0, 0.5, 0.5)};
        LedSyncClient fresh(m_socketPath);
        fresh.loadCanvas();
        QTRY_COMPARE(fresh.canvasState(), QStringLiteral("ready"));
        QVERIFY(fresh.placements().isEmpty());
    }

    // 9: the worker's canvas verdict is exposed; per-placement staleness is
    // derived from the listed zones; re-link rewrites zone_name.
    void canvasStaleAndLoadErrorAreExposedAndRelinkWorks() {
        m_daemon.state = QStringLiteral("active");
        auto strip = device(StripId, QStringLiteral("Strip"), QString(), 50);
        strip.insert(QStringLiteral("zones"),
                     QJsonArray{zone(QStringLiteral("Channel A1"), QStringLiteral("linear"), 30, 0, 120),
                                zone(QStringLiteral("Fan"), QStringLiteral("linear"), 20, -1, -1),
                                zone(QString(), QStringLiteral("linear"), 8, -1, -1)});
        auto line = workerStatus(QStringLiteral("active"), QJsonArray{strip}, false, 1, false);
        m_daemon.workerStatus = line;
        const QString absentId = QStringLiteral("ffffffffffffffff");
        m_daemon.canvas = QJsonArray{
            placementJson(StripId, 0, QStringLiteral("Old name"), 0, 0, 0.5, 0.1),
            placementJson(StripId, 1, QString(), 0, 0.2, 0.5, 0.1),
            placementJson(StripId, 2, QStringLiteral("Anything"), 0, 0.4, 0.5, 0.1),
            placementJson(StripId, 5, QStringLiteral("Gone"), 0, 0.6, 0.5, 0.1),
            placementJson(absentId, 0, QStringLiteral("Unplugged"), 0, 0.8, 0.5, 0.1),
        };
        LedSyncClient client(m_socketPath);
        client.refresh();
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("ready"));
        QTRY_COMPARE(client.devices().size(), 1);
        // An older worker: not reported.
        QCOMPARE(client.canvasStale(), -1);
        QVERIFY(client.canvasLoadError().isEmpty());
        QVERIFY(client.isPlacementStale(StripId, 0, 0));   // renamed
        QVERIFY(!client.isPlacementStale(StripId, 1, 0));  // wildcard name
        QVERIFY(!client.isPlacementStale(StripId, 2, 0));  // listed zone has no name
        QVERIFY(client.isPlacementStale(StripId, 5, 0));   // index beyond the list
        QVERIFY(!client.isPlacementStale(absentId, 0, 0)); // not connected: kept
        QVERIFY(!client.isPlacementStale(StripId, 9, 0));  // not placed

        line.insert(QStringLiteral("canvas"),
                    QJsonObject{{QStringLiteral("loaded"), true}, {QStringLiteral("placements"), 5},
                                {QStringLiteral("stale"), 3}, {QStringLiteral("error"), QStringLiteral("canvas file: bad json")}});
        m_daemon.workerStatus = line;
        client.refresh();
        QTRY_COMPARE(client.canvasStale(), 3);
        QCOMPARE(client.canvasLoadError(), QStringLiteral("canvas file: bad json"));

        client.relinkPlacement(StripId, 0);
        QVERIFY(!client.isPlacementStale(StripId, 0, 0));
        client.relinkPlacement(StripId, 5); // no listed zone: nothing to link to
        QVERIFY(client.isPlacementStale(StripId, 5, 0));
        client.flush();
        QTRY_COMPARE(m_daemon.canvasSets.size(), 1);
        const auto sent = m_daemon.canvasSets.at(0).value(QStringLiteral("canvas")).toObject()
                              .value(QStringLiteral("placements")).toArray();
        QCOMPARE(sent.at(0).toObject().value(QStringLiteral("zone_name")).toString(),
                 QStringLiteral("Channel A1"));
        QCOMPARE(sent.at(3).toObject().value(QStringLiteral("zone_name")).toString(),
                 QStringLiteral("Gone"));
    }

    // 10: names are cut to 80 code points like the worker's `cut`, so an
    // astral-plane name is never shortened further and never goes stale.
    void zoneNamesAreCutByCodePoints() {
        const QString smile = QString::fromUcs4(U"\U0001F600");
        QCOMPARE(smile.size(), 2);
        QCOMPARE(LedSyncClient::cutCodePoints(smile.repeated(81)), smile.repeated(80));
        QCOMPARE(LedSyncClient::cutCodePoints(QStringLiteral("a") + smile.repeated(80)),
                 QStringLiteral("a") + smile.repeated(79));
        QCOMPARE(LedSyncClient::cutCodePoints(QStringLiteral("short")), QStringLiteral("short"));

        m_daemon.state = QStringLiteral("active");
        const QString name = smile.repeated(80); // the worker already cut it
        auto strip = device(StripId, QStringLiteral("Strip"), QString(), 50);
        strip.insert(QStringLiteral("zones"),
                     QJsonArray{zone(name, QStringLiteral("linear"), 30, -1, -1)});
        m_daemon.workerStatus = workerStatus(QStringLiteral("active"), QJsonArray{strip}, false, 1, false);
        m_daemon.canvas = QJsonArray{placementJson(StripId, 0, name, 0, 0, 0.5, 0.1)};
        LedSyncClient client(m_socketPath);
        client.refresh();
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("ready"));
        QTRY_COMPARE(client.devices().size(), 1);
        const auto listed = client.devices().at(0).toMap().value(QStringLiteral("zones")).toList()
                                .at(0).toMap().value(QStringLiteral("name")).toString();
        QCOMPARE(listed, name);
        QCOMPARE(client.placement(StripId, 0, 0).value(QStringLiteral("zoneName")).toString(), name);
        QVERIFY(!client.isPlacementStale(StripId, 0, 0));
        client.setPlacement(StripId, 0, 0, 0.1, 0, 0.5, 0.1, 0, false, QStringLiteral("auto"));
        client.flush();
        QTRY_COMPARE(m_daemon.canvasSets.size(), 1);
        QCOMPARE(m_daemon.canvasSets.at(0).value(QStringLiteral("canvas")).toObject()
                     .value(QStringLiteral("placements")).toArray().at(0).toObject()
                     .value(QStringLiteral("zone_name")).toString(),
                 name);
    }

    // ---- Parts (labelled LED sub-ranges of a zone) -------------------------

    void partsRoundTripAndAreIdentifiedByFirst() {
        useHub();
        m_daemon.canvas = QJsonArray{
            partJson(StripId, 0, QStringLiteral("Channel A1"), QStringLiteral("Front Panel"), 0, 7, 0.0, 0.1, 0.3, 0.05),
            partJson(StripId, 0, QStringLiteral("Channel A1"), QStringLiteral("Graphics Card Under"), 7, 12, 0.0, 0.3, 0.4, 0.05, 180),
            partJson(StripId, 3, QStringLiteral("Channel B8"), QStringLiteral("CPU Cooler"), 0, 0, 0.6, 0.2, 0.2, 0.35, 0, false, QStringLiteral("ring")),
        };
        LedSyncClient client(m_socketPath);
        client.refresh();
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("ready"));
        QTRY_COMPARE(client.devices().size(), 1);
        QCOMPARE(client.placementKeys(),
                 (QStringList{StripId + QStringLiteral("/0/0"), StripId + QStringLiteral("/0/7"),
                              StripId + QStringLiteral("/3/0")}));
        const auto gpu = client.placement(StripId, 0, 7);
        QCOMPARE(gpu.value(QStringLiteral("label")).toString(), QStringLiteral("Graphics Card Under"));
        QCOMPARE(gpu.value(QStringLiteral("first")).toInt(), 7);
        QCOMPARE(gpu.value(QStringLiteral("count")).toInt(), 12);
        QCOMPARE(gpu.value(QStringLiteral("rotation")).toInt(), 180);
        QVERIFY(client.isPlaced(StripId, 0, 0));
        QVERIFY(!client.isPlaced(StripId, 0, 3));
        QVERIFY(client.isZoneSplit(StripId, 0));
        QVERIFY(!client.isZoneSplit(StripId, 3)); // whole zone, labelled
        QCOMPARE(client.zoneParts(StripId, 0).size(), 2);
        QCOMPARE(client.partLedCount(StripId, 0, 0), 7);
        QCOMPARE(client.partLedCount(StripId, 0, 7), 12);
        QCOMPARE(client.partLedCount(StripId, 3, 0), 18);

        // Moving one part touches only that part.
        client.setPlacement(StripId, 0, 7, 0.5, 0.5, 0.4, 0.05, 180, true, QStringLiteral("line"));
        QCOMPARE(client.placement(StripId, 0, 0).value(QStringLiteral("x")).toDouble(), 0.0);
        client.flush();
        QTRY_COMPARE(m_daemon.canvasSets.size(), 1);
        const auto sent = sentPlacements(0);
        QCOMPARE(sent.size(), 3);
        QCOMPARE(sent.at(1).toObject().value(QStringLiteral("x")).toDouble(), 0.5);
        QCOMPARE(sent.at(1).toObject().value(QStringLiteral("first")).toInt(), 7);
        QCOMPARE(sent.at(1).toObject().value(QStringLiteral("count")).toInt(), 12);
        QCOMPARE(sent.at(1).toObject().value(QStringLiteral("label")).toString(), QStringLiteral("Graphics Card Under"));
        // A labelled whole-zone placement carries its label (and the range).
        QCOMPARE(sent.at(2).toObject().value(QStringLiteral("label")).toString(), QStringLiteral("CPU Cooler"));
        QTRY_VERIFY(!client.canvasBusy());
        QVERIFY(client.canvasError().isEmpty());

        // Removing by first.
        client.removePlacement(StripId, 0, 0);
        QVERIFY(!client.isPlaced(StripId, 0, 0));
        QVERIFY(client.isPlaced(StripId, 0, 7));
    }

    void splitKeepsUnchangedPartsAndMergeRestoresTheWholeZone() {
        useHub();
        m_daemon.canvas = QJsonArray{
            placementJson(StripId, 2, QStringLiteral("Channel B7"), 0.1, 0.2, 0.5, 0.1, 90, true, QStringLiteral("line")),
            placementJson(KeyboardId, 0, QStringLiteral("Keys"), 0.3, 0.3, 0.4, 0.3),
        };
        LedSyncClient client(m_socketPath);
        client.refresh();
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("ready"));
        QTRY_COMPARE(client.devices().size(), 1);

        const QVariantList parts{
            QVariantMap{{QStringLiteral("label"), QStringLiteral("Back Edge MB")}, {QStringLiteral("first"), 0}, {QStringLiteral("count"), 14}},
            QVariantMap{{QStringLiteral("label"), QStringLiteral("Top Edge MB")}, {QStringLiteral("first"), 14}, {QStringLiteral("count"), 14}},
        };
        QCOMPARE(client.splitZone(StripId, 2, parts), QString());
        auto zoneParts = client.zoneParts(StripId, 2);
        QCOMPARE(zoneParts.size(), 2);
        const auto back = zoneParts.at(0).toMap();
        QCOMPARE(back.value(QStringLiteral("label")).toString(), QStringLiteral("Back Edge MB"));
        QCOMPARE(back.value(QStringLiteral("count")).toInt(), 14);
        // first 0 is unchanged: geometry, rotation, reverse and layout kept.
        QCOMPARE(back.value(QStringLiteral("x")).toDouble(), 0.1);
        QCOMPARE(back.value(QStringLiteral("y")).toDouble(), 0.2);
        QCOMPARE(back.value(QStringLiteral("rotation")).toInt(), 90);
        QVERIFY(back.value(QStringLiteral("reverse")).toBool());
        QCOMPARE(back.value(QStringLiteral("layout")).toString(), QStringLiteral("line"));
        // The new part does not sit exactly on top of another placement.
        const auto top = zoneParts.at(1).toMap();
        QCOMPARE(top.value(QStringLiteral("first")).toInt(), 14);
        for (const auto &value : client.placements()) {
            const auto p = value.toMap();
            if (p.value(QStringLiteral("first")).toInt() == 14)
                continue;
            QVERIFY(std::abs(p.value(QStringLiteral("x")).toDouble() - top.value(QStringLiteral("x")).toDouble()) > 0.005
                    || std::abs(p.value(QStringLiteral("y")).toDouble() - top.value(QStringLiteral("y")).toDouble()) > 0.005);
        }
        // Parts stay where the zone was in the canvas order.
        QCOMPARE(client.placementKeys(),
                 (QStringList{StripId + QStringLiteral("/2/0"), StripId + QStringLiteral("/2/14"),
                              KeyboardId + QStringLiteral("/0/0")}));
        client.flush();
        QTRY_COMPARE(m_daemon.canvasSets.size(), 1);
        QTRY_VERIFY(!client.canvasBusy());
        QVERIFY(client.canvasError().isEmpty());
        QCOMPARE(m_daemon.canvas.size(), 3);

        // Re-splitting with the same starts keeps both rectangles.
        client.setPlacement(StripId, 2, 14, 0.6, 0.7, 0.3, 0.05, 270, false, QStringLiteral("line"));
        QVariantList again = parts;
        auto second = again.at(1).toMap();
        second.insert(QStringLiteral("count"), 0);
        second.insert(QStringLiteral("label"), QStringLiteral("Top"));
        again.replace(1, second);
        QCOMPARE(client.splitZone(StripId, 2, again), QString());
        const auto topAgain = client.placement(StripId, 2, 14);
        QCOMPARE(topAgain.value(QStringLiteral("x")).toDouble(), 0.6);
        QCOMPARE(topAgain.value(QStringLiteral("rotation")).toInt(), 270);
        QCOMPARE(topAgain.value(QStringLiteral("count")).toInt(), 0);
        QCOMPARE(topAgain.value(QStringLiteral("label")).toString(), QStringLiteral("Top"));

        // Merge: one whole-zone placement with the lowest part's geometry;
        // on the wire like a placement from before parts.
        client.mergeZone(StripId, 2);
        QVERIFY(!client.isZoneSplit(StripId, 2));
        const auto whole = client.placement(StripId, 2, 0);
        QCOMPARE(whole.value(QStringLiteral("label")).toString(), QString());
        QCOMPARE(whole.value(QStringLiteral("count")).toInt(), 0);
        QCOMPARE(whole.value(QStringLiteral("x")).toDouble(), 0.1);
        QCOMPARE(whole.value(QStringLiteral("rotation")).toInt(), 90);
        client.flush();
        QTRY_VERIFY(!client.canvasBusy());
        const auto merged = sentPlacements(int(m_daemon.canvasSets.size()) - 1);
        QCOMPARE(merged.size(), 2);
        QCOMPARE(merged.at(0).toObject(),
                 placementJson(StripId, 2, QStringLiteral("Channel B7"), 0.1, 0.2, 0.5, 0.1, 90, true, QStringLiteral("line")));
        QVERIFY(client.canvasError().isEmpty());
    }

    void wholeZonePlacementsLeaveThePartFieldsOffTheWire() {
        LedSyncClient client(m_socketPath);
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("ready"));
        client.setPlacement(StripId, 1, 0, 0.1, 0.1, 0.3, 0.1, 0, false, QStringLiteral("auto"));
        client.flush();
        QTRY_COMPARE(m_daemon.canvasSets.size(), 1);
        const auto p = sentPlacements(0).at(0).toObject();
        QVERIFY(!p.contains(QStringLiteral("label")));
        QVERIFY(!p.contains(QStringLiteral("first")));
        QVERIFY(!p.contains(QStringLiteral("count")));
        QTRY_VERIFY(!client.canvasBusy());
        // The daemon answers the defaults; the local view carries them.
        QCOMPARE(m_daemon.canvas.at(0).toObject().value(QStringLiteral("first")).toInt(), 0);
        QCOMPARE(client.placement(StripId, 1, 0).value(QStringLiteral("label")).toString(), QString());
        // Rename (label only) puts all three on the wire.
        client.setPartLabel(StripId, 1, 0, QStringLiteral("  Top of GPU "));
        client.flush();
        QTRY_COMPARE(m_daemon.canvasSets.size(), 2);
        const auto renamed = sentPlacements(1).at(0).toObject();
        QCOMPARE(renamed.value(QStringLiteral("label")).toString(), QStringLiteral("Top of GPU"));
        QCOMPARE(renamed.value(QStringLiteral("first")).toInt(), 0);
        QCOMPARE(renamed.value(QStringLiteral("count")).toInt(), 0);
    }

    void labelsAreCutTo80CodePoints() {
        LedSyncClient client(m_socketPath);
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("ready"));
        const QString smile = QString::fromUcs4(U"\U0001F600");
        client.setPlacement(StripId, 0, 0, 0, 0, 0.5, 0.1, 0, false, QStringLiteral("auto"));
        client.setPartLabel(StripId, 0, 0, smile.repeated(81));
        QCOMPARE(client.placement(StripId, 0, 0).value(QStringLiteral("label")).toString(), smile.repeated(80));
        QCOMPARE(client.splitZone(StripId, 1, QVariantList{QVariantMap{
                     {QStringLiteral("label"), QStringLiteral("x").repeated(100)},
                     {QStringLiteral("first"), 0}, {QStringLiteral("count"), 5}}}),
                 QString());
        QCOMPARE(client.placement(StripId, 1, 0).value(QStringLiteral("label")).toString(),
                 QStringLiteral("x").repeated(80));
        client.flush();
        QTRY_COMPARE(m_daemon.canvasSets.size(), 1);
        QTRY_VERIFY(!client.canvasBusy());
        QVERIFY(client.canvasError().isEmpty()); // the fake enforces <= 80
    }

    void overlappingPartsAreRefusedBeforeSaving() {
        useHub();
        m_daemon.canvas = QJsonArray{
            partJson(StripId, 0, QStringLiteral("Channel A1"), QStringLiteral("Front Panel"), 0, 7, 0.0, 0.1, 0.3, 0.05),
            partJson(StripId, 0, QStringLiteral("Channel A1"), QStringLiteral("Rest"), 7, 0, 0.0, 0.3, 0.3, 0.05),
        };
        LedSyncClient client(m_socketPath);
        client.refresh();
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("ready"));
        QTRY_COMPARE(client.devices().size(), 1);
        auto part = [](const QString &label, int first, int count) {
            return QVariant(QVariantMap{{QStringLiteral("label"), label}, {QStringLiteral("first"), first},
                                        {QStringLiteral("count"), count}});
        };
        // 1–7 and 5–12 overlap.
        auto error = client.validateParts(StripId, 0, {part(QStringLiteral("A"), 0, 7), part(QStringLiteral("B"), 4, 8)});
        QVERIFY(error.contains(QStringLiteral("overlap")));
        QVERIFY(error.contains(QStringLiteral("LEDs 5–12")));
        // count 0 runs to the end: anything after it overlaps.
        QVERIFY(!client.validateParts(StripId, 0, {part({}, 0, 0), part({}, 10, 2)}).isEmpty());
        // Same start.
        QVERIFY(client.validateParts(StripId, 0, {part({}, 3, 1), part({}, 3, 2)}).contains(QStringLiteral("same LED")));
        // Beyond the zone's 19 LEDs.
        QVERIFY(client.validateParts(StripId, 0, {part(QStringLiteral("Far"), 19, 1)}).contains(QStringLiteral("only 19 LEDs")));
        QVERIFY(client.validateParts(StripId, 0, {part(QStringLiteral("Long"), 10, 10)}).contains(QStringLiteral("ends at LED 20")));
        QVERIFY(!client.validateParts(StripId, 0, {part({}, -1, 0)}).isEmpty());
        QVERIFY(client.validateParts(StripId, 0, {part({}, 0, 7), part({}, 7, 12)}).isEmpty());
        // splitZone refuses with the same reason and changes nothing.
        const auto before = client.placements();
        QVERIFY(!client.splitZone(StripId, 0, {part({}, 0, 7), part({}, 4, 8)}).isEmpty());
        QCOMPARE(client.placements(), before);
        // A new part overlapping "Rest" (8 to the end) is not added.
        client.setPlacement(StripId, 0, 12, 0.5, 0.5, 0.2, 0.05, 0, false, QStringLiteral("auto"));
        QVERIFY(!client.isPlaced(StripId, 0, 12));
        QVERIFY(client.canvasError().contains(QStringLiteral("overlap")));
        QTest::qWait(LedSyncClient::DebounceMilliseconds + 100);
        QCOMPARE(m_daemon.canvasSets.size(), 0);
        // At most 256 placements in total.
        QVariantList many;
        for (int i = 0; i < 255; ++i)
            many.push_back(part({}, i, 1));
        QVERIFY(client.validateParts(KeyboardId, 0, many).isEmpty() == false); // 2 + 255 > 256
        many.removeLast();
        QVERIFY(client.validateParts(KeyboardId, 0, many).isEmpty());
    }

    void stalePartsAndClampedParts() {
        useHub();
        m_daemon.canvas = QJsonArray{
            partJson(StripId, 1, QStringLiteral("Channel A2"), QStringLiteral("Beyond"), 10, 2, 0, 0, 0.2, 0.05),
            partJson(StripId, 1, QStringLiteral("Channel A2"), QStringLiteral("Clamped"), 5, 10, 0, 0.1, 0.2, 0.05),
            partJson(StripId, 1, QStringLiteral("Channel A2"), QStringLiteral("Fits"), 0, 5, 0, 0.2, 0.2, 0.05),
        };
        LedSyncClient client(m_socketPath);
        client.refresh();
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("ready"));
        QTRY_COMPARE(client.devices().size(), 1);
        QVERIFY(client.isPlacementStale(StripId, 1, 10));
        QCOMPARE(client.partLedCount(StripId, 1, 10), 0);
        QVERIFY(!client.isPlacementStale(StripId, 1, 5));
        QVERIFY(client.isPartClamped(StripId, 1, 5));
        QCOMPARE(client.partLedCount(StripId, 1, 5), 5);
        QVERIFY(!client.isPlacementStale(StripId, 1, 0));
        QVERIFY(!client.isPartClamped(StripId, 1, 0));
    }

    void identifyPassesThePartsRange() {
        LedSyncClient client(m_socketPath);
        QSignalSpy sent(&client, &LedSyncClient::identifySent);
        client.identify(StripId, 0, 7, 12);
        QTRY_COMPARE(sent.count(), 1);
        QCOMPARE(m_daemon.identifies.at(0),
                 (QJsonObject{{QStringLiteral("device"), StripId}, {QStringLiteral("zone"), 0},
                              {QStringLiteral("first"), 7}, {QStringLiteral("count"), 12}}));
        client.identify(StripId, 0, 0, 0); // the whole zone: no range
        QTRY_COMPARE(sent.count(), 2);
        QCOMPARE(m_daemon.identifies.at(1),
                 (QJsonObject{{QStringLiteral("device"), StripId}, {QStringLiteral("zone"), 0}}));
        client.identify(StripId, 0, 8192, 0); // out of bounds: ignored
        QTest::qWait(100);
        QCOMPARE(m_daemon.identifies.size(), 2);
    }

    void olderDaemonWithoutPartsKeepsWholeZoneCanvases() {
        m_daemon.noParts = true;
        m_daemon.canvas = QJsonArray{placementJson(StripId, 0, QStringLiteral("Channel A1"), 0, 0.9, 1.0, 0.1)};
        LedSyncClient client(m_socketPath);
        client.loadCanvas();
        QTRY_COMPARE(client.canvasState(), QStringLiteral("ready"));
        // No fields answered: the whole zone.
        QCOMPARE(client.placementKeys(), QStringList{StripId + QStringLiteral("/0/0")});
        QCOMPARE(client.placement(StripId, 0, 0).value(QStringLiteral("count")).toInt(), 0);
        client.setPlacement(StripId, 0, 0, 0, 0.8, 1.0, 0.1, 0, false, QStringLiteral("auto"));
        client.setPlacement(StripId, 1, 0, 0, 0.1, 0.5, 0.1, 0, false, QStringLiteral("ring"));
        client.flush();
        QTRY_COMPARE(m_daemon.canvasSets.size(), 1);
        QTRY_VERIFY(!client.canvasBusy());
        QVERIFY(client.canvasError().isEmpty());
        QCOMPARE(m_daemon.canvas.size(), 2);
        client.identify(StripId, 0);
        QTRY_COMPARE(m_daemon.identifies.size(), 1);
        QVERIFY(client.canvasError().isEmpty());
        // A part needs a newer daemon: refused, surfaced, reverted.
        client.setPartLabel(StripId, 0, 0, QStringLiteral("Desk"));
        client.flush();
        QTRY_VERIFY(!client.canvasError().isEmpty());
        QVERIFY(client.canvasError().contains(QStringLiteral("unknown field")));
        QTRY_COMPARE(client.placement(StripId, 0, 0).value(QStringLiteral("label")).toString(), QString());
    }

private:
    QJsonArray sentPlacements(int index) const {
        return m_daemon.canvasSets.at(index).value(QStringLiteral("canvas")).toObject()
            .value(QStringLiteral("placements")).toArray();
    }

    void useHub() {
        m_daemon.state = QStringLiteral("active");
        m_daemon.workerStatus = workerStatus(QStringLiteral("active"), QJsonArray{hubDevice()}, false, 1, false);
    }

    QTemporaryDir m_root;
    FakeLedDaemon m_daemon;
    QString m_socketPath;
};

QTEST_GUILESS_MAIN(LedSyncClientTest)
#include "ledsyncclienttest.moc"
