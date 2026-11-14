// SPDX-License-Identifier: GPL-3.0-or-later
//
// Lighting page interaction test: the real LightingPage.qml / PlacementItem.qml
// (compiled by qmlcachegen into this test's own QML module, like the
// manager's copy) driven offscreen against the fake LED daemon. It selects a
// strip, activates the Rotation and Shape combo boxes and the Reverse check
// box the way a user does (keyboard and mouse) and checks what the canvas
// item draws: its shape, its axis, where the first LED sits and the
// rectangle's on-screen size.
#include "../src/ledsyncclient.h"

#include <QJsonArray>
#include <QJsonObject>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickItem>
#include <QQuickStyle>
#include <QQuickWindow>
#include <QTemporaryDir>
#include <QtTest>

#include "fakeleddaemon.h"

// The two page dependencies besides ledSync: the most recent assignment
// (frame aspect, background) and the catalog (preview image).
class StubApplyClient final : public QObject {
    Q_OBJECT
    Q_PROPERTY(QVariantMap assignments READ assignments NOTIFY assignmentsChanged)
public:
    QVariantMap assignments() const { return m_assignments; }
    Q_INVOKABLE void refreshAssignments() {}
    void setFrame(int width, int height) {
        m_assignments = {{QStringLiteral("DP-1"),
                          QVariantMap{{QStringLiteral("width"), width},
                                      {QStringLiteral("height"), height},
                                      {QStringLiteral("applied_at_unix_seconds"), 1},
                                      {QStringLiteral("wallpaper_id"), QString()}}}};
        emit assignmentsChanged();
    }
signals:
    void assignmentsChanged();

private:
    QVariantMap m_assignments;
};

class StubCatalog final : public QObject {
    Q_OBJECT
public:
    Q_INVOKABLE QVariantMap itemById(const QString &) const { return {{QStringLiteral("found"), false}}; }
};

namespace {
const QString HubId = QStringLiteral("0123456789abcdef");

QJsonObject zoneJson(const QString &name, int leds) {
    return QJsonObject{{QStringLiteral("name"), name}, {QStringLiteral("type"), QStringLiteral("linear")},
                       {QStringLiteral("leds"), leds}, {QStringLiteral("leds_min"), 0},
                       {QStringLiteral("leds_max"), 120}};
}

QJsonObject hubStatus() {
    const QJsonObject hub{{QStringLiteral("id"), HubId},
                          {QStringLiteral("name"), QStringLiteral("ARGB Hub")},
                          {QStringLiteral("vendor"), QString()},
                          {QStringLiteral("serial"), QString()},
                          {QStringLiteral("location"), QString()},
                          {QStringLiteral("type"), 5},
                          {QStringLiteral("leds"), 75},
                          {QStringLiteral("enabled"), true},
                          {QStringLiteral("controlled"), true},
                          {QStringLiteral("zones"),
                           QJsonArray{zoneJson(QStringLiteral("Channel A1"), 19),
                                      zoneJson(QStringLiteral("Channel A2"), 10),
                                      zoneJson(QStringLiteral("Channel B7"), 28),
                                      zoneJson(QStringLiteral("Channel B8"), 18)}},
                          {QStringLiteral("zones_truncated"), false}};
    return QJsonObject{
        {QStringLiteral("version"), 1},
        {QStringLiteral("type"), QStringLiteral("led_status")},
        {QStringLiteral("seq"), 3},
        {QStringLiteral("state"), QStringLiteral("active")},
        {QStringLiteral("reason"), QJsonValue::Null},
        {QStringLiteral("server"),
         QJsonObject{{QStringLiteral("port"), 6742}, {QStringLiteral("reachable"), true},
                     {QStringLiteral("protocol"), 4}, {QStringLiteral("server_protocol"), 5}}},
        {QStringLiteral("audio"), QJsonObject{{QStringLiteral("fresh"), false}}},
        {QStringLiteral("device_count"), 1},
        {QStringLiteral("devices"), QJsonArray{hub}},
        {QStringLiteral("devices_truncated"), false},
    };
}

QJsonObject wholeZone(int zone, const QString &name, double x, double y, double w, double h,
                      int rotation = 0, const QString &layout = QStringLiteral("auto")) {
    return QJsonObject{{QStringLiteral("device"), HubId}, {QStringLiteral("zone"), zone},
                       {QStringLiteral("zone_name"), name}, {QStringLiteral("label"), QString()},
                       {QStringLiteral("first"), 0}, {QStringLiteral("count"), 0},
                       {QStringLiteral("x"), x}, {QStringLiteral("y"), y},
                       {QStringLiteral("w"), w}, {QStringLiteral("h"), h},
                       {QStringLiteral("rotation"), rotation}, {QStringLiteral("reverse"), false},
                       {QStringLiteral("layout"), layout}};
}

QObject *findNamed(QObject *root, const QString &name) {
    if (root == nullptr)
        return nullptr;
    if (root->objectName() == name)
        return root;
    for (QObject *child : root->children()) {
        if (auto *found = findNamed(child, name))
            return found;
    }
    if (auto *item = qobject_cast<QQuickItem *>(root)) {
        for (QQuickItem *child : item->childItems()) {
            if (auto *found = findNamed(child, name))
                return found;
        }
    }
    return nullptr;
}

// What the canvas item draws, in its own coordinates.
struct Drawn {
    QString shape;
    bool horizontal = true;
    QPointF first;    // centre of the first-LED marker, 0..1 of the item
    QSizeF size;      // on-screen pixels
    int rotation = -1;
    bool reverse = false;
    QString layout;
};
} // namespace

class LightingPageTest final : public QObject {
    Q_OBJECT

private slots:
    void initTestCase() {
        // The manager's own style (main.cpp): its ComboBox popup is a Menu.
        if (qEnvironmentVariableIsEmpty("QT_QUICK_CONTROLS_STYLE"))
            QQuickStyle::setStyle(QStringLiteral("org.kde.desktop"));
        QVERIFY(m_root.isValid());
        m_socketPath = m_root.path() + QStringLiteral("/d.sock");
        QVERIFY(m_daemon.listen(m_socketPath));
    }

    void init() {
        m_daemon.reset();
        m_daemon.state = QStringLiteral("active");
        m_daemon.workerStatus = hubStatus();
        // A wide, thin strip (zone 0) and a second one (zone 1) to switch to.
        m_daemon.canvas = QJsonArray{
            wholeZone(0, QStringLiteral("Channel A1"), 0.25, 0.1, 0.5, 0.08),
            wholeZone(1, QStringLiteral("Channel A2"), 0.25, 0.6, 0.4, 0.06, 180, QStringLiteral("line"))};
        m_client = std::make_unique<LedSyncClient>(m_socketPath);
        m_apply = std::make_unique<StubApplyClient>();
        m_apply->setFrame(1920, 1080);
        m_engine = std::make_unique<QQmlApplicationEngine>();
        m_engine->rootContext()->setContextProperty(QStringLiteral("ledSync"), m_client.get());
        m_engine->rootContext()->setContextProperty(QStringLiteral("applyClient"), m_apply.get());
        m_engine->rootContext()->setContextProperty(QStringLiteral("catalogStats"), &m_catalog);
        m_engine->load(QUrl(QStringLiteral("qrc:/qt/qml/KweLightingTest/LightingHarness.qml")));
        QVERIFY(!m_engine->rootObjects().isEmpty());
        m_window = qobject_cast<QQuickWindow *>(m_engine->rootObjects().constFirst());
        QVERIFY(m_window != nullptr);
        QVERIFY(QTest::qWaitForWindowExposed(m_window));
        m_page = m_window->property("page").value<QObject *>();
        QVERIFY(m_page != nullptr);
        QTRY_VERIFY(m_page->property("showsCanvas").toBool());
        QTRY_VERIFY(item(0) != nullptr && item(1) != nullptr);
    }

    void cleanup() {
        m_engine.reset();
        m_client.reset();
        m_apply.reset();
    }

    void rotationShapeAndReverseRedrawTheStrip() {
        clickItem(0);
        QTRY_VERIFY(m_page->property("selectedPlaced").toBool());
        QTRY_VERIFY(combo("rotationCombo") != nullptr);
        const Drawn before = drawn(0);
        QCOMPARE(before.shape, QStringLiteral("line"));
        QVERIFY(before.horizontal);
        QVERIFY2(before.first.x() < 0.2, qPrintable(describe(before)));
        QVERIFY(before.size.width() > before.size.height() * 4);
        QCOMPARE(namedProperty("rotationCombo", "currentIndex").toInt(), 0);
        shot(QStringLiteral("1-before"));

        // Rotation 0 → 90 with the keyboard (focus + Down activates).
        activateWithKeyboard("rotationCombo", Qt::Key_Down);
        QTRY_COMPARE(drawn(0).rotation, 90);
        QTRY_VERIFY(!drawn(0).horizontal);
        shot(QStringLiteral("2-rotated-90"));
        const Drawn turned = drawn(0);
        // First LED at the top, the rectangle turned with it: tall and thin
        // on screen, same length and thickness.
        QVERIFY2(turned.first.y() < 0.2, qPrintable(describe(turned)));
        QVERIFY2(turned.size.height() > turned.size.width() * 4, qPrintable(describe(turned)));
        QVERIFY2(qAbs(turned.size.height() - before.size.width()) <= 2.0, qPrintable(describe(turned)));
        QVERIFY2(qAbs(turned.size.width() - before.size.height()) <= 2.0, qPrintable(describe(turned)));
        QVERIFY(!m_page->property("selectedAxisMismatch").toBool());
        QCOMPARE(namedProperty("rotationCombo", "currentIndex").toInt(), 1);

        // Survives the daemon's answer.
        QTRY_VERIFY(!m_client->canvasBusy());
        QCOMPARE(drawn(0).rotation, 90);
        QCOMPARE(m_daemon.canvas.at(0).toObject().value(QStringLiteral("rotation")).toInt(), 90);

        // Reverse: the first LED moves to the bottom.
        clickNamed("reverseCheck");
        QTRY_VERIFY(drawn(0).reverse);
        QVERIFY2(drawn(0).first.y() > 0.8, qPrintable(describe(drawn(0))));
        QVERIFY(namedProperty("reverseCheck", "checked").toBool());
        clickNamed("reverseCheck");
        QTRY_VERIFY(!drawn(0).reverse);
        QVERIFY(!namedProperty("reverseCheck", "checked").toBool());

        // Shape → Ring with the mouse: open the popup, click "Ring".
        activateWithPopup("shapeCombo", 2);
        QTRY_COMPARE(drawn(0).shape, QStringLiteral("ring"));
        shot(QStringLiteral("3-ring"));
        const Drawn ring = drawn(0);
        QCOMPARE(ring.layout, QStringLiteral("ring"));
        // Square on screen, so the ring is round and not a flattened line;
        // about the strip's length / π.
        QVERIFY2(qAbs(ring.size.width() - ring.size.height()) <= 2.0, qPrintable(describe(ring)));
        QVERIFY2(qAbs(ring.size.width() - before.size.width() / M_PI) <= 3.0, qPrintable(describe(ring)));
        // Rotation 90: the first LED at the right.
        QVERIFY2(ring.first.x() > 0.8 && qAbs(ring.first.y() - 0.5) < 0.15, qPrintable(describe(ring)));
        QCOMPARE(namedProperty("shapeCombo", "currentIndex").toInt(), 2);

        // Rotation on a ring moves the first LED round (90 → 180: bottom);
        // the square stays square.
        activateWithKeyboard("rotationCombo", Qt::Key_Down);
        QTRY_COMPARE(drawn(0).rotation, 180);
        QVERIFY2(drawn(0).first.y() > 0.8, qPrintable(describe(drawn(0))));
        QVERIFY(qAbs(drawn(0).size.width() - drawn(0).size.height()) <= 2.0);

        // Back to Line: a strip again (180: horizontal, first LED right),
        // about as long as the ring's circumference.
        activateWithPopup("shapeCombo", 1);
        QTRY_COMPARE(drawn(0).shape, QStringLiteral("line"));
        const Drawn line = drawn(0);
        QVERIFY2(line.horizontal && line.size.width() > line.size.height() * 4, qPrintable(describe(line)));
        QVERIFY2(qAbs(line.size.width() - ring.size.width() * M_PI) <= 4.0, qPrintable(describe(line)));
        QVERIFY2(line.first.x() > 0.8, qPrintable(describe(line)));

        // The controls follow the selection, after any number of uses.
        clickItem(1);
        QTRY_COMPARE(m_page->property("selectedZone").toInt(), 1);
        QTRY_COMPARE(namedProperty("rotationCombo", "currentIndex").toInt(), 2);
        QCOMPARE(namedProperty("shapeCombo", "currentIndex").toInt(), 1);
        QVERIFY(!namedProperty("reverseCheck", "checked").toBool());
        clickItem(0);
        QTRY_COMPARE(m_page->property("selectedZone").toInt(), 0);
        QTRY_COMPARE(namedProperty("rotationCombo", "currentIndex").toInt(), 2);
        QCOMPARE(namedProperty("shapeCombo", "currentIndex").toInt(), 1);
        clickItem(1);
        QTRY_COMPARE(m_page->property("selectedZone").toInt(), 1);
        activateWithKeyboard("rotationCombo", Qt::Key_Up);
        QTRY_COMPARE(drawn(1).rotation, 90);
        clickItem(0);
        QTRY_COMPARE(m_page->property("selectedZone").toInt(), 0);
        QTRY_COMPARE(namedProperty("rotationCombo", "currentIndex").toInt(), 2);
        clickItem(1);
        QTRY_COMPARE(namedProperty("rotationCombo", "currentIndex").toInt(), 1);
        // A change from elsewhere (the daemon's canvas) reaches the open
        // controls too.
        QTRY_VERIFY(!m_client->canvasBusy());
        m_daemon.canvas = QJsonArray{
            wholeZone(0, QStringLiteral("Channel A1"), 0.25, 0.1, 0.5, 0.08),
            wholeZone(1, QStringLiteral("Channel A2"), 0.25, 0.6, 0.4, 0.06, 270, QStringLiteral("ring"))};
        m_client->loadCanvas();
        QTRY_COMPARE(drawn(1).rotation, 270);
        QTRY_COMPARE(namedProperty("rotationCombo", "currentIndex").toInt(), 3);
        QCOMPARE(namedProperty("shapeCombo", "currentIndex").toInt(), 2);
        QCOMPARE(drawn(1).shape, QStringLiteral("ring"));
    }

    // Strips of a split zone (release 18 "labelled strips"), selected on
    // the canvas and in the list; the properties sit under the strip's row
    // and collapse with its toggle.
    void stripsNestTheirPropertiesUnderTheirRow() {
        auto a = wholeZone(0, QStringLiteral("Channel A1"), 0.1, 0.1, 0.5, 0.06);
        a.insert(QStringLiteral("label"), QStringLiteral("Front"));
        a.insert(QStringLiteral("count"), 7);
        auto b = wholeZone(0, QStringLiteral("Channel A1"), 0.1, 0.4, 0.5, 0.06);
        b.insert(QStringLiteral("label"), QStringLiteral("Back"));
        b.insert(QStringLiteral("first"), 7);
        m_daemon.canvas = QJsonArray{a, b, wholeZone(1, QStringLiteral("Channel A2"), 0.25, 0.6, 0.4, 0.06)};
        m_client->loadCanvas();
        QTRY_VERIFY(stripItem(0, 7) != nullptr);
        QTRY_VERIFY(findNamed(m_page, stripRow(0, 7)) != nullptr);
        QVERIFY(combo("rotationCombo") == nullptr); // nothing selected: no panel

        // Canvas click: selects, expands under the strip's row.
        QQuickItem *target = stripItem(0, 7);
        click(target, QPointF(target->width() * 0.3, target->height() * 0.3));
        QTRY_COMPARE(m_page->property("selectedFirst").toInt(), 7);
        QTRY_VERIFY(combo("rotationCombo") != nullptr);
        QVERIFY(isBelow(combo("rotationCombo"), stripRow(0, 7)));
        QVERIFY(!isBelow(combo("rotationCombo"), stripRow(0, 0)) || rowY(stripRow(0, 0)) < rowY(stripRow(0, 7)));
        QVERIFY(m_canvasHasFocus());
        QQuickItem *toggle = toggleOf(stripRow(0, 7));
        QVERIFY(toggle != nullptr && toggle->isVisible());
        QVERIFY(toggleOf(stripRow(0, 0)) == nullptr || !toggleOf(stripRow(0, 0))->isVisible());
        shot(QStringLiteral("4-strip-expanded"));

        activateWithKeyboard("rotationCombo", Qt::Key_Down);
        QTRY_COMPARE(stripProperty(0, 7, "ledRotation").toInt(), 90);
        QVERIFY(!stripProperty(0, 7, "lineHorizontal").toBool());
        activateWithPopup("shapeCombo", 2);
        QTRY_COMPARE(stripProperty(0, 7, "shape").toString(), QStringLiteral("ring"));
        QTRY_VERIFY(!m_client->canvasBusy());
        QCOMPARE(stripProperty(0, 7, "shape").toString(), QStringLiteral("ring"));

        // Collapse with the toggle: still selected, no properties.
        click(toggleOf(stripRow(0, 7)), QPointF(4, 4));
        QTRY_VERIFY(combo("rotationCombo") == nullptr);
        QCOMPARE(m_page->property("selectedFirst").toInt(), 7);
        QVERIFY(prop(stripItem(0, 7), "selected").toBool());
        QVERIFY(!prop(toggleOf(stripRow(0, 7)), "expanded").toBool());
        // Keyboard on the toggle expands again.
        QVERIFY(toggleOf(stripRow(0, 7)) != nullptr);
        toggleOf(stripRow(0, 7))->forceActiveFocus(Qt::TabFocusReason);
        QTest::keyClick(m_window, Qt::Key_Space);
        QTRY_VERIFY(combo("rotationCombo") != nullptr);
        QCOMPARE(namedProperty("rotationCombo", "currentIndex").toInt(), 1);
        QCOMPARE(namedProperty("shapeCombo", "currentIndex").toInt(), 2);

        // List click on the other strip: selection and panel move there,
        // the canvas item follows.
        clickNamedRow(stripRow(0, 0));
        QTRY_COMPARE(m_page->property("selectedFirst").toInt(), 0);
        QTRY_VERIFY(prop(stripItem(0, 0), "selected").toBool());
        QVERIFY(!prop(stripItem(0, 7), "selected").toBool());
        QTRY_VERIFY(combo("rotationCombo") != nullptr);
        QVERIFY(isBelow(combo("rotationCombo"), stripRow(0, 0)));
        QCOMPARE(namedProperty("rotationCombo", "currentIndex").toInt(), 0);
        QCOMPARE(namedProperty("shapeCombo", "currentIndex").toInt(), 0);
        // Collapsed state does not stick to a new selection.
        click(toggleOf(stripRow(0, 0)), QPointF(4, 4));
        QTRY_VERIFY(combo("rotationCombo") == nullptr);
        clickItem(1);
        QTRY_VERIFY(combo("rotationCombo") != nullptr);
        QVERIFY(isBelow(combo("rotationCombo"), zoneRow(1)));
    }

    // A rectangle the user resized across its axis keeps the hint, and a
    // rotation that fits it does not turn it.
    void manualResizeStillShowsTheAxisHint() {
        m_daemon.canvas = QJsonArray{wholeZone(0, QStringLiteral("Channel A1"), 0.4, 0.1, 0.05, 0.7)};
        m_client->loadCanvas();
        QTRY_VERIFY(qAbs(m_client->placement(HubId, 0, 0).value(QStringLiteral("h")).toDouble() - 0.7) < 1e-6);
        clickItem(0);
        QTRY_VERIFY(m_page->property("selectedAxisMismatch").toBool());
        QTRY_VERIFY(combo("rotationCombo") != nullptr);
        activateWithKeyboard("rotationCombo", Qt::Key_Down);
        QTRY_COMPARE(drawn(0).rotation, 90);
        QVERIFY(!m_page->property("selectedAxisMismatch").toBool());
        const Drawn d = drawn(0);
        QVERIFY2(d.size.height() > d.size.width() * 4, qPrintable(describe(d)));
    }

    // Channel names: rename from the row (placed or not), shown as the
    // row title with OpenRGB's name below, on the canvas, and reset.
    void channelsCanBeRenamed() {
        clickNamedRow(zoneRow(2)); // Channel B7, not placed
        QTRY_COMPARE(m_page->property("selectedZone").toInt(), 2);
        renameZone(2, QStringLiteral("Top of case"));
        QTRY_COMPARE(m_client->channelName(HubId, 2), QStringLiteral("Top of case"));
        QTRY_VERIFY(rowText(zoneRow(2)).startsWith(QStringLiteral("Top of case")));
        renameZone(0, QStringLiteral("Desk edge"));
        QTRY_COMPARE(prop(item(0), "label").toString(), QStringLiteral("Desk edge"));
        QTRY_VERIFY(!m_client->canvasBusy());
        const auto names = m_daemon.zoneNames;
        QCOMPARE(names.size(), 2);
        shot(QStringLiteral("5-renamed-channels"));
        // The OpenRGB name stays visible as the row's second line.
        QVERIFY(prop(findNamed(findNamed(m_page, zoneRow(2)), QStringLiteral("zoneSubtitle")), "text")
                    .toString().startsWith(QStringLiteral("Channel B7")));
        // Reset (the dialog's "Reset name" calls this): OpenRGB's name again.
        m_client->clearChannelName(HubId, 0);
        QTRY_COMPARE(prop(item(0), "label").toString(), QStringLiteral("ARGB Hub — Channel A1"));
        QTRY_VERIFY(rowText(zoneRow(0)).startsWith(QStringLiteral("Channel A1")));
    }

private:
    QQuickItem *item(int zone) const {
        return qobject_cast<QQuickItem *>(
            findNamed(m_page, QStringLiteral("placement/%1/%2/0").arg(HubId).arg(zone)));
    }

    // KWE_LIGHTING_SHOTS=<dir>: saves the window at each step (review aid).
    void shot(const QString &name) {
        const auto dir = qEnvironmentVariable("KWE_LIGHTING_SHOTS");
        if (dir.isEmpty())
            return;
        QTest::qWait(50);
        m_window->grabWindow().save(dir + QLatin1Char('/') + name + QStringLiteral(".png"));
    }

    QQuickItem *stripItem(int zone, int first) const {
        return qobject_cast<QQuickItem *>(
            findNamed(m_page, QStringLiteral("placement/%1/%2/%3").arg(HubId).arg(zone).arg(first)));
    }

    static QVariant prop(QObject *target, const char *name) {
        return target != nullptr ? target->property(name) : QVariant();
    }

    static QString zoneRow(int zone) { return QStringLiteral("zoneRow/%1/%2").arg(HubId).arg(zone); }
    static QString stripRow(int zone, int first) {
        return QStringLiteral("stripRow/%1/%2/%3").arg(HubId).arg(zone).arg(first);
    }

    QVariant namedProperty(const char *name, const char *property) const {
        QObject *target = findNamed(m_page, QString::fromLatin1(name));
        return target != nullptr ? target->property(property) : QVariant();
    }

    // The list row's y in the scene.
    qreal rowY(const QString &row) const {
        auto *target = qobject_cast<QQuickItem *>(findNamed(m_page, row));
        return target != nullptr ? target->mapToScene(QPointF(0, 0)).y() : -1;
    }

    // `control` sits directly below `row` (in the row's own column).
    bool isBelow(QQuickItem *control, const QString &row) const {
        auto *target = qobject_cast<QQuickItem *>(findNamed(m_page, row));
        if (control == nullptr || target == nullptr)
            return false;
        const QQuickItem *column = target->parentItem();
        for (const QQuickItem *p = control; p != nullptr; p = p->parentItem()) {
            if (p == column)
                return control->mapToScene(QPointF(0, 0)).y() > target->mapToScene(QPointF(0, 0)).y();
        }
        return false;
    }

    QQuickItem *toggleOf(const QString &row) const {
        return qobject_cast<QQuickItem *>(findNamed(findNamed(m_page, row), QStringLiteral("expandToggle")));
    }

    QString rowText(const QString &row) const {
        QObject *target = findNamed(m_page, row);
        return target != nullptr ? target->property("text").toString() : QString();
    }

    bool m_canvasHasFocus() const {
        auto *canvas = qobject_cast<QQuickItem *>(findNamed(m_page, QStringLiteral("canvasArea")));
        return canvas != nullptr && canvas->hasActiveFocus();
    }

    void clickNamedRow(const QString &row) {
        auto *target = qobject_cast<QQuickItem *>(findNamed(m_page, row));
        QVERIFY(target != nullptr);
        // On the title, clear of the row's buttons.
        click(target, QPointF(qMin(target->width() / 3, 60.0), target->height() / 2));
    }

    // Opens "Rename channel" from the zone's row, types, presses Return.
    void renameZone(int zone, const QString &name) {
        auto *rename = qobject_cast<QQuickItem *>(findNamed(findNamed(m_page, zoneRow(zone)), QStringLiteral("renameButton")));
        QVERIFY(rename != nullptr);
        click(rename, QPointF(rename->width() / 2, rename->height() / 2));
        QQuickItem *field = nullptr;
        QTRY_VERIFY((field = qobject_cast<QQuickItem *>(findNamed(m_window->contentItem(), QStringLiteral("channelNameField")))) != nullptr);
        QTRY_VERIFY2(field->isVisible(), "dialog not shown");
        QTRY_VERIFY2(field->hasActiveFocus(), qPrintable(QStringLiteral("focus on %1").arg(
            m_window->activeFocusItem() ? QString::fromLatin1(m_window->activeFocusItem()->metaObject()->className()) : QStringLiteral("none"))));
        QTest::keySequence(m_window, QKeySequence::SelectAll);
        for (const QChar c : name)
            QTest::sendKeyEvent(QTest::Click, m_window, Qt::Key_A, QString(c), Qt::NoModifier);
        QTest::keyClick(m_window, Qt::Key_Return);
        QTRY_VERIFY(!field->isVisible());
    }

    QVariant stripProperty(int zone, int first, const char *name) const {
        QQuickItem *target = stripItem(zone, first);
        return target != nullptr ? target->property(name) : QVariant();
    }

    QQuickItem *combo(const char *name) const {
        return qobject_cast<QQuickItem *>(findNamed(m_page, QString::fromLatin1(name)));
    }

    Drawn drawn(int zone) const {
        Drawn out;
        QQuickItem *placement = item(zone);
        if (placement == nullptr)
            return out;
        out.shape = placement->property("shape").toString();
        out.horizontal = placement->property("lineHorizontal").toBool();
        out.size = QSizeF(placement->width(), placement->height());
        out.rotation = placement->property("ledRotation").toInt();
        out.reverse = placement->property("ledReverse").toBool();
        out.layout = placement->property("livePlacement").toMap().value(QStringLiteral("layout")).toString();
        if (auto *first = qobject_cast<QQuickItem *>(findNamed(placement, QStringLiteral("firstLed")))) {
            const QPointF centre = first->mapToItem(placement, QPointF(first->width() / 2, first->height() / 2));
            out.first = QPointF(centre.x() / qMax(1.0, placement->width()),
                                centre.y() / qMax(1.0, placement->height()));
        } else {
            out.first = QPointF(-1, -1);
        }
        return out;
    }

    static QString describe(const Drawn &d) {
        return QStringLiteral("shape=%1 horizontal=%2 first=(%3,%4) size=%5x%6 rotation=%7 reverse=%8 layout=%9")
            .arg(d.shape).arg(d.horizontal).arg(d.first.x(), 0, 'f', 2).arg(d.first.y(), 0, 'f', 2)
            .arg(d.size.width(), 0, 'f', 1).arg(d.size.height(), 0, 'f', 1).arg(d.rotation)
            .arg(d.reverse).arg(d.layout);
    }

    void click(QQuickItem *target, QPointF at) {
        QVERIFY(target != nullptr);
        const QPoint point = target->mapToScene(at).toPoint();
        QTest::mouseClick(m_window, Qt::LeftButton, Qt::NoModifier, point);
    }

    void clickItem(int zone) {
        QQuickItem *target = item(zone);
        QVERIFY(target != nullptr);
        // Away from the bottom-right resize handle.
        click(target, QPointF(target->width() * 0.3, target->height() * 0.3));
    }

    void clickNamed(const char *name) {
        auto *target = qobject_cast<QQuickItem *>(findNamed(m_page, QString::fromLatin1(name)));
        QVERIFY(target != nullptr);
        QVERIFY(target->isVisible());
        click(target, QPointF(target->width() / 2, target->height() / 2));
    }

    void activateWithKeyboard(const char *name, Qt::Key key) {
        QQuickItem *target = combo(name);
        QVERIFY(target != nullptr);
        QVERIFY(target->isVisible());
        target->forceActiveFocus(Qt::TabFocusReason);
        QTRY_VERIFY(target->hasActiveFocus());
        QTest::keyClick(m_window, key);
    }

    void activateWithPopup(const char *name, int index) {
        QQuickItem *target = combo(name);
        QVERIFY(target != nullptr);
        QVERIFY(target->isVisible());
        click(target, QPointF(target->width() / 2, target->height() / 2));
        auto *popup = target->property("popup").value<QObject *>();
        QVERIFY(popup != nullptr);
        QTRY_VERIFY(popup->property("opened").toBool());
        // Click the entry, as a user does (the org.kde.desktop popup is a
        // Menu of MenuItems).
        QQuickItem *entry = nullptr;
        QMetaObject::invokeMethod(popup, "itemAt", Q_RETURN_ARG(QQuickItem *, entry), Q_ARG(int, index));
        QVERIFY(entry != nullptr);
        QTRY_VERIFY(entry->isVisible() && entry->height() > 0);
        click(entry, QPointF(entry->width() / 2, entry->height() / 2));
        QTRY_VERIFY(!popup->property("visible").toBool());
    }

    QTemporaryDir m_root;
    QString m_socketPath;
    FakeLedDaemon m_daemon;
    StubCatalog m_catalog;
    std::unique_ptr<LedSyncClient> m_client;
    std::unique_ptr<StubApplyClient> m_apply;
    std::unique_ptr<QQmlApplicationEngine> m_engine;
    QQuickWindow *m_window = nullptr;
    QObject *m_page = nullptr;
};

QTEST_MAIN(LightingPageTest)
#include "lightingpagetest.moc"
