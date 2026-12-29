// SPDX-License-Identifier: GPL-3.0-or-later
#include "applyclient.h"
#include "catalogclient.h"
#include "catalogmodel.h"
#include "daemonactivator.h"
#include "issuereporter.h"
#include "packageinstaller.h"
#include "permissionsclient.h"
#include "remotecatalogmodel.h"
#include "workshopclient.h"
#include "videopreview.h"
#include "rendererstatus.h"
#include "webpreview.h"
#include "playlistcontroller.h"
#include "rendererdefaults.h"
#include "settingsclient.h"
#include "ledsyncclient.h"

#include <QCommandLineParser>
#include <QGuiApplication>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickWindow>
#include <QQuickStyle>
#include <QStandardPaths>
#include <QTimer>
#include <QTranslator>
#include <QLocale>

int main(int argc, char *argv[]) {
    if (qEnvironmentVariableIsEmpty("QT_QUICK_CONTROLS_STYLE")) {
        QQuickStyle::setStyle(QStringLiteral("org.kde.desktop"));
    }
    QGuiApplication application(argc, argv);
    application.setApplicationName(QStringLiteral("KDE Wallpaper Engine"));
    application.setOrganizationDomain(QStringLiteral("org.kde"));
    application.setDesktopFileName(QStringLiteral("org.kde.kwe"));
    // F4: the issue reporter falls back to this when `pacman -Q
    // kde-wallpaper-engine` is unavailable (a dev build, or a non-Arch
    // checkout).
    application.setApplicationVersion(QStringLiteral(KWE_APP_VERSION));

    // English plural forms first (the fallback for every locale), then the
    // user's language when a catalogue for it is bundled.
    QTranslator pluralTranslator;
    if (pluralTranslator.load(QStringLiteral(":/i18n/kwe-manager_en.qm")))
        application.installTranslator(&pluralTranslator);
    QTranslator localeTranslator;
    if (localeTranslator.load(QLocale(), QStringLiteral("kwe-manager"), QStringLiteral("_"), QStringLiteral(":/i18n"))
            && localeTranslator.language() != QStringLiteral("en"))
        application.installTranslator(&localeTranslator);

    QCommandLineParser parser;
    parser.setApplicationDescription(QStringLiteral("KDE Wallpaper Engine Alpha gallery"));
    parser.addHelpOption();
    parser.addVersionOption();
    QCommandLineOption socketOption(QStringLiteral("socket"), QStringLiteral("Daemon Unix socket path"), QStringLiteral("path"));
    parser.addOption(socketOption);
    QCommandLineOption smokeOption(
        QStringLiteral("smoke-test-ms"),
        QStringLiteral("Exit after validating the daemon catalog (development only)"),
        QStringLiteral("milliseconds"));
    parser.addOption(smokeOption);
    QCommandLineOption screenshotOption(
        QStringLiteral("screenshot"),
        QStringLiteral("Save an offscreen UI snapshot after loading (development only)"),
        QStringLiteral("path"));
    parser.addOption(screenshotOption);
    QCommandLineOption packageSourceOption(
        QStringLiteral("package-source"),
        QStringLiteral("Validated Plasma package source directory (development only)"),
        QStringLiteral("path"));
    parser.addOption(packageSourceOption);
    QCommandLineOption packageRootOption(
        QStringLiteral("package-root"),
        QStringLiteral("User-local Plasma package root (development only)"),
        QStringLiteral("path"));
    parser.addOption(packageRootOption);
    QCommandLineOption safeModeOption(
        QStringLiteral("safe-mode"),
        QStringLiteral("Disable the user-local KWE Plasma package before starting"));
    parser.addOption(safeModeOption);
    QCommandLineOption leaveSafeModeOption(
        QStringLiteral("leave-safe-mode"),
        QStringLiteral("Re-enable the user-local KWE Plasma package before starting"));
    parser.addOption(leaveSafeModeOption);
    QCommandLineOption daemonActivationOption(
        QStringLiteral("daemon-activation-command"),
        QStringLiteral("Command that starts the daemon user service when its socket is absent (development only)"),
        QStringLiteral("path"));
    parser.addOption(daemonActivationOption);
    QCommandLineOption startPageOption(
        QStringLiteral("start-page"),
        QStringLiteral("Page shown first: installed (the Library), workshop, playlists, settings, led (Settings scrolled to LED sync) or lighting (Lighting canvas; development and screenshots)"),
        QStringLiteral("page"));
    parser.addOption(startPageOption);
    parser.process(application);
    const QString startPage = parser.value(startPageOption);

    QString socketPath = parser.value(socketOption);
    if (socketPath.isEmpty()) {
        socketPath = QStandardPaths::writableLocation(QStandardPaths::RuntimeLocation) + QStringLiteral("/kwe/daemon-v1.sock");
    }

    QString packageRoot = parser.value(packageRootOption);
    if (packageRoot.isEmpty()) {
        packageRoot = QStandardPaths::writableLocation(QStandardPaths::GenericDataLocation)
            + QStringLiteral("/plasma/wallpapers");
    }
    // The package shipped system-wide by the distro package (or, in dev runs,
    // the --package-source directory) counts as an installed display package.
    // QStandardPaths::locate prefers the user-local copy, so this only names
    // the system copy when no user-local package exists.
    QString packageSource = parser.value(packageSourceOption);
    if (packageSource.isEmpty()) {
        packageSource = QStandardPaths::locate(
            QStandardPaths::GenericDataLocation,
            QStringLiteral("plasma/wallpapers/org.kde.kwe.wallpaper"),
            QStandardPaths::LocateDirectory);
    }
    PackageInstaller packageInstaller(packageRoot + QStringLiteral("/org.kde.kwe.wallpaper"),
                                      packageSource);
    WorkshopClient workshopClient(socketPath);
    VideoPreview videoPreview;
    RendererStatus rendererStatus(socketPath);
    // BETA_M2c: daemon-owned per-wallpaper permission grants. Grant state
    // comes from the daemon (permissions-v1.json), never from local settings.
    PermissionsClient permissionsClient(socketPath);
    // BETA_M4b: the live apply lane (wallpaper.outputs/apply/restore/
    // assignments). All requests are serialized and bounded; the daemon owns
    // the switch transaction and its rollback.
    ApplyClient applyClient(socketPath);
    // BETA_M2d: the web preview asks the grant client for the wallpaper's
    // network decision and launches the windowed sandbox accordingly
    // (relaunching once if the loaded record differs).
    WebPreview webPreview(&permissionsClient);
    PlaylistController playlistController(socketPath);
    // Daemon-global settings (settings.get/set): the wallpaper-audio switch,
    // the pause policies and the per-renderer-kind apply defaults.
    SettingsClient settingsClient(socketPath);
    // Per-renderer-kind apply defaults (Settings page) as QML sees them;
    // backed by the daemon record so playlists and applies honour them too.
    RendererDefaults rendererDefaults(&settingsClient);
    // OpenRGB L4: LED sync state (led.status, polled only while the Settings
    // or Lighting page is visible), "Check again" (led.reprobe), the led
    // settings and the Lighting canvas (led.canvas.get/set, led.identify).
    LedSyncClient ledSync(socketPath);
    // F4: "Report rendering issue" — a local diagnostic bundle the
    // maintainer records by hand, written under ~/.local/share/kwe/reports/.
    // Nothing here is uploaded anywhere.
    IssueReporter issueReporter(socketPath);
    // When the daemon socket is absent, start the user service before the
    // catalog begins. Defaults to the systemd user unit; the smoke suite
    // injects a stub command instead of touching the user's real unit.
    QString activationProgram = QStringLiteral("systemctl");
    QStringList activationArguments{QStringLiteral("--user"), QStringLiteral("start"),
                                    QStringLiteral("kwe-daemon")};
    const QString activationCommand = parser.value(daemonActivationOption);
    if (!activationCommand.isEmpty()) {
        activationProgram = activationCommand;
        activationArguments.clear();
    }
    DaemonActivator daemonActivator(socketPath, activationProgram, activationArguments);
    // The probe is synchronous; QML then sees a truthful initial state.
    daemonActivator.activate();
    if (parser.isSet(safeModeOption)) {
        if (!packageInstaller.enterSafeMode())
            qWarning("Warning: --safe-mode could not be activated (%s)",
                     qPrintable(packageInstaller.message()));
    }
    if (parser.isSet(leaveSafeModeOption))
        packageInstaller.leaveSafeMode();

    CatalogClient client(socketPath);
    WallpaperFilterModel filtered;
    filtered.setSourceModel(client.sourceModel());
    WallpaperFilterModel workshopFiltered;
    workshopFiltered.setSourceModel(client.sourceModel());
    workshopFiltered.setWorkshopView(true);
    // Browse tab: remote Workshop list, with "subscribed" resolved against the
    // local catalog.
    RemoteCatalogModel remoteCatalog(&workshopClient, client.sourceModel());
    QQmlApplicationEngine engine;
    // Once the activated daemon socket appears, refresh the catalog right
    // away instead of waiting for the client's exponential retry backoff.
    QObject::connect(&daemonActivator, &DaemonActivator::activated, &client, &CatalogClient::refresh);
    // The Lighting tab's visibility follows ledSync.enabled, learnt from one
    // led.status at startup. If the daemon was not reachable then, ask
    // again once it is (socket appeared, or the catalog reconnected) —
    // event-driven, no extra poll.
    QObject::connect(&daemonActivator, &DaemonActivator::activated, &ledSync, &LedSyncClient::refresh);
    QObject::connect(&client, &CatalogClient::stateChanged, &ledSync, [&client, &ledSync] {
        if (client.state() == CatalogClient::Ready
            && ledSync.support() == QStringLiteral("unreachable"))
            ledSync.refresh();
    });
    engine.rootContext()->setContextProperty(QStringLiteral("daemonActivator"), &daemonActivator);
    engine.rootContext()->setContextProperty(QStringLiteral("catalogClient"), &client);
    engine.rootContext()->setContextProperty(QStringLiteral("wallpaperModel"), &filtered);
    engine.rootContext()->setContextProperty(QStringLiteral("workshopModel"), &workshopFiltered);
    engine.rootContext()->setContextProperty(QStringLiteral("catalogStats"), client.sourceModel());
    engine.rootContext()->setContextProperty(QStringLiteral("permissionsClient"), &permissionsClient);
    engine.rootContext()->setContextProperty(QStringLiteral("applyClient"), &applyClient);
    engine.rootContext()->setContextProperty(QStringLiteral("packageInstaller"), &packageInstaller);
    engine.rootContext()->setContextProperty(QStringLiteral("packageSource"), packageSource);
    engine.rootContext()->setContextProperty(QStringLiteral("workshopClient"), &workshopClient);
    engine.rootContext()->setContextProperty(QStringLiteral("remoteCatalog"), &remoteCatalog);
    engine.rootContext()->setContextProperty(QStringLiteral("videoPreview"), &videoPreview);
    engine.rootContext()->setContextProperty(QStringLiteral("rendererStatus"), &rendererStatus);
    engine.rootContext()->setContextProperty(QStringLiteral("webPreview"), &webPreview);
    engine.rootContext()->setContextProperty(QStringLiteral("playlistController"), &playlistController);
    engine.rootContext()->setContextProperty(QStringLiteral("rendererDefaults"), &rendererDefaults);
    engine.rootContext()->setContextProperty(QStringLiteral("settingsClient"), &settingsClient);
    engine.rootContext()->setContextProperty(QStringLiteral("issueReporter"), &issueReporter);
    engine.rootContext()->setContextProperty(QStringLiteral("ledSync"), &ledSync);
    engine.rootContext()->setContextProperty(QStringLiteral("startPage"), startPage);
    engine.load(QUrl(QStringLiteral("qrc:/qt/qml/org/kde/kwe/qml/Main.qml")));
    if (engine.rootObjects().isEmpty()) return 1;
    client.refresh();
    bool smokeValueValid = false;
    int smokeMilliseconds = parser.value(smokeOption).toInt(&smokeValueValid);
    const QString screenshotPath = parser.value(screenshotOption);
    if (!screenshotPath.isEmpty() && (!smokeValueValid || smokeMilliseconds <= 0)) {
        smokeMilliseconds = 3000;
        smokeValueValid = true;
    }
    if (smokeValueValid && smokeMilliseconds > 0) {
        QTimer::singleShot(smokeMilliseconds, &application, [&application, &client, &engine, screenshotPath] {
            if (client.state() == CatalogClient::Ready && client.sourceModel()->totalCount() > 0) {
                if (!screenshotPath.isEmpty()) {
                    auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().constFirst());
                    if (window == nullptr || !window->grabWindow().save(screenshotPath)) {
                        qCritical("KWE UI screenshot failed: %s", qPrintable(screenshotPath));
                        application.exit(3);
                        return;
                    }
                }
                qInfo("KWE UI smoke test ready: %d catalog items", client.sourceModel()->totalCount());
                application.exit(0);
            } else {
                qCritical("KWE UI smoke test failed: state=%d error=%s",
                          static_cast<int>(client.state()),
                          qPrintable(client.errorMessage()));
                application.exit(2);
            }
        });
    }
    const int exitCode = application.exec();
    // LED settings / Lighting canvas edits still inside their debounce or
    // queued behind another request: send them before the client goes
    // away. Bounded (QuitFlushMilliseconds) so quitting never hangs on an
    // unresponsive daemon.
    ledSync.flushPending();
    return exitCode;
}
