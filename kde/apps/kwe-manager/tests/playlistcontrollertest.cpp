// SPDX-License-Identifier: GPL-3.0-or-later
#include "../src/playlistcontroller.h"

#include <QCoreApplication>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLocalServer>
#include <QLocalSocket>
#include <QSettings>
#include <QTemporaryDir>
#include <QtTest>

// Minimal daemon stand-in: answers the playlist.* wire protocol so the tests
// exercise the real controller/client request path. The daemon-side
// validation semantics are covered by the daemon unit tests and smoke suites.
class StubDaemon final : public QObject {
    Q_OBJECT
public:
    StubDaemon() {
        connect(&m_server, &QLocalServer::newConnection, this, &StubDaemon::onConnection);
    }
    bool listen(const QString &path) { return m_server.listen(path); }
    QList<QJsonObject> stored; // playlist.put payloads received
    QJsonArray imported; // playlist.import payloads received
    bool failList = false;
    // playlist.activate/status: last activated id (isNull = deactivated) and
    // the session status the stub reports back.
    QJsonValue activatedId;
    QJsonObject sessionStatus{{QStringLiteral("active"), false}};

private:
    QLocalServer m_server;

    void onConnection() {
        auto *socket = m_server.nextPendingConnection();
        connect(socket, &QLocalSocket::readyRead, this, [this, socket] {
            for (;;) {
                const auto newline = socket->peek(64 * 1024 + 1024).indexOf('\n');
                if (newline < 0)
                    return;
                const auto line = socket->read(newline + 1);
                const auto request = QJsonDocument::fromJson(line).object();
                const auto method = request.value(QStringLiteral("method")).toString();
                const auto params = request.value(QStringLiteral("params")).toObject();
                QJsonObject result;
                bool ok = true;
                if (failList) {
                    ok = false;
                    result.insert(QStringLiteral("error"), QStringLiteral("playlist_store_unavailable"));
                } else if (method == QStringLiteral("playlist.list")) {
                    QJsonArray playlists;
                    for (const auto &playlist : stored)
                        playlists.push_back(playlist);
                    result.insert(QStringLiteral("playlists"), playlists);
                } else if (method == QStringLiteral("playlist.put")) {
                    const auto playlist = params.value(QStringLiteral("playlist")).toObject();
                    const auto id = playlist.value(QStringLiteral("id")).toString();
                    bool replaced = false;
                    for (auto &existing : stored) {
                        if (existing.value(QStringLiteral("id")).toString() == id) {
                            existing = playlist;
                            replaced = true;
                            break;
                        }
                    }
                    if (!replaced)
                        stored.push_back(playlist);
                    result = playlist;
                } else if (method == QStringLiteral("playlist.remove")) {
                    const auto id = params.value(QStringLiteral("id")).toString();
                    stored.removeIf([&id](const QJsonObject &playlist) {
                        return playlist.value(QStringLiteral("id")).toString() == id;
                    });
                    result.insert(QStringLiteral("removed"), id);
                } else if (method == QStringLiteral("playlist.import")) {
                    imported = params.value(QStringLiteral("playlists")).toArray();
                    result.insert(QStringLiteral("imported"), imported.size());
                    result.insert(QStringLiteral("rejected"), 0);
                } else if (method == QStringLiteral("playlist.activate")) {
                    activatedId = params.value(QStringLiteral("id"));
                    sessionStatus.insert(QStringLiteral("active"), !activatedId.isNull());
                    sessionStatus.insert(QStringLiteral("playlist_id"), activatedId);
                    if (activatedId.isNull())
                        sessionStatus.remove(QStringLiteral("decision"));
                    result = sessionStatus;
                } else if (method == QStringLiteral("playlist.status")) {
                    result = sessionStatus;
                }
                const auto response = QJsonDocument(QJsonObject{
                    {QStringLiteral("version"), 1},
                    {QStringLiteral("id"), request.value(QStringLiteral("id"))},
                    {QStringLiteral("ok"), ok},
                    {QStringLiteral("result"), result},
                }).toJson(QJsonDocument::Compact) + '\n';
                socket->write(response);
                socket->flush();
            }
        });
    }
};

class PlaylistControllerTest final : public QObject {
    Q_OBJECT

private slots:
    void initTestCase() {
        QVERIFY(m_settingsRoot.isValid());
        QCoreApplication::setOrganizationName(QStringLiteral("KDEWallpaperEngineTests"));
        QCoreApplication::setApplicationName(QStringLiteral("PlaylistController"));
        QSettings::setDefaultFormat(QSettings::IniFormat);
        QSettings::setPath(QSettings::IniFormat, QSettings::UserScope, m_settingsRoot.path());
        QVERIFY(m_daemon.listen(m_settingsRoot.path() + QStringLiteral("/daemon.sock")));
        m_socketPath = m_settingsRoot.path() + QStringLiteral("/daemon.sock");
    }

    void init() {
        QSettings settings;
        settings.clear();
        settings.sync();
        QCOMPARE(settings.status(), QSettings::NoError);
        m_daemon.stored.clear();
        m_daemon.imported = {};
        m_daemon.failList = false;
        m_daemon.activatedId = {};
        m_daemon.sessionStatus = QJsonObject{{QStringLiteral("active"), false}};
    }

    void createAndEditReachTheDaemon() {
        PlaylistController controller(m_socketPath);
        QSignalSpy changedSpy(&controller, &PlaylistController::changed);
        QTRY_VERIFY(changedSpy.count() >= 1); // first list round trip finished
        controller.create(QStringLiteral("Morning"));
        QCOMPARE(controller.names(), QStringList{QStringLiteral("Morning")});
        QCOMPARE(controller.durationSeconds(QStringLiteral("Morning")), 300);

        controller.setDurationSeconds(QStringLiteral("Morning"), 900);
        controller.setTransition(QStringLiteral("Morning"), QStringLiteral("crossfade"));
        controller.setTransitionSeconds(QStringLiteral("Morning"), 4);
        controller.setShuffle(QStringLiteral("Morning"), true);
        controller.add(QStringLiteral("Morning"), QStringLiteral("123"));
        controller.add(QStringLiteral("Morning"), QStringLiteral("123")); // dedup
        QCOMPARE(controller.entries(QStringLiteral("Morning")), QStringList{QStringLiteral("123")});

        // Whole-object upserts: the same playlist is put repeatedly, so the
        // stub stores exactly one definition with the latest values. Wait
        // for the final edit, not just the first put.
        QTRY_VERIFY(m_daemon.stored.size() == 1
                    && m_daemon.stored.first().value(QStringLiteral("duration_seconds")).toInt() == 900);
        const auto stored = m_daemon.stored.first();
        QCOMPARE(stored.value(QStringLiteral("id")).toString(), QStringLiteral("Morning"));
        QCOMPARE(stored.value(QStringLiteral("duration_seconds")).toInt(), 900);
        QCOMPARE(stored.value(QStringLiteral("transition")).toString(), QStringLiteral("crossfade"));
        QCOMPARE(stored.value(QStringLiteral("shuffle")).toBool(), true);
        QCOMPARE(stored.value(QStringLiteral("entries")).toArray().size(), 1);

        controller.removeEntry(QStringLiteral("Morning"), QStringLiteral("123"));
        QVERIFY(controller.entries(QStringLiteral("Morning")).isEmpty());
        controller.remove(QStringLiteral("Morning"));
        QCOMPARE(controller.names(), QStringList{});
        QTRY_VERIFY(m_daemon.stored.isEmpty());
    }

    void builtInAllKeepsItsEntriesAndCannotBeRemoved() {
        // What the daemon lists: its built-in "All" first, then custom ones.
        m_daemon.stored.push_back(QJsonObject{
            {QStringLiteral("id"), QStringLiteral("All")},
            {QStringLiteral("title"), QStringLiteral("All")},
            {QStringLiteral("entries"), QJsonArray{QStringLiteral("1"), QStringLiteral("2")}},
            {QStringLiteral("shuffle"), true},
            {QStringLiteral("repeat"), true},
            {QStringLiteral("duration_seconds"), 300},
            {QStringLiteral("transition"), QStringLiteral("none")},
            {QStringLiteral("transition_seconds"), 0},
        });
        PlaylistController controller(m_socketPath);
        QTRY_COMPARE(controller.names(), QStringList{QStringLiteral("All")});
        const QString all = QStringLiteral("All");
        QVERIFY(controller.isBuiltIn(all));
        QVERIFY(controller.editableNames().isEmpty());

        controller.create(QStringLiteral("Mine"));
        QVERIFY(!controller.isBuiltIn(QStringLiteral("Mine")));
        QCOMPARE(controller.editableNames(), QStringList{QStringLiteral("Mine")});
        QTRY_COMPARE(m_daemon.stored.size(), 2);

        // Entry edits and removal are refused locally.
        controller.addMany(all, {QStringLiteral("3")});
        controller.removeMany(all, {QStringLiteral("1")});
        controller.removeEntry(all, QStringLiteral("2"));
        controller.moveEntry(all, 0, 1);
        controller.remove(all);
        const QStringList entries{QStringLiteral("1"), QStringLiteral("2")};
        QCOMPARE(controller.entries(all), entries);
        QVERIFY(controller.names().contains(all));

        // Playback settings still reach the daemon.
        controller.setDurationSeconds(all, 600);
        QTRY_COMPARE(m_daemon.stored.first().value(QStringLiteral("duration_seconds")).toInt(), 600);
        QCOMPARE(m_daemon.stored.first().value(QStringLiteral("entries")).toArray().size(), 2);
        QCOMPARE(m_daemon.stored.size(), 2);
    }

    void batchEditsChangeManyEntriesWithOneUpsertEach() {
        PlaylistController controller(m_socketPath);
        QSignalSpy changedSpy(&controller, &PlaylistController::changed);
        QTRY_VERIFY(changedSpy.count() >= 1);
        controller.create(QStringLiteral("Batch"));
        controller.addMany(QStringLiteral("Batch"),
                           {QStringLiteral("1"), QStringLiteral("2"), QStringLiteral("2"),
                            QString(), QStringLiteral("3")});
        QCOMPARE(controller.entries(QStringLiteral("Batch")),
                 (QStringList{QStringLiteral("1"), QStringLiteral("2"), QStringLiteral("3")}));
        QVERIFY(controller.contains(QStringLiteral("Batch"), QStringLiteral("2")));

        // Adding what is already there changes nothing and sends nothing.
        const int before = changedSpy.count();
        controller.addMany(QStringLiteral("Batch"), {QStringLiteral("1"), QStringLiteral("3")});
        QCOMPARE(changedSpy.count(), before);

        controller.removeMany(QStringLiteral("Batch"), {QStringLiteral("1"), QStringLiteral("3"), QStringLiteral("9")});
        QCOMPARE(controller.entries(QStringLiteral("Batch")), QStringList{QStringLiteral("2")});
        QVERIFY(!controller.contains(QStringLiteral("Batch"), QStringLiteral("1")));
        controller.removeMany(QStringLiteral("Batch"), {QStringLiteral("9")});
        QCOMPARE(controller.entries(QStringLiteral("Batch")), QStringList{QStringLiteral("2")});

        QTRY_VERIFY(m_daemon.stored.size() == 1
                    && m_daemon.stored.first().value(QStringLiteral("entries")).toArray().size() == 1);

        // The entry limit truncates a large batch and says so.
        QStringList many;
        for (int i = 0; i < 1100; ++i)
            many.push_back(QStringLiteral("id%1").arg(i));
        controller.addMany(QStringLiteral("Batch"), many);
        QCOMPARE(controller.entries(QStringLiteral("Batch")).size(), 1024);
        QVERIFY(!controller.errorMessage().isEmpty());
    }

    void moveEntryReordersAndPersists() {
        PlaylistController controller(m_socketPath);
        QSignalSpy changedSpy(&controller, &PlaylistController::changed);
        QTRY_VERIFY(changedSpy.count() >= 1);
        controller.create(QStringLiteral("Ordered"));
        controller.add(QStringLiteral("Ordered"), QStringLiteral("one"));
        controller.add(QStringLiteral("Ordered"), QStringLiteral("two"));
        controller.add(QStringLiteral("Ordered"), QStringLiteral("three"));

        controller.moveEntry(QStringLiteral("Ordered"), 0, 2);
        const QStringList reordered{QStringLiteral("two"), QStringLiteral("three"),
                                    QStringLiteral("one")};
        QCOMPARE(controller.entries(QStringLiteral("Ordered")), reordered);

        // Out-of-range and no-op moves change nothing.
        controller.moveEntry(QStringLiteral("Ordered"), 2, 3);
        controller.moveEntry(QStringLiteral("Ordered"), -1, 0);
        controller.moveEntry(QStringLiteral("Ordered"), 1, 1);
        QCOMPARE(controller.entries(QStringLiteral("Ordered")), reordered);

        const auto persistedMatches = [this, &reordered] {
            if (m_daemon.stored.size() != 1)
                return false;
            const auto entries = m_daemon.stored.first().value(QStringLiteral("entries")).toArray();
            QStringList persisted;
            for (const auto &entry : entries)
                persisted.push_back(entry.toString());
            return persisted == reordered;
        };
        QTRY_VERIFY(persistedMatches());
    }

    void playAndStopDriveTheDaemonSession() {
        PlaylistController controller(m_socketPath);
        QSignalSpy changedSpy(&controller, &PlaylistController::changed);
        QTRY_VERIFY(changedSpy.count() >= 1);
        controller.create(QStringLiteral("Day"));
        controller.add(QStringLiteral("Day"), QStringLiteral("123"));

        // The stub answers activate with a running session and a decision.
        m_daemon.sessionStatus = QJsonObject{
            {QStringLiteral("decision"),
             QJsonObject{{QStringLiteral("state"), QStringLiteral("waiting")},
                         {QStringLiteral("wallpaper_id"), QStringLiteral("123")},
                         {QStringLiteral("index"), 0},
                         {QStringLiteral("remaining_ms"), 90000}}},
            {QStringLiteral("unavailable_ids"), QJsonArray{QStringLiteral("999")}},
        };
        QSignalSpy playbackSpy(&controller, &PlaylistController::playbackChanged);
        controller.play(QStringLiteral("Day"));
        QTRY_COMPARE(m_daemon.activatedId.toString(), QStringLiteral("Day"));
        QTRY_VERIFY(playbackSpy.count() >= 1);
        QVERIFY(controller.playing());
        QCOMPARE(controller.activeName(), QStringLiteral("Day"));
        QCOMPARE(controller.nowPlayingId(), QStringLiteral("123"));
        QCOMPARE(controller.remainingSeconds(), 90);
        QCOMPARE(controller.playbackState(), QStringLiteral("waiting"));
        QCOMPARE(controller.unavailableIds(), QStringList{QStringLiteral("999")});

        controller.stop();
        QTRY_VERIFY(m_daemon.activatedId.isNull());
        QTRY_VERIFY(!controller.playing());
        QCOMPARE(controller.activeName(), QString{});

        // A playlist unknown to the controller is rejected locally.
        controller.play(QStringLiteral("Nope"));
        QVERIFY(!controller.errorMessage().isEmpty());
        QVERIFY(m_daemon.activatedId.isNull());
    }

    void rejectsInvalidInputWithoutChangingState() {
        PlaylistController controller(m_socketPath);
        QSignalSpy changedSpy(&controller, &PlaylistController::changed);
        QTRY_VERIFY(changedSpy.count() >= 1); // first list round trip finished
        controller.create(QStringLiteral("Evening"));
        controller.create(QStringLiteral("Evening"));
        QCOMPARE(controller.names(), QStringList{QStringLiteral("Evening")});
        QVERIFY(!controller.errorMessage().isEmpty());

        controller.setDurationSeconds(QStringLiteral("Evening"), 9);
        QCOMPARE(controller.durationSeconds(QStringLiteral("Evening")), 300);

        controller.setTransition(QStringLiteral("Evening"), QStringLiteral("crossfade"));
        controller.setTransitionSeconds(QStringLiteral("Evening"), 11);
        QCOMPARE(controller.transitionSeconds(QStringLiteral("Evening")), 0);

        controller.add(QStringLiteral("Evening"), QString{});
        QVERIFY(!controller.errorMessage().isEmpty());
    }

    void migratesLegacyBlobOnce() {
        const QJsonArray legacy{QJsonObject{
            {QStringLiteral("title"), QStringLiteral("Legacy")},
            {QStringLiteral("entries"), QJsonArray{QStringLiteral("123")}},
            {QStringLiteral("shuffle"), true},
            {QStringLiteral("repeat"), false},
        }};
        QSettings settings;
        settings.setValue(QStringLiteral("playlists/data"),
                          QJsonDocument(legacy).toJson(QJsonDocument::Compact));
        settings.sync();

        PlaylistController controller(m_socketPath);
        QTRY_VERIFY(!m_daemon.imported.isEmpty());
        QCOMPARE(m_daemon.imported.size(), 1);
        QTRY_VERIFY(settings.value(QStringLiteral("playlists/migrated")).toBool());

        // The blob remains untouched as a backup.
        QCOMPARE(settings.value(QStringLiteral("playlists/data")).toByteArray(),
                 QJsonDocument(legacy).toJson(QJsonDocument::Compact));
    }

    void malformedLegacyBlobIsNotMigrated() {
        QSettings settings;
        settings.setValue(QStringLiteral("playlists/data"), QByteArrayLiteral("not-json"));
        settings.sync();
        PlaylistController controller(m_socketPath);
        QTRY_VERIFY(settings.value(QStringLiteral("playlists/migrated")).toBool());
        QVERIFY(m_daemon.imported.isEmpty());
        QVERIFY(!controller.errorMessage().isEmpty());
    }

    void corruptStoreErrorReachesTheController() {
        m_daemon.failList = true;
        PlaylistController controller(m_socketPath);
        QTRY_VERIFY_WITH_TIMEOUT(controller.errorMessage().contains(QStringLiteral("playlist_store_unavailable")), 10000);
    }

private:
    QTemporaryDir m_settingsRoot;
    StubDaemon m_daemon;
    QString m_socketPath;
};

QTEST_GUILESS_MAIN(PlaylistControllerTest)
#include "playlistcontrollertest.moc"
