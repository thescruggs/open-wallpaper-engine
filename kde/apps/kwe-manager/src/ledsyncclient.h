// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <QByteArray>
#include <QJsonArray>
#include <QJsonObject>
#include <QList>
#include <QLocalSocket>
#include <QObject>
#include <QSet>
#include <QStringList>
#include <QTimer>
#include <QVariantList>
#include <QVariantMap>

// OpenRGB L4: the manager's view of daemon LED sync (docs/SUPERVISOR_API_V1.md
// "LED sync"). Reads `led.status` (polled by the Settings page only while it
// is visible), calls `led.reprobe` ("Check again"), and writes LED settings
// through `settings.set {"led": {...only the changed fields...}}`.
//
// The daemon is the source of truth: every answer (status or settings.set)
// replaces the mirrored settings. Edits are applied optimistically so the
// controls do not jump back mid-drag, merged into one pending patch and sent
// after a short debounce so slider drags do not flood the daemon.
//
// Transport mirrors SettingsClient: one request per connection,
// newline-delimited JSON, a bounded queue, a per-request timeout.
//
// Lighting canvas (docs/backlog/OPENRGB_CANVAS.md slice C3): the zone
// placements on the wallpaper frame, read with `led.canvas.get` and written
// as a whole with a debounced `led.canvas.set`. Edits are local and
// optimistic until the daemon answers; the daemon's effective canvas then
// replaces them. Placements of devices that are not listed right now (an
// unplugged device) are kept and sent back unchanged. Edits are refused until
// the canvas has been loaded once, so a write can never replace a canvas the
// manager has not seen. `led.identify` flashes one zone (or one part of it).
//
// Parts: a placement covers a labelled LED sub-range of its zone
// (`label`, `first`, `count`; count 0 = from first to the end of the zone,
// first 0 + count 0 = the whole zone). A placement is identified by
// (device, zone, first); parts of one zone never overlap. The three fields
// are left off the wire for a whole-zone placement without a label, so a
// daemon from before parts keeps accepting such canvases.
//
// Channel names: the canvas also carries the user's names for zones
// (`zone_names`), edited with setChannelName and written by the same
// debounced led.canvas.set; the key is left off the wire while no zone is
// named, so an older daemon keeps accepting the canvas.
class LedSyncClient final : public QObject {
    Q_OBJECT
    // "loading" (no answer yet), "ready", "unsupported" (older daemon without
    // the led.* methods), "unavailable" (daemon without its supervisor),
    // "unreachable" (no daemon answer).
    Q_PROPERTY(QString support READ support NOTIFY supportChanged)
    Q_PROPERTY(bool busy READ busy NOTIFY busyChanged)
    Q_PROPERTY(QString errorMessage READ errorMessage NOTIFY errorMessageChanged)

    // Daemon state (`led.status` state / reason / paused).
    Q_PROPERTY(QString state READ state NOTIFY statusChanged)
    Q_PROPERTY(QString reason READ reason NOTIFY statusChanged)
    Q_PROPERTY(bool paused READ paused NOTIFY statusChanged)
    // Worker-side details; meaningful only while hasWorkerStatus.
    Q_PROPERTY(bool hasWorkerStatus READ hasWorkerStatus NOTIFY statusChanged)
    Q_PROPERTY(int protocolVersion READ protocolVersion NOTIFY statusChanged)
    Q_PROPERTY(int sdkPort READ sdkPort NOTIFY statusChanged)
    Q_PROPERTY(bool audioFresh READ audioFresh NOTIFY statusChanged)
    // Fresh frames that carry no sound (`audio.silent`, review fixes C1):
    // with audioFresh, "nothing is playing".
    Q_PROPERTY(bool audioSilent READ audioSilent NOTIFY statusChanged)
    Q_PROPERTY(int deviceCount READ deviceCount NOTIFY statusChanged)
    // Devices the worker drives right now (`driven_count`); -1 when the
    // worker does not report it (older worker).
    Q_PROPERTY(int drivenCount READ drivenCount NOTIFY statusChanged)
    Q_PROPERTY(bool devicesTruncated READ devicesTruncated NOTIFY statusChanged)
    // [{id, name, vendor, leds, controlled, whiteActive, zones}], at most
    // what the daemon lists. whiteActive: white was sent to this held device.
    // zones: [{index, name, hasName, kind ("single"|"linear"|"matrix"|
    // "unknown"), leds, ledsMin, ledsMax, matrixHeight, matrixWidth}]; name
    // falls back to "Zone N" (hasName false) for an older daemon.
    // Notified only when the list really changed, so a view built on it
    // (Lighting page device list) is not reset by every poll.
    Q_PROPERTY(QVariantList devices READ devices NOTIFY devicesChanged)
    // Bumped on every devicesChanged: a cheap binding dependency for
    // per-item helpers (isPlacementStale) without copying the list.
    Q_PROPERTY(int devicesRevision READ devicesRevision NOTIFY devicesChanged)

    // Effective settings (daemon answer, overlaid by not-yet-acknowledged
    // local edits).
    Q_PROPERTY(bool enabled READ enabled NOTIFY settingsChanged)
    Q_PROPERTY(QString mode READ mode NOTIFY settingsChanged)
    Q_PROPERTY(int brightness READ brightness NOTIFY settingsChanged)
    Q_PROPERTY(int rateHz READ rateHz NOTIFY settingsChanged)
    Q_PROPERTY(QStringList disabledDevices READ disabledDevices NOTIFY settingsChanged)
    // Lights go off (black) while every display is powered down.
    Q_PROPERTY(bool offWhenDisplayOff READ offWhenDisplayOff NOTIFY settingsChanged)
    // Game mode: the lights follow the screen while an app is fullscreen.
    Q_PROPERTY(bool gameMode READ gameMode NOTIFY settingsChanged)
    // White light hold: the devices in whiteDevices leave LED sync and stay
    // white while on. Also toggled outside the manager (global shortcut); the
    // status poll picks that up. A disabled device is never touched.
    Q_PROPERTY(bool whiteLight READ whiteLight WRITE setWhiteLight NOTIFY settingsChanged)
    Q_PROPERTY(QStringList whiteDevices READ whiteDevices NOTIFY settingsChanged)
    // Colour temperature of the white light in kelvin.
    Q_PROPERTY(int whiteTemperature READ whiteTemperature NOTIFY settingsChanged)
    // Full brightness: whiteDevices keep the wallpaper's colours at full
    // output. Never on together with whiteLight; each turns the other off.
    Q_PROPERTY(bool fullBrightness READ fullBrightness WRITE setFullBrightness NOTIFY settingsChanged)

    // Review fixes C2 (R7): the state row shows "Paused" only for the
    // documented `off` + reason `paused`; `off` with no reason is the user's
    // own mode Off, whatever the raw `paused` verdict says.
    Q_PROPERTY(bool showsPaused READ showsPaused NOTIFY statusChanged)
    // Review fixes C2 (R1): the audio hint under the state row: "" (none),
    // "nothing_playing" (audio arrives but is silent) or "no_audio" (no
    // audio frames reach LED sync) — only while enabled, in an audio mode
    // and connected (`active`).
    Q_PROPERTY(QString audioHint READ audioHint NOTIFY audioHintChanged)

    // "Check again": false while a reprobe is in flight or the daemon's rate
    // limit (or our own matching cooldown) is running.
    Q_PROPERTY(bool canReprobe READ canReprobe NOTIFY reprobeChanged)

    // Lighting canvas. canvasState: "idle" (not asked yet), "loading",
    // "ready", "unsupported" (daemon without led.canvas.*), "failed" (no
    // usable answer; loadCanvas() asks again).
    Q_PROPERTY(QString canvasState READ canvasState NOTIFY canvasStateChanged)
    // [{device, zone, zoneName, label, first, count, x, y, w, h, rotation,
    // reverse, layout}], normalised 0..1, origin top-left; local edits
    // included. first/count are zero-based LED indexes within the zone.
    Q_PROPERTY(QVariantList placements READ placements NOTIFY canvasChanged)
    // "device/zone/first" of every placement, in canvas order; notified only when
    // the set or order of placements changes (not on a geometry edit), so
    // a Repeater keyed on it keeps its delegates (and a drag in progress)
    // across canvas refreshes.
    Q_PROPERTY(QStringList placementKeys READ placementKeys NOTIFY placementKeysChanged)
    // Bumped on every canvasChanged (cheap binding dependency).
    Q_PROPERTY(int canvasRevision READ canvasRevision NOTIFY canvasChanged)
    // The worker's own view of the canvas (`worker_status.canvas`): how many
    // placements match no live zone (-1 = not reported), and the last
    // canvas file load failure ("" = none).
    Q_PROPERTY(int canvasStale READ canvasStale NOTIFY statusChanged)
    Q_PROPERTY(QString canvasLoadError READ canvasLoadError NOTIFY statusChanged)
    // A canvas edit is waiting for its debounce or the daemon's answer.
    Q_PROPERTY(bool canvasBusy READ canvasBusy NOTIFY canvasBusyChanged)
    // Last canvas / identify failure; cleared by the next accepted write.
    Q_PROPERTY(QString canvasError READ canvasError NOTIFY canvasErrorChanged)
    Q_PROPERTY(int maxPlacements READ maxPlacements CONSTANT)

public:
    static constexpr int DebounceMilliseconds = 300;
    static constexpr int RequestTimeoutMilliseconds = 5000;
    static constexpr int ReprobeCooldownMilliseconds = 2000;
    static constexpr int MaxReprobeCooldownMilliseconds = 10000;
    static constexpr int MaxPlacements = 256;
    static constexpr int MaxWhiteDevices = 32;
    // Protocol WHITE_TEMPERATURE_MIN_K / _MAX_K; the maximum is neutral.
    static constexpr int MinWhiteTemperature = 2200;
    static constexpr int MaxWhiteTemperature = 6500;
    static constexpr double MinPlacementSize = 0.01;
    // Protocol MAX_ZONE_INDEX: zone indexes 0..=63.
    static constexpr int MaxZoneIndex = 63;
    // Text fields are cut to this many Unicode code points, like the
    // worker's `cut` (zone names are compared after it).
    static constexpr int MaxTextLength = 80;
    // Geometry closer than this counts as unchanged (the daemon answers
    // f32 values; ours are doubles rounded to 4 decimals).
    static constexpr double GeometryTolerance = 5e-5;
    // Upper bound for flushPending() at quit.
    static constexpr int QuitFlushMilliseconds = 1500;
    // Part bounds of the daemon contract.
    static constexpr int MaxPartFirst = 8191;
    static constexpr int MaxPartCount = 8192;
    // Protocol MAX_ZONE_NAMES.
    static constexpr int MaxZoneNames = 256;

    explicit LedSyncClient(QString socketPath, QObject *parent = nullptr);

    QString support() const { return m_support; }
    bool busy() const { return m_busy; }
    QString errorMessage() const { return m_errorMessage; }
    QString state() const { return m_state; }
    QString reason() const { return m_reason; }
    bool paused() const { return m_paused; }
    bool hasWorkerStatus() const { return m_hasWorkerStatus; }
    int protocolVersion() const { return m_protocolVersion; }
    int sdkPort() const { return m_sdkPort; }
    bool audioFresh() const { return m_audioFresh; }
    bool audioSilent() const { return m_audioSilent; }
    bool showsPaused() const;
    QString audioHint() const;
    int deviceCount() const { return m_deviceCount; }
    int drivenCount() const { return m_drivenCount; }
    bool devicesTruncated() const { return m_devicesTruncated; }
    QVariantList devices() const { return m_devices; }
    int devicesRevision() const { return m_devicesRevision; }
    bool enabled() const;
    QString mode() const;
    int brightness() const;
    int rateHz() const;
    bool offWhenDisplayOff() const;
    bool gameMode() const;
    bool whiteLight() const;
    QStringList whiteDevices() const;
    int whiteTemperature() const;
    bool fullBrightness() const;
    QStringList disabledDevices() const;
    bool canReprobe() const { return !m_reprobeInFlight && !m_reprobeCooldown.isActive(); }
    QString canvasState() const { return m_canvasState; }
    QVariantList placements() const;
    QStringList placementKeys() const { return m_placementKeys; }
    int canvasRevision() const { return m_canvasRevision; }
    int canvasStale() const { return m_canvasStale; }
    QString canvasLoadError() const { return m_canvasLoadError; }
    bool canvasBusy() const { return m_canvasBusy; }
    QString canvasError() const { return m_canvasError; }
    int maxPlacements() const { return MaxPlacements; }

    // Polls led.status; a no-op while a status request is already pending.
    Q_INVOKABLE void refresh();
    Q_INVOKABLE void reprobe();
    Q_INVOKABLE void setEnabled(bool enabled);
    Q_INVOKABLE void setMode(const QString &mode);
    Q_INVOKABLE void setBrightness(int percent);
    Q_INVOKABLE void setRateHz(int hz);
    Q_INVOKABLE void setOffWhenDisplayOff(bool enabled);
    Q_INVOKABLE void setGameMode(bool enabled);
    Q_INVOKABLE void setWhiteLight(bool on);
    Q_INVOKABLE void setWhiteTemperature(int kelvin);
    Q_INVOKABLE void setFullBrightness(bool on);
    // In or out of whiteDevices; refused (errorMessage) past MaxWhiteDevices.
    Q_INVOKABLE void setWhiteDevice(const QString &id, bool selected);
    Q_INVOKABLE void setDeviceEnabled(const QString &id, bool enabled);
    Q_INVOKABLE bool isDeviceEnabled(const QString &id) const;
    // Sends any debounced edit (settings and canvas) now (tests; the pages
    // also call it on hide).
    Q_INVOKABLE void flush();
    // flush(), then waits (nested event loop) until every settings and
    // canvas write was answered or failed, at most timeoutMilliseconds.
    // Returns false when writes were still pending at the deadline. For
    // quit: edits inside the debounce window are not lost.
    bool flushPending(int timeoutMilliseconds = QuitFlushMilliseconds);
    // `text` cut to `max` Unicode code points (never splits a surrogate
    // pair), matching the worker's `cut` (chars().take(80)).
    static QString cutCodePoints(const QString &text, int max = MaxTextLength);

    // Lighting canvas.
    Q_INVOKABLE void loadCanvas();
    // Sets the geometry of the part (device, zone, first), keeping its
    // label and count; a part not placed yet is added with count 0 ("to
    // the end of the zone") and no label, refused (canvasError) when it
    // would overlap another part of the zone. The rect is clamped inside
    // the frame (w, h >= 0.01), rotation snaps to 0/90/180/270 and an
    // unknown layout becomes "auto". Ignored until the canvas is loaded.
    Q_INVOKABLE void setPlacement(const QString &device, int zone, int first, double x, double y,
                                  double w, double h, int rotation, bool reverse,
                                  const QString &layout);
    Q_INVOKABLE void removePlacement(const QString &device, int zone, int first);
    Q_INVOKABLE void resetCanvas();
    // The placement of (device, zone, first), or an empty map.
    Q_INVOKABLE QVariantMap placement(const QString &device, int zone, int first) const;
    Q_INVOKABLE bool isPlaced(const QString &device, int zone, int first) const;
    // Every placement of (device, zone), sorted by first.
    Q_INVOKABLE QVariantList zoneParts(const QString &device, int zone) const;
    // The zone has a placement other than one whole-zone placement.
    Q_INVOKABLE bool isZoneSplit(const QString &device, int zone) const;
    // Sets the label of one part (cut to 80 code points, trimmed); "" for
    // none. Also the "Rename" of a whole-zone placement (first 0).
    Q_INVOKABLE void setPartLabel(const QString &device, int zone, int first, const QString &label);
    // "" when `parts` ([{label, first, count}]) is a valid set of parts for
    // the zone, otherwise a readable reason: overlapping or duplicate
    // starts, out of the protocol bounds, beyond the listed zone's LED
    // count, or more than maxPlacements placements in total.
    Q_INVOKABLE QString validateParts(const QString &device, int zone, const QVariantList &parts) const;
    // Replaces every part of the zone by `parts`. A part whose first is
    // unchanged keeps its geometry, rotation, reverse and layout; a new part
    // gets a default rectangle that is not exactly on top of another one.
    // Returns "" on success or validateParts' reason (nothing changes).
    Q_INVOKABLE QString splitZone(const QString &device, int zone, const QVariantList &parts);
    // Back to one whole-zone placement (no label) with the geometry of the
    // zone's lowest part. No-op for an unplaced or already whole zone.
    Q_INVOKABLE void mergeZone(const QString &device, int zone);
    // The LEDs the part drives (the worker's n): count, or zone leds -
    // first for count 0, clamped to the zone; 0 when first is beyond the
    // zone; -1 when the zone is not listed.
    Q_INVOKABLE int partLedCount(const QString &device, int zone, int first) const;
    // The part reaches past the end of the listed zone (the worker clamps
    // it): a mild hint, not stale.
    Q_INVOKABLE bool isPartClamped(const QString &device, int zone, int first) const;
    // The placement's stored zone_name no longer matches the listed zone at
    // that index (renamed / reordered), the index is beyond the device's
    // (complete) zone list, or the part starts beyond the zone's current
    // LED count: the worker ignores it (counted in canvas.stale). False for
    // unlisted devices; the name check is skipped for an empty zone_name
    // or a listed zone without a name.
    Q_INVOKABLE bool isPlacementStale(const QString &device, int zone, int first) const;
    // Rewrites the zone_name of every part of the zone to the listed
    // zone's current name.
    Q_INVOKABLE void relinkPlacement(const QString &device, int zone);
    // Channel (zone) names: the user's name for a zone, independent of its
    // placements (canvas `zone_names`, display only). channelName is "" when
    // the zone has none or its entry is stale (made for a zone OpenRGB now
    // lists under another name: the entry is kept untouched until renamed).
    Q_INVOKABLE QString channelName(const QString &device, int zone) const;
    Q_INVOKABLE bool isChannelNameStale(const QString &device, int zone) const;
    // Sets the name (trimmed, cut to 80 code points); "" removes it.
    // Entries of other zones, unplugged devices included, are kept.
    // Ignored until the canvas is loaded.
    Q_INVOKABLE void setChannelName(const QString &device, int zone, const QString &name);
    Q_INVOKABLE void clearChannelName(const QString &device, int zone) { setChannelName(device, zone, {}); }
    // Flashes the zone, or only LEDs [first, first + count) of it (count 0
    // = to the end) when first > 0 or count > 0.
    Q_INVOKABLE void identify(const QString &device, int zone, int first = 0, int count = 0);
    Q_INVOKABLE void flushCanvas();

signals:
    void supportChanged();
    void busyChanged();
    void errorMessageChanged();
    void statusChanged();
    void devicesChanged();
    void placementKeysChanged();
    void settingsChanged();
    void reprobeChanged();
    void audioHintChanged();
    void canvasStateChanged();
    void canvasChanged();
    void canvasBusyChanged();
    void canvasErrorChanged();
    // led.identify was accepted ({"sent": true}).
    void identifySent(const QString &device, int zone);

private:
    enum class Kind { Status, Reprobe, Set, CanvasGet, CanvasSet, Identify };
    struct Pending {
        Kind kind = Kind::Status;
        QJsonObject params;
    };

    void enqueue(Pending pending);
    void begin(Pending pending);
    void writeRequest();
    void consumeResponse();
    void finishCurrent();
    void failTransport(const QString &error);
    void drainQueue();
    void setBusy(bool busy);
    void setError(const QString &error);
    void setSupport(const QString &support);
    void applyStatus(const QJsonObject &status);
    void applySettings(const QJsonObject &led);
    void applyReprobe(const QJsonObject &result);
    void handleFailure(Kind kind, const QString &error, const QString &detail);
    void editPatch(const QString &key, const QJsonValue &value);
    bool hasQueued(Kind kind) const;
    static bool isCanvasKind(Kind kind);
    void handleCanvasFailure(Kind kind, const QString &error, const QString &detail);
    void applyCanvasAnswer(Kind kind, const QJsonObject &result, const QJsonObject &params);
    void settleCanvas();
    void canvasEdited();
    bool writesPending() const;
    void editCanvas(QJsonArray placements);
    int placementIndex(const QString &device, int zone, int first) const;
    int zoneNameIndex(const QString &device, int zone) const;
    QString zoneNameFor(const QString &device, int zone) const;
    // The listed zone's LED count, or -1 (device or zone not listed).
    int zoneLeds(const QString &device, int zone) const;
    void setCanvasState(const QString &state);
    void setCanvasBusy(bool busy);
    void setCanvasError(const QString &error);

    QString m_socketPath;
    QLocalSocket m_socket;
    QByteArray m_buffer;
    QList<Pending> m_queue;
    Pending m_current;
    bool m_inFlight = false;
    int m_requestSerial = 0;
    QTimer m_timeout;
    QTimer m_debounce;
    QTimer m_reprobeCooldown;
    QTimer m_followUp;
    bool m_reprobeInFlight = false;
    // The current errorMessage is a rejected settings.set (kept until the
    // next accepted write, not cleared by status polls).
    bool m_errorFromSet = false;

    QString m_support = QStringLiteral("loading");
    bool m_busy = false;
    QString m_errorMessage;

    QString m_state;
    QString m_reason;
    bool m_paused = false;
    bool m_hasWorkerStatus = false;
    int m_protocolVersion = 0;
    int m_sdkPort = 0;
    bool m_audioFresh = false;
    bool m_audioSilent = false;
    int m_deviceCount = 0;
    int m_drivenCount = -1;
    bool m_devicesTruncated = false;
    QVariantList m_devices;
    // Per device id: the zone list was cut (zones_truncated or the
    // manager's own MaxZonesPerDevice), so a high index cannot be judged.
    QSet<QString> m_zonesIncomplete;
    int m_devicesRevision = 0;
    int m_canvasStale = -1;
    QString m_canvasLoadError;

    // Daemon-confirmed settings.
    QJsonObject m_settings;
    // Edits not yet sent (debouncing) and edits sent but not yet answered;
    // both overlay m_settings so the controls stay where the user put them.
    QJsonObject m_patch;
    QJsonObject m_sentPatch;

    // Lighting canvas: the daemon's effective placements and the local view
    // (confirmed + edits not yet answered).
    QString m_canvasState = QStringLiteral("idle");
    QJsonArray m_canvasConfirmed;
    QJsonArray m_canvasLocal;
    // Canvas `zone_names` (confirmed / local), [{device, zone, zone_name,
    // name}]; sent only while non-empty.
    QJsonArray m_zoneNamesConfirmed;
    QJsonArray m_zoneNamesLocal;
    QStringList m_placementKeys;
    int m_canvasRevision = 0;
    bool m_canvasDirty = false;
    bool m_canvasBusy = false;
    QString m_canvasError;
    QTimer m_canvasDebounce;
};
