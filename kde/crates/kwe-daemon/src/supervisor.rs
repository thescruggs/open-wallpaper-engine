// SPDX-License-Identifier: GPL-3.0-or-later
//! Original bounded renderer-process supervisor.
//!
//! Upstream projects in `THIRD_PARTY.yml` informed the process-isolation goal,
//! but this state machine, persistence format, and implementation are original.

use std::{
    collections::{BTreeMap, BTreeSet},
    ffi::OsString,
    fs::{self, OpenOptions},
    io::{self, Read},
    os::unix::{
        fs::{OpenOptionsExt, PermissionsExt},
        io::AsRawFd,
        process::{CommandExt, ExitStatusExt},
    },
    path::{Path, PathBuf},
    process::{Child, ChildStderr, ChildStdin, ChildStdout, Command as ProcessCommand, Stdio},
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicU64, Ordering},
        mpsc::{self, Receiver, SyncSender, TrySendError},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

use crate::capture::{ScreenCapture, ScreenCaptureStatus};
use crate::grants::{Grant, GrantPatch, GrantStore};
use crate::led::{IdentifyRefusal, LedManager, LedStatusReport, LedWorkerConfig, ReprobeOutcome};
use crate::led_canvas::CanvasStore;
use crate::occlusion::{OcclusionDetector, OcclusionDetectorStatus};
#[cfg(test)]
use crate::persist::unix_nanos;
use crate::persist::{atomic_write, ensure_private_dir, unix_seconds};
use crate::settings::{
    LedPatch, LedSettings, RendererDefaults, RendererDefaultsPatch, SettingsStore,
};
use anyhow::{Context, Result, anyhow, bail};
use kwe_core::{preflight_scene, preflight_video, preflight_web};
use kwe_frame_protocol::{FrameSnapshot, FrameSpec, ProtocolError, SharedFrameReader};
use kwe_input_protocol::{
    AudioFrame, MAX_MESSAGE_BYTES as MAX_INPUT_MESSAGE_BYTES, MediaState, PointerButton,
    PointerMessage, PointerPhase, RenderPause, decode_ack_line, encode_audio_frame,
    encode_media_state, encode_pointer_line, encode_render_pause,
};
use kwe_led_protocol::Canvas;
use serde::{Deserialize, Serialize};

const COMMAND_CAPACITY: usize = 16;
const COMMAND_TIMEOUT: Duration = Duration::from_secs(5);
/// Bounded-rate log for grant-gated audio drops: first 5, then every
/// thousandth, so an ungranted wallpaper's capture stream cannot flood the
/// daemon log (mirrors the renderer-less drop counter in main.rs).
const AUDIO_GRANT_DROP_LOG_EVERY: u64 = 1000;
static AUDIO_GRANT_DROP_LOGS: AtomicU64 = AtomicU64::new(0);

fn log_audio_grant_drop() {
    let calls = AUDIO_GRANT_DROP_LOGS.fetch_add(1, Ordering::Relaxed);
    if calls < 5 || calls.is_multiple_of(AUDIO_GRANT_DROP_LOG_EVERY) {
        eprintln!(
            "event=audio.forward.grant_drop detail=wallpaper has no audio grant, frames dropped latest-wins"
        );
    }
}
const POLL_INTERVAL: Duration = Duration::from_millis(40);
const MAX_RECORDS: usize = 256;
/// Renderer contract exit codes that mean "refused", not "crashed" (B4).
const EXIT_BACKEND_REJECT: i32 = 73;
const EXIT_NO_DRAWABLE_CONTENT: i32 = 74;
const MAX_STATE_BYTES: u64 = 1024 * 1024;
const MAX_SUPERVISED_MAPPING_BYTES: u64 = 128 * 1024 * 1024;
/// How often the live renderer's frame is re-persisted as the last-good
/// still. Each save copies the frame, encodes a PPM and fsyncs it to the
/// state directory on the supervisor thread (several MB; at 30 s this was
/// ~16 GB/day of writes for a fallback image), so it is deliberately rare:
/// promotion and display ack always persist regardless of this interval.
const SNAPSHOT_INTERVAL: Duration = Duration::from_secs(300);
const MAX_ACK_BUFFER_BYTES: usize = 1024;
const MAX_ACK_READ_BYTES_PER_TICK: usize = 4096;
/// Bounded diagnostics: 64 complete lines or 16 KiB, whichever binds first.
const STDERR_RING_LINES: usize = 64;
const STDERR_RING_BYTES: usize = 16 * 1024;
/// Per-tick drain budget equals the pipe capacity (64 KiB) so a chatty
/// renderer's write(2) never blocks on our reader and trips frame_timeout;
/// the ring still bounds memory regardless of how much is drained.
const STDERR_READ_BYTES_PER_TICK: usize = 64 * 1024;

/// Renderer binary families the supervisor can launch. Each kind carries its
/// own binary path, startup timeout, and resource budget so the heavy web
/// renderer cannot be throttled by the test renderer's constraints.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum RendererKind {
    Test,
    Video,
    Web,
    Scene,
}

impl RendererKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Test => "test",
            Self::Video => "video",
            Self::Web => "web",
            Self::Scene => "scene",
        }
    }
}

/// Validated content handed to a renderer kind through `--content`.
#[derive(Debug, Clone)]
pub enum ContentSpec {
    Video { path: PathBuf },
    Web { root: PathBuf },
    Scene { path: PathBuf },
}

#[derive(Debug, Clone)]
pub struct SupervisorConfig {
    /// Per-kind renderer binaries. A kind may be absent; requesting it to
    /// spawn then fails closed instead of launching the wrong binary.
    pub renderer_paths: BTreeMap<RendererKind, PathBuf>,
    pub runtime_dir: PathBuf,
    pub state_dir: PathBuf,
    /// Per-kind startup deadlines in milliseconds; every kind must be present.
    pub startup_timeout_ms_by_kind: BTreeMap<RendererKind, u64>,
    pub frame_timeout: Duration,
    pub stop_grace: Duration,
    pub restart_delay: Duration,
    pub canary_duration: Duration,
    pub handoff_timeout: Duration,
    pub max_failures: u32,
    /// Web renderers: session-scoped liveness probe interval in ms (the
    /// worker probes the page's renderer main thread; a page wedged after
    /// first paint otherwise looks alive forever behind the keepalive).
    pub web_heartbeat_ms: u64,
    /// Web renderers: consecutive heartbeat failures before exit 73.
    pub web_heartbeat_max_failures: u32,
    /// Per-kind pre-exec resource ceilings; every kind must be present.
    pub resource_limits_by_kind: BTreeMap<RendererKind, RendererResourceLimits>,
    /// The Wallpaper Engine assets root (S1), passed to the scene worker
    /// as `--assets-dir` when set. `None` when not configured/detected —
    /// scene model layers then only resolve against assets the scene
    /// itself carries (pkg entries / its own directory).
    pub scene_assets_dir: Option<PathBuf>,
    /// SR-3b: `kwe-shader-compiler` (SR-3a's killable shader-compile
    /// helper), passed to the scene worker as `--shader-helper` when set
    /// — resolved beside the daemon's own executable
    /// (`default_shader_helper_path`, main.rs), same pattern as
    /// `default_inspector_path`. `None` when `current_exe()` fails; the
    /// flag is simply omitted in that case (the renderer's OWN sibling-
    /// resolution fallback then applies, so this is a belt-and-suspenders
    /// default, not the only path to a working helper). Scene kind only —
    /// no other renderer kind ever compiles a material shader.
    pub shader_helper_path: Option<PathBuf>,
    /// F3: the `kwe-occlusion-worker` helper and the daemon socket it
    /// reports back to. `None` disables the automatic KWin-backed detector;
    /// the pause policy then only reacts to explicit `occlusion.report`
    /// calls (tests, alternative detectors).
    pub occlusion_worker: Option<OcclusionWorkerConfig>,
    /// F4: the `kwe-display-power-worker` helper and the daemon socket it
    /// reports back to. `None` disables the automatic detector; the policy
    /// then only reacts to explicit `display.power.report` calls.
    pub display_power_worker: Option<OcclusionWorkerConfig>,
    /// Game mode: the `kwe-capture-worker` helper. `None`
    /// (`--no-capture-worker`) leaves game mode without a screen source:
    /// a covered desktop then hands the lights back as it always did.
    pub capture_worker: Option<PathBuf>,
    /// OpenRGB L3: the `kwe-led-worker` launch parameters. `None`
    /// (`--no-led-worker`) leaves LED sync permanently `worker_unavailable`
    /// (`not_configured`); the settings still persist.
    pub led_worker: Option<LedWorkerConfig>,
    /// Review fixes B / C2 (R1): "LED sync demands capture now"
    /// (`LedManager::audio_demand`: audio mode, connected to an OpenRGB
    /// server, not paused, debounced), published every tick for the audio
    /// capture service, which runs capture while this OR `--audio-capture`
    /// holds.
    pub led_audio_demand: Arc<AtomicBool>,
}

/// F3 detector launch parameters (see `occlusion.rs`).
#[derive(Debug, Clone)]
pub struct OcclusionWorkerConfig {
    pub worker_path: PathBuf,
    pub socket: PathBuf,
}

#[derive(Debug, Clone, Copy, Serialize)]
pub struct RendererResourceLimits {
    pub address_space_mib: u64,
    pub file_size_mib: u64,
    pub open_files: u64,
    pub processes: u64,
    pub core_dump_bytes: u64,
}

impl RendererResourceLimits {
    fn validate(self) -> Result<Self> {
        // The address-space bound tops out at 256 GiB: chromium 151 needs a
        // ~128 GiB budget (V8 sandbox reservations; docs/BETA_M2.md M2b).
        if !(256..=262_144).contains(&self.address_space_mib)
            || !(129..=1024).contains(&self.file_size_mib)
            || !(32..=4096).contains(&self.open_files)
            || !(64..=32_768).contains(&self.processes)
            || self.core_dump_bytes != 0
        {
            bail!("renderer resource limits are outside their safety bounds");
        }
        Ok(self)
    }
}

impl SupervisorConfig {
    pub fn validate(mut self) -> Result<Self> {
        for (kind, path) in std::mem::take(&mut self.renderer_paths) {
            // Canonicalize whatever binaries exist now; absent kinds stay
            // unresolved and fail closed at spawn time instead of blocking
            // daemon startup on an uninstalled renderer family.
            match fs::canonicalize(&path) {
                Ok(canonical) => {
                    if !canonical.is_file() {
                        bail!(
                            "renderer executable for kind {} is not a regular file: {}",
                            kind.as_str(),
                            canonical.display()
                        );
                    }
                    self.renderer_paths.insert(kind, canonical);
                }
                Err(error) if error.kind() == io::ErrorKind::NotFound => {
                    self.renderer_paths.insert(kind, path);
                }
                Err(error) => {
                    return Err(error).with_context(|| {
                        format!(
                            "resolve renderer executable for kind {}: {}",
                            kind.as_str(),
                            path.display()
                        )
                    });
                }
            }
        }
        if self.frame_timeout.is_zero()
            || self.stop_grace.is_zero()
            || self.canary_duration.is_zero()
            || self.handoff_timeout.is_zero()
            || self.max_failures == 0
            || self.max_failures > 10
        {
            bail!("supervisor deadlines and failure budget must be bounded and non-zero");
        }
        if !(250..=60_000).contains(&self.web_heartbeat_ms)
            || !(1..=10).contains(&self.web_heartbeat_max_failures)
        {
            bail!("web heartbeat interval and failure budget must be bounded");
        }
        for (kind, timeout_ms) in &self.startup_timeout_ms_by_kind {
            if !(100..=30_000).contains(timeout_ms) {
                bail!(
                    "startup timeout for renderer kind {} is outside 100..=30000 ms",
                    kind.as_str()
                );
            }
        }
        for kind in [
            RendererKind::Test,
            RendererKind::Video,
            RendererKind::Web,
            RendererKind::Scene,
        ] {
            if !self.startup_timeout_ms_by_kind.contains_key(&kind) {
                bail!(
                    "missing startup timeout for renderer kind {}",
                    kind.as_str()
                );
            }
            if !self.resource_limits_by_kind.contains_key(&kind) {
                bail!(
                    "missing resource limits for renderer kind {}",
                    kind.as_str()
                );
            }
        }
        for (kind, limits) in &mut self.resource_limits_by_kind {
            *limits = limits
                .validate()
                .with_context(|| format!("resource limits for renderer kind {}", kind.as_str()))?;
        }
        ensure_private_dir(&self.runtime_dir)?;
        ensure_private_dir(&self.state_dir)?;
        Ok(self)
    }

    /// The binary for `kind`, or an error when it was never configured.
    fn renderer_path_for(&self, kind: RendererKind) -> Result<PathBuf> {
        self.renderer_paths
            .get(&kind)
            .cloned()
            .with_context(|| format!("no renderer binary configured for kind {}", kind.as_str()))
    }

    /// Per-kind startup deadline. `validate()` guarantees every kind is
    /// present, so this lookup cannot miss on a validated config.
    fn startup_timeout_for(&self, kind: RendererKind) -> Duration {
        Duration::from_millis(self.startup_timeout_ms_by_kind[&kind])
    }

    /// Per-kind pre-exec resource ceilings, with the same guaranteed presence.
    fn resource_limits_for(&self, kind: RendererKind) -> RendererResourceLimits {
        self.resource_limits_by_kind[&kind]
    }
}

/// How a wallpaper's picture maps onto the output (BETA F1,
/// `docs/backlog/WALLPAPER_SCALING_MODES.md`). The same mode travels to two
/// places: the renderer (content → frame canvas: the video renderer's
/// letterbox/crop/stretch of the clip, the scene renderer's scene-units →
/// canvas mapping) and the Plasma plugin (frame canvas → output item), so
/// when the canvas already has the output's aspect the plugin step is the
/// identity and the renderer step is what the user sees.
#[derive(Debug, Clone, Copy, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ScalingMode {
    /// Whole picture visible, aspect preserved, letterboxed (the only
    /// behaviour before F1).
    #[default]
    Aspect,
    /// Aspect preserved, scaled to cover, overflow cropped.
    Fill,
    /// Scaled to the exact target, aspect ignored.
    Stretch,
}

impl ScalingMode {
    pub fn as_str(self) -> &'static str {
        match self {
            ScalingMode::Aspect => "aspect",
            ScalingMode::Fill => "fill",
            ScalingMode::Stretch => "stretch",
        }
    }
}

#[derive(Debug, Clone)]
pub struct StartSpec {
    pub wallpaper_id: String,
    pub content_hash: String,
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub kind: RendererKind,
    pub content: Option<ContentSpec>,
    pub test_fault: Option<TestFault>,
    /// Development-only: ask the test renderer for this many stderr lines.
    pub stderr_lines: Option<u32>,
    /// F1: passed to every renderer as `--scaling`; not part of the
    /// failure-record identity (a mode change never earns a new budget).
    pub scaling: ScalingMode,
    /// SR-1c: capability ids the apply gate found `required` but only
    /// tolerated-missing (`kwe_core::SCENE_CAPABILITIES_LIMITATION_TOLERATED`),
    /// so the apply proceeded with a degraded scene. Diagnostic only — never
    /// forwarded as a renderer CLI arg, not part of the failure-record
    /// identity, and not persisted into the assignment (SR-1c open risk:
    /// invisible again after a daemon restart until a later slice).
    pub capability_limitations: Vec<String>,
}

impl StartSpec {
    /// `assets_dir`: the configured Wallpaper Engine assets root (S1),
    /// forwarded to `preflight_scene`/`preflight_pkg` so a scene's model
    /// layers can resolve their material textures during preflight, not
    /// just at worker spawn.
    pub fn validate(&self, assets_dir: Option<&Path>) -> Result<()> {
        validate_identity_part("wallpaper_id", &self.wallpaper_id)?;
        validate_identity_part("content_hash", &self.content_hash)?;
        let frame_spec = FrameSpec::new(self.width, self.height)?;
        if frame_spec.file_bytes > MAX_SUPERVISED_MAPPING_BYTES {
            bail!("supervised frame mapping exceeds 128 MiB safety budget");
        }
        if !(1..=240).contains(&self.fps) {
            bail!("fps must be in 1..=240");
        }
        if let Some(fault) = &self.test_fault {
            fault.validate()?;
        }
        if self.stderr_lines.is_some() && self.kind != RendererKind::Test {
            bail!("stderr_lines is only available to the test renderer kind");
        }
        if let Some(count) = self.stderr_lines
            && !(1..=4096).contains(&count)
        {
            bail!("stderr_lines must be in 1..=4096");
        }
        match (&self.kind, &self.content) {
            (RendererKind::Test, None) => {}
            (RendererKind::Video, Some(ContentSpec::Video { path })) => {
                let report = preflight_video(path);
                if !report.safe {
                    bail!(
                        "video preflight rejected {}: {}",
                        path.display(),
                        report.reasons.join("; ")
                    );
                }
            }
            (RendererKind::Web, Some(ContentSpec::Web { root })) => {
                // No permission grants yet: the empty list keeps network
                // disabled per the preflight default.
                let report = preflight_web(root, &[]);
                if !report.safe {
                    bail!(
                        "web preflight rejected {}: {}",
                        root.display(),
                        report.reasons.join("; ")
                    );
                }
            }
            (RendererKind::Scene, Some(ContentSpec::Scene { path })) => {
                let report = preflight_scene(path, assets_dir);
                if !report.safe {
                    bail!(
                        "scene preflight rejected {}: {}",
                        path.display(),
                        report.reasons.join("; ")
                    );
                }
            }
            _ => bail!(
                "renderer kind {} requires matching content (test takes none)",
                self.kind.as_str()
            ),
        }
        Ok(())
    }

    /// Kind-qualified quarantine identity: a failing video renderer must not
    /// quarantine the same id/hash under web or scene, and vice versa.
    fn identity(&self) -> String {
        format!(
            "{}:{}:{}",
            self.wallpaper_id,
            self.content_hash,
            self.kind.as_str()
        )
    }

    /// Pre-M1a record key (no kind). Old supervisor-v1.json records persist
    /// under `id:hash`; lookups fall back to this key so a previously
    /// quarantined identity keeps its quarantine, and the next failure
    /// migrates the record onto the kind-qualified key.
    fn legacy_identity(&self) -> String {
        format!("{}:{}", self.wallpaper_id, self.content_hash)
    }

    /// Validate and return the spec with content paths resolved in place.
    /// Called exactly once per start (in the RPC layer); the supervisor
    /// event loop consumes the result without re-running preflight, which
    /// can read up to 16 MiB of scene/web content. The video content path
    /// is preflighted first (so a symlink or missing entry is rejected)
    /// and then canonicalized into the validated spec so spawn passes the
    /// resolved file rather than the caller-supplied path, which could be
    /// re-pointed between validation and exec.
    pub fn into_validated(mut self, assets_dir: Option<&Path>) -> Result<Self> {
        self.validate(assets_dir)?;
        if self.kind == RendererKind::Video
            && let Some(ContentSpec::Video { path }) = &self.content
        {
            self.content = Some(ContentSpec::Video {
                path: fs::canonicalize(path)
                    .with_context(|| format!("resolve video content {}", path.display()))?,
            });
        }
        Ok(self)
    }
}

#[derive(Debug, Clone)]
pub enum TestFault {
    StartupHang,
    Hang { after: u64 },
    Corrupt { after: u64 },
    Exit { after: u64 },
    IgnoreTermHang { after: u64 },
    MemoryPressure { after: u64, mib: u64 },
}

impl TestFault {
    fn validate(&self) -> Result<()> {
        let after = match self {
            Self::StartupHang => return Ok(()),
            Self::Hang { after }
            | Self::Corrupt { after }
            | Self::Exit { after }
            | Self::IgnoreTermHang { after }
            | Self::MemoryPressure { after, .. } => *after,
        };
        if !(1..=100_000).contains(&after) {
            bail!("fault frame must be in 1..=100000");
        }
        if let Self::MemoryPressure { mib, .. } = self
            && !(1..=4096).contains(mib)
        {
            bail!("memory pressure must be in 1..=4096 MiB");
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum WorkerPhase {
    Idle,
    Starting,
    Canary,
    Live,
    Restarting,
    AwaitingAck,
    RolledBack,
    Stopped,
    Quarantined,
}

#[derive(Debug, Clone, Serialize)]
pub struct WorkerStatus {
    pub phase: WorkerPhase,
    pub kind: RendererKind,
    pub wallpaper_id: Option<String>,
    pub content_hash: Option<String>,
    pub pid: Option<u32>,
    pub frame_file: Option<PathBuf>,
    pub last_good_file: Option<PathBuf>,
    pub sequence: u64,
    pub failures: u32,
    pub restart_count: u32,
    pub forced_kill_count: u64,
    pub last_failure: Option<FailureKind>,
    pub last_failure_detail: Option<String>,
    /// True when the requested identity's persisted record is quarantined
    /// (three strikes); the apply lane reports this as `apply_quarantined`
    /// with the record's last detail instead of a bare phase name (B4).
    pub quarantined: bool,
    /// F1: the active worker's scaling mode (the requested one while
    /// nothing is live), for the display plugin's frame → output mapping.
    pub scaling: ScalingMode,
    pub requested_wallpaper_id: Option<String>,
    pub requested_content_hash: Option<String>,
    pub candidate_pid: Option<u32>,
    pub candidate_frame_file: Option<PathBuf>,
    pub candidate_sequence: u64,
    pub previous_pid: Option<u32>,
    pub previous_frame_file: Option<PathBuf>,
    pub display_generation: u64,
    pub awaiting_display_ack: bool,
    pub resource_limits: RendererResourceLimits,
    pub input_sequence: u64,
    pub input_ack_sequence: u64,
    pub input_pending: bool,
    pub input_coalesced: u64,
    pub input_protocol_errors: u64,
    pub pointer_inside: bool,
    pub pointer_x: u16,
    pub pointer_y: u16,
    pub audio_pending: bool,
    pub audio_coalesced: u64,
    /// Frames silently dropped latest-wins because the active worker's
    /// wallpaper lacks the audio grant (BETA_M2c). The capture worker keeps
    /// running — capture is global, grants gate delivery.
    pub audio_grant_dropped: u64,
    pub media_pending: bool,
    pub media_coalesced: u64,
    /// Bounded stderr diagnostics, newest last. Content is advisory only and
    /// is never parsed as a command.
    pub stderr_tail: Vec<String>,
    pub stderr_dropped_bytes: u64,
    /// SR-1c: mirrors the active (else requested) spec's
    /// `capability_limitations` — capabilities the apply gate tolerated as
    /// missing rather than refusing the apply over.
    pub capability_limitations: Vec<String>,
    /// F3: the global pause-when-covered policy switch.
    pub pause_when_covered: bool,
    /// F3: the latest occlusion verdict (every output showing a fullscreen
    /// application). Reset to `false` whenever the detector goes away, so a
    /// dead detector can never freeze the wallpaper.
    pub desktop_covered: bool,
    /// F3/F4: what the active worker was last told (`render_pause`); once
    /// the message was queued it equals `(pause_when_covered &&
    /// desktop_covered) || (pause_when_display_off && displays_asleep)`.
    pub render_paused: bool,
    pub occlusion_detector: OcclusionDetectorStatus,
    /// F4: the global pause-when-display-off policy switch.
    pub pause_when_display_off: bool,
    /// F4: the latest display power verdict (every output powered down).
    /// Reset to `false` whenever the helper goes away, so a dead helper can
    /// never freeze the wallpaper.
    pub displays_asleep: bool,
    pub display_power_detector: OcclusionDetectorStatus,
    /// Game mode's screen source (`led.game_mode`).
    pub screen_capture: ScreenCaptureStatus,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum FailureKind {
    StartupTimeout,
    FrameTimeout,
    InvalidFrame,
    ProcessExit,
    LaunchFailed,
    ResourceLimit,
    /// The worker declined to render before its first publish — exit 73
    /// (`backend_reject`: the browser/backend could not boot in this
    /// environment) or 74 (`no_drawable_content`: the scene needs features
    /// this build lacks). A refusal is "cannot run this here/now", not a
    /// crash: it never restarts, never strikes toward quarantine, and its
    /// detail is kept for the apply error (BETA B4,
    /// docs/bugs/APPLY_REJECTED_QUARANTINED.md). The same exit codes from
    /// an ACTIVE worker (web heartbeat exit 73 after first paint) are
    /// runtime failures and strike as `ProcessExit`.
    Refused,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
struct FailureRecord {
    wallpaper_id: String,
    content_hash: String,
    failures: u32,
    quarantined: bool,
    last_failure: FailureKind,
    last_detail: String,
    updated_unix_seconds: u64,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
struct LastGoodRecord {
    wallpaper_id: String,
    content_hash: String,
    width: u32,
    height: u32,
    sequence: u64,
    file: String,
    updated_unix_seconds: u64,
}

#[derive(Debug, Default, Deserialize, Serialize)]
struct PersistedState {
    schema_version: u32,
    #[serde(default)]
    forced_kill_count: u64,
    #[serde(default)]
    records: BTreeMap<String, FailureRecord>,
    last_good: Option<LastGoodRecord>,
    /// Identity of the daemon + renderer binaries that earned `records`
    /// (B4). A failure record describes how THIS build behaved; a new
    /// build (package upgrade) may have fixed the cause, so records from
    /// another build are dropped at load instead of banning content
    /// forever. Additive: an old file without it is treated as "unknown
    /// build" and its records are dropped once.
    #[serde(default)]
    build_id: Option<String>,
}

struct StateStore {
    directory: PathBuf,
    path: PathBuf,
}

impl StateStore {
    fn open(directory: PathBuf) -> Result<(Self, PersistedState)> {
        ensure_private_dir(&directory)?;
        let store = Self {
            path: directory.join("supervisor-v1.json"),
            directory,
        };
        let state = store.load()?;
        Ok((store, state))
    }

    /// `open`, then reconcile the failure records with the running build:
    /// records earned by a different daemon/renderer build are dropped
    /// (logged once with the count) and the file is rewritten under the
    /// current `build_id`. Everything else in the state (last-good frame,
    /// forced-kill count) is kept.
    fn open_for_build(directory: PathBuf, build_id: &str) -> Result<(Self, PersistedState)> {
        let (store, mut state) = Self::open(directory)?;
        if state.build_id.as_deref() != Some(build_id) {
            let dropped = state.records.len();
            let previous = state
                .build_id
                .take()
                .unwrap_or_else(|| "unknown".to_string());
            state.records.clear();
            state.build_id = Some(build_id.to_string());
            if dropped > 0 {
                eprintln!(
                    "event=renderer.quarantine_reset reason=build_changed dropped={dropped} previous_build={} build={build_id}",
                    truncate_detail(&previous)
                );
            }
            store.save(&state)?;
        }
        Ok((store, state))
    }

    fn load(&self) -> Result<PersistedState> {
        let mut file = match OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW)
            .open(&self.path)
        {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                return Ok(PersistedState {
                    schema_version: 1,
                    ..PersistedState::default()
                });
            }
            Err(error) => return Err(error.into()),
        };
        let metadata = file.metadata()?;
        if !metadata.is_file() || metadata.len() > MAX_STATE_BYTES {
            bail!("supervisor state is not a bounded regular file");
        }
        let mut bytes = Vec::with_capacity(metadata.len() as usize);
        file.read_to_end(&mut bytes)?;
        let state: PersistedState =
            serde_json::from_slice(&bytes).context("parse supervisor state")?;
        if state.schema_version != 1 || state.records.len() > MAX_RECORDS {
            bail!("unsupported or oversized supervisor state");
        }
        Ok(state)
    }

    fn save(&self, state: &PersistedState) -> Result<()> {
        let bytes = serde_json::to_vec_pretty(state)?;
        if bytes.len() as u64 > MAX_STATE_BYTES {
            bail!("supervisor state exceeds {MAX_STATE_BYTES} bytes");
        }
        atomic_write(&self.path, &bytes)
    }

    fn save_last_good(
        &self,
        snapshot: &FrameSnapshot,
        current_file: Option<&str>,
    ) -> Result<PathBuf> {
        let next_file = if current_file == Some("last-good-a.ppm") {
            "last-good-b.ppm"
        } else {
            "last-good-a.ppm"
        };
        let path = self.directory.join(next_file);
        let ppm = encode_ppm(snapshot)?;
        atomic_write(&path, &ppm)?;
        Ok(path)
    }
}

enum ControlCommand {
    Start(StartSpec, mpsc::Sender<Result<WorkerStatus>>),
    Retry(StartSpec, mpsc::Sender<Result<WorkerStatus>>),
    Stop(mpsc::Sender<Result<WorkerStatus>>),
    Status(mpsc::Sender<Result<WorkerStatus>>),
    Acknowledge(u64, mpsc::Sender<Result<WorkerStatus>>),
    PointerInput {
        generation: u64,
        phase: PointerPhase,
        x: f64,
        y: f64,
        button: Option<PointerButton>,
        reply: mpsc::Sender<Result<WorkerStatus>>,
    },
    AudioFrame {
        generation: u64,
        frame: AudioFrame,
        /// The daemon's own capture worker sent it (peer credentials).
        from_capture: bool,
        reply: mpsc::Sender<Result<WorkerStatus>>,
    },
    MediaState {
        generation: u64,
        state: MediaState,
        reply: mpsc::Sender<Result<WorkerStatus>>,
    },
    PermissionsGet(String, mpsc::Sender<Result<Grant>>),
    PermissionsSet {
        wallpaper_id: String,
        patch: GrantPatch,
        reply: mpsc::Sender<Result<Grant>>,
    },
    PermissionsList(mpsc::Sender<Result<BTreeMap<String, Grant>>>),
    AudioOutputGet(mpsc::Sender<Result<bool>>),
    AudioOutputSet(bool, mpsc::Sender<Result<bool>>),
    AudioResponseGet(mpsc::Sender<Result<bool>>),
    AudioResponseSet(bool, mpsc::Sender<Result<bool>>),
    PauseWhenCoveredGet(mpsc::Sender<Result<bool>>),
    PauseWhenCoveredSet(bool, mpsc::Sender<Result<bool>>),
    /// F3: the detector's (or a test's) verdict — every output covered.
    OcclusionReport(bool, mpsc::Sender<Result<WorkerStatus>>),
    PauseWhenDisplayOffGet(mpsc::Sender<Result<bool>>),
    PauseWhenDisplayOffSet(bool, mpsc::Sender<Result<bool>>),
    /// Per-kind apply defaults (fps, scaling) owned by the daemon.
    RendererDefaultsGet(mpsc::Sender<Result<RendererDefaults>>),
    RendererDefaultsSet(
        RendererDefaultsPatch,
        mpsc::Sender<Result<RendererDefaults>>,
    ),
    /// F4: the helper's (or a test's) verdict — every output powered down.
    DisplayPowerReport(bool, mpsc::Sender<Result<WorkerStatus>>),
    /// OpenRGB L3: LED settings record, live status, "Check again".
    LedSettingsGet(mpsc::Sender<Result<LedSettings>>),
    LedSettingsSet(LedPatch, mpsc::Sender<Result<LedSettings>>),
    LedStatus(mpsc::Sender<Result<LedStatusReport>>),
    LedReprobe(mpsc::Sender<Result<LedReprobeReply>>),
    /// Canvas C1b: the persisted lighting canvas and zone identify.
    LedCanvasGet(mpsc::Sender<Result<Canvas>>),
    LedCanvasSet(Canvas, mpsc::Sender<Result<Canvas>>),
    LedIdentify {
        device: String,
        zone: u32,
        range: kwe_led_protocol::PartRange,
        ms: u32,
        reply: mpsc::Sender<Result<std::result::Result<(), IdentifyRefusal>>>,
    },
    QuarantinedIds(mpsc::Sender<BTreeSet<String>>),
    Shutdown,
}

#[derive(Debug, Clone)]
pub struct SupervisorHandle {
    sender: SyncSender<ControlCommand>,
}

impl SupervisorHandle {
    pub fn start(&self, spec: StartSpec) -> Result<WorkerStatus> {
        self.request(|reply| ControlCommand::Start(spec, reply))
    }

    pub fn retry(&self, spec: StartSpec) -> Result<WorkerStatus> {
        self.request(|reply| ControlCommand::Retry(spec, reply))
    }

    pub fn stop(&self) -> Result<WorkerStatus> {
        self.request(ControlCommand::Stop)
    }

    pub fn status(&self) -> Result<WorkerStatus> {
        self.request(ControlCommand::Status)
    }

    pub fn acknowledge(&self, generation: u64) -> Result<WorkerStatus> {
        self.request(|reply| ControlCommand::Acknowledge(generation, reply))
    }

    pub fn pointer_input(
        &self,
        generation: u64,
        phase: PointerPhase,
        x: f64,
        y: f64,
        button: Option<PointerButton>,
    ) -> Result<WorkerStatus> {
        self.request(|reply| ControlCommand::PointerInput {
            generation,
            phase,
            x,
            y,
            button,
            reply,
        })
    }

    /// `from_capture`: the frame comes from the daemon's own
    /// `kwe-audio-worker` (identified by peer credentials). Without
    /// `--audio-capture` such a frame reaches the LED worker only (R2).
    pub fn audio_frame(
        &self,
        generation: u64,
        frame: AudioFrame,
        from_capture: bool,
    ) -> Result<WorkerStatus> {
        self.request(|reply| ControlCommand::AudioFrame {
            generation,
            frame,
            from_capture,
            reply,
        })
    }

    pub fn media_state(&self, generation: u64, state: MediaState) -> Result<WorkerStatus> {
        self.request(|reply| ControlCommand::MediaState {
            generation,
            state,
            reply,
        })
    }

    /// Returns the effective grant record for a wallpaper (documented
    /// defaults when none exists).
    pub fn permissions_get(&self, wallpaper_id: String) -> Result<Grant> {
        self.request_value(|reply| ControlCommand::PermissionsGet(wallpaper_id, reply))
    }

    /// Patches the stored grant record and persists it atomically; returns
    /// the new effective record.
    pub fn permissions_set(&self, wallpaper_id: String, patch: GrantPatch) -> Result<Grant> {
        self.request_value(|reply| ControlCommand::PermissionsSet {
            wallpaper_id,
            patch,
            reply,
        })
    }

    /// Every stored grant record (bounded by `MAX_GRANTS`).
    pub fn audio_output_get(&self) -> Result<bool> {
        self.request_value(ControlCommand::AudioOutputGet)
    }

    pub fn audio_output_set(&self, enabled: bool) -> Result<bool> {
        self.request_value(|reply| ControlCommand::AudioOutputSet(enabled, reply))
    }

    pub fn audio_response_get(&self) -> Result<bool> {
        self.request_value(ControlCommand::AudioResponseGet)
    }

    pub fn audio_response_set(&self, enabled: bool) -> Result<bool> {
        self.request_value(|reply| ControlCommand::AudioResponseSet(enabled, reply))
    }

    pub fn pause_when_covered_get(&self) -> Result<bool> {
        self.request_value(ControlCommand::PauseWhenCoveredGet)
    }

    pub fn pause_when_covered_set(&self, enabled: bool) -> Result<bool> {
        self.request_value(|reply| ControlCommand::PauseWhenCoveredSet(enabled, reply))
    }

    /// F3: feed an occlusion verdict. `covered` means every output is
    /// covered; the supervisor pauses/resumes the live worker according to
    /// the policy switch and reports the resulting status.
    pub fn occlusion_report(&self, covered: bool) -> Result<WorkerStatus> {
        self.request(|reply| ControlCommand::OcclusionReport(covered, reply))
    }

    pub fn pause_when_display_off_get(&self) -> Result<bool> {
        self.request_value(ControlCommand::PauseWhenDisplayOffGet)
    }

    pub fn pause_when_display_off_set(&self, enabled: bool) -> Result<bool> {
        self.request_value(|reply| ControlCommand::PauseWhenDisplayOffSet(enabled, reply))
    }

    pub fn renderer_defaults_get(&self) -> Result<RendererDefaults> {
        self.request_value(ControlCommand::RendererDefaultsGet)
    }

    /// Persists the patched per-kind defaults; the next apply or playlist
    /// advance uses them (the live renderer is not respawned).
    pub fn renderer_defaults_set(&self, patch: RendererDefaultsPatch) -> Result<RendererDefaults> {
        self.request_value(|reply| ControlCommand::RendererDefaultsSet(patch, reply))
    }

    /// F4: feed a display power verdict. `asleep` means every output is
    /// powered down; the supervisor pauses/resumes the live worker according
    /// to the policy switch and reports the resulting status.
    pub fn display_power_report(&self, asleep: bool) -> Result<WorkerStatus> {
        self.request(|reply| ControlCommand::DisplayPowerReport(asleep, reply))
    }

    pub fn led_settings_get(&self) -> Result<LedSettings> {
        self.request_value(ControlCommand::LedSettingsGet)
    }

    /// Persists the patched LED record and applies it live (spawn/stop on
    /// `enabled`, one `led_config` line for everything else).
    pub fn led_settings_set(&self, patch: LedPatch) -> Result<LedSettings> {
        self.request_value(|reply| ControlCommand::LedSettingsSet(patch, reply))
    }

    pub fn led_status(&self) -> Result<LedStatusReport> {
        self.request_value(ControlCommand::LedStatus)
    }

    pub fn led_reprobe(&self) -> Result<LedReprobeReply> {
        self.request_value(ControlCommand::LedReprobe)
    }

    /// Canvas C1b: the persisted, normalised canvas (empty when none).
    pub fn led_canvas_get(&self) -> Result<Canvas> {
        self.request_value(ControlCommand::LedCanvasGet)
    }

    /// Canvas C1b: validates, persists atomically and forwards the canvas
    /// to the worker (`led_canvas`); answers the effective canvas.
    pub fn led_canvas_set(&self, canvas: Canvas) -> Result<Canvas> {
        self.request_value(|reply| ControlCommand::LedCanvasSet(canvas, reply))
    }

    /// Canvas C1b: `led_identify` to the running, connected worker (the
    /// zone's LEDs in `range`, `PartRange::WHOLE` = the whole zone); the
    /// inner `Err` says why it was not sent.
    pub fn led_identify(
        &self,
        device: String,
        zone: u32,
        range: kwe_led_protocol::PartRange,
        ms: u32,
    ) -> Result<std::result::Result<(), IdentifyRefusal>> {
        self.request_value(|reply| ControlCommand::LedIdentify {
            device,
            zone,
            range,
            ms,
            reply,
        })
    }

    pub fn permissions_list(&self) -> Result<BTreeMap<String, Grant>> {
        self.request_value(ControlCommand::PermissionsList)
    }

    /// Returns the wallpaper IDs with at least one quarantined failure record.
    /// Used by the playlist session to skip quarantined content. The caller
    /// chooses the deadline so frequent pollers can fall back to a cached
    /// value on timeout.
    pub fn try_quarantined_ids(&self, timeout: Duration) -> Result<BTreeSet<String>> {
        let (sender, receiver) = mpsc::channel();
        match self.sender.try_send(ControlCommand::QuarantinedIds(sender)) {
            Ok(()) => {}
            Err(TrySendError::Full(_)) => bail!("supervisor command queue is full"),
            Err(TrySendError::Disconnected(_)) => bail!("supervisor is unavailable"),
        }
        receiver
            .recv_timeout(timeout)
            .map_err(|_| anyhow!("supervisor command timed out"))
    }

    fn request(
        &self,
        make: impl FnOnce(mpsc::Sender<Result<WorkerStatus>>) -> ControlCommand,
    ) -> Result<WorkerStatus> {
        self.request_value(make)
    }

    /// Generic reply-channel round trip, shared by every command: enqueue
    /// the command (bounded queue, bounded timeout), then wait for the
    /// supervisor thread's reply.
    fn request_value<T>(
        &self,
        make: impl FnOnce(mpsc::Sender<Result<T>>) -> ControlCommand,
    ) -> Result<T> {
        let (sender, receiver) = mpsc::channel();
        match self.sender.try_send(make(sender)) {
            Ok(()) => {}
            Err(TrySendError::Full(_)) => bail!("supervisor command queue is full"),
            Err(TrySendError::Disconnected(_)) => bail!("supervisor is unavailable"),
        }
        receiver
            .recv_timeout(COMMAND_TIMEOUT)
            .map_err(|_| anyhow!("supervisor command timed out"))?
    }
}

/// `led.reprobe` answer: the outcome plus the status after it.
#[derive(Debug, Clone, Serialize)]
pub struct LedReprobeReply {
    #[serde(flatten)]
    pub outcome: ReprobeOutcome,
    pub status: LedStatusReport,
}

pub struct SupervisorService {
    handle: SupervisorHandle,
    thread: Option<JoinHandle<()>>,
}

impl SupervisorService {
    pub fn start(config: SupervisorConfig) -> Result<Self> {
        let config = config.validate()?;
        let build_id = build_identity(&config);
        let (store, state) = StateStore::open_for_build(config.state_dir.clone(), &build_id)?;
        let grant_store = GrantStore::open(&config.state_dir)?;
        let settings_store = SettingsStore::open(&config.state_dir)?;
        let (sender, receiver) = mpsc::sync_channel(COMMAND_CAPACITY);
        let thread = thread::Builder::new()
            .name("kwe-renderer-supervisor".into())
            .spawn(move || {
                SupervisorRuntime::new(config, store, state, grant_store, settings_store)
                    .run(receiver)
            })?;
        Ok(Self {
            handle: SupervisorHandle { sender },
            thread: Some(thread),
        })
    }

    pub fn handle(&self) -> SupervisorHandle {
        self.handle.clone()
    }
}

impl Drop for SupervisorService {
    fn drop(&mut self) {
        let _ = self.handle.sender.send(ControlCommand::Shutdown);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

struct ActiveWorker {
    spec: StartSpec,
    child: Child,
    home_path: PathBuf,
    frame_path: PathBuf,
    reader: Option<SharedFrameReader>,
    started: Instant,
    last_progress: Instant,
    last_snapshot_saved: Option<Instant>,
    sequence: u64,
    input: ChildStdin,
    input_ack: ChildStdout,
    input_ack_buffer: Vec<u8>,
    input_sequence: u64,
    input_ack_sequence: u64,
    pending_input: Option<Vec<u8>>,
    input_coalesced: u64,
    input_protocol_errors: u64,
    pointer_inside: bool,
    pointer_x: u16,
    pointer_y: u16,
    // One pending frame per stream; a newer message replaces the older one
    // instead of queuing, exactly like pointer input.
    pending_audio: Option<Vec<u8>>,
    audio_coalesced: u64,
    pending_media: Option<Vec<u8>>,
    media_coalesced: u64,
    /// F3: one pending `render_pause` line (latest-wins like the others) and
    /// the state this worker was last told, so promotion/rollback can
    /// re-synchronize without re-sending an identical message.
    pending_pause: Option<Vec<u8>>,
    render_paused: bool,
    stderr: ChildStderr,
    stderr_ring: StderrRing,
}

struct PendingRestart {
    spec: StartSpec,
    at: Instant,
}

struct RetiredWorker {
    worker: ActiveWorker,
    generation: u64,
    deadline: Instant,
    promotion_snapshot: FrameSnapshot,
}

struct SupervisorRuntime {
    config: SupervisorConfig,
    store: StateStore,
    persisted: PersistedState,
    /// Daemon-owned per-wallpaper permission grants (BETA_M2c): the network
    /// grant gates `--allow-network` on web launches and the audio grant
    /// gates `audio.forward` delivery. Grants re-read per spawn, so a
    /// revocation takes effect on the next `renderer.start`.
    grant_store: GrantStore,
    /// Daemon-global wallpaper settings. `audio_output` is re-read per spawn
    /// (like grants), so disabling it appends `--mute` to the next video or
    /// scene launch; the settings.set RPC also respawns the live worker so
    /// the toggle is immediate.
    settings_store: SettingsStore,
    /// Lifetime count of frames dropped because the active wallpaper lacks
    /// the audio grant; surfaced through `WorkerStatus::audio_grant_dropped`.
    audio_grant_dropped: u64,
    active: Option<ActiveWorker>,
    candidate: Option<ActiveWorker>,
    retired: Option<RetiredWorker>,
    pending: Option<PendingRestart>,
    requested: Option<StartSpec>,
    phase: WorkerPhase,
    restart_count: u32,
    last_failure: Option<(FailureKind, String)>,
    launch_serial: u64,
    display_generation: u64,
    /// F3: detector child + latest verdict; see `effective_render_pause`.
    occlusion: OcclusionDetector,
    desktop_covered: bool,
    /// F4: display power helper + latest verdict.
    display_power: OcclusionDetector,
    /// Game mode: the screen capture helper, run while covered.
    capture: ScreenCapture,
    displays_asleep: bool,
    /// OpenRGB L3: `kwe-led-worker` lifecycle, fed the active frame file,
    /// the pause verdict, and a tee of every accepted audio frame.
    led: LedManager,
    /// Canvas C1b: `led-canvas-v1.json` in the state directory; its path
    /// reaches the worker through `led_canvas`.
    led_canvas: CanvasStore,
    /// Arrival time of the worker status line whose inventory the stored
    /// device ids were last checked against (`migrate_led_ids`).
    led_ids_checked: Option<Instant>,
}

impl SupervisorRuntime {
    fn new(
        config: SupervisorConfig,
        store: StateStore,
        persisted: PersistedState,
        grant_store: GrantStore,
        settings_store: SettingsStore,
    ) -> Self {
        let mut occlusion = OcclusionDetector::new(
            config
                .occlusion_worker
                .as_ref()
                .map(|worker| worker.worker_path.clone()),
            config
                .occlusion_worker
                .as_ref()
                .map(|worker| worker.socket.clone())
                .unwrap_or_default(),
        );
        // The policy persists; the detector follows it from the first tick.
        occlusion.set_enabled(
            settings_store.pause_when_covered() || settings_store.led().wants_occlusion(),
        );
        let capture = ScreenCapture::new(config.capture_worker.clone(), config.runtime_dir.clone());
        let mut display_power = OcclusionDetector::with_label(
            "display_power",
            config
                .display_power_worker
                .as_ref()
                .map(|worker| worker.worker_path.clone()),
            config
                .display_power_worker
                .as_ref()
                .map(|worker| worker.socket.clone())
                .unwrap_or_default(),
        );
        display_power.set_enabled(
            settings_store.pause_when_display_off() || settings_store.led().wants_display_power(),
        );
        let mut led = LedManager::new(config.led_worker.clone(), settings_store.led().clone());
        led.set_state_dir(&config.state_dir);
        let led_canvas = CanvasStore::open(&config.state_dir);
        led.set_canvas(led_canvas.worker_path());
        Self {
            config,
            store,
            persisted,
            grant_store,
            settings_store,
            audio_grant_dropped: 0,
            active: None,
            candidate: None,
            retired: None,
            pending: None,
            requested: None,
            phase: WorkerPhase::Idle,
            restart_count: 0,
            last_failure: None,
            launch_serial: 0,
            display_generation: 0,
            occlusion,
            desktop_covered: false,
            display_power,
            capture,
            displays_asleep: false,
            led,
            led_canvas,
            led_ids_checked: None,
        }
    }

    fn run(mut self, receiver: Receiver<ControlCommand>) {
        loop {
            match receiver.recv_timeout(POLL_INTERVAL) {
                Ok(ControlCommand::Start(spec, reply)) => {
                    let result = self.start_selected(spec, false);
                    let _ = reply.send(result);
                }
                Ok(ControlCommand::Retry(spec, reply)) => {
                    let result = self.start_selected(spec, true);
                    let _ = reply.send(result);
                }
                Ok(ControlCommand::Stop(reply)) => {
                    let result = self.stop_selected();
                    let _ = reply.send(result);
                }
                Ok(ControlCommand::Status(reply)) => {
                    let _ = reply.send(Ok(self.status()));
                }
                Ok(ControlCommand::Acknowledge(generation, reply)) => {
                    let result = self.acknowledge_display(generation);
                    let _ = reply.send(result);
                }
                Ok(ControlCommand::PointerInput {
                    generation,
                    phase,
                    x,
                    y,
                    button,
                    reply,
                }) => {
                    let result = self.forward_pointer_input(generation, phase, x, y, button);
                    let _ = reply.send(result);
                }
                Ok(ControlCommand::AudioFrame {
                    generation,
                    frame,
                    from_capture,
                    reply,
                }) => {
                    let result = self.forward_audio_frame_from(generation, frame, from_capture);
                    let _ = reply.send(result);
                }
                Ok(ControlCommand::MediaState {
                    generation,
                    state,
                    reply,
                }) => {
                    let result = self.forward_media_state(generation, state);
                    let _ = reply.send(result);
                }
                Ok(ControlCommand::PermissionsGet(wallpaper_id, reply)) => {
                    let _ = reply.send(Ok(self.grant_store.grant(&wallpaper_id)));
                }
                Ok(ControlCommand::PermissionsSet {
                    wallpaper_id,
                    patch,
                    reply,
                }) => {
                    let result = self.grant_store.set(&wallpaper_id, patch);
                    let _ = reply.send(result);
                }
                Ok(ControlCommand::PermissionsList(reply)) => {
                    let _ = reply.send(Ok(self.grant_store.all().clone()));
                }
                Ok(ControlCommand::AudioOutputGet(reply)) => {
                    let _ = reply.send(Ok(self.settings_store.audio_output()));
                }
                Ok(ControlCommand::AudioOutputSet(enabled, reply)) => {
                    let result = self.set_audio_output(enabled);
                    let _ = reply.send(result);
                }
                Ok(ControlCommand::AudioResponseGet(reply)) => {
                    let _ = reply.send(Ok(self.settings_store.audio_response()));
                }
                Ok(ControlCommand::AudioResponseSet(enabled, reply)) => {
                    let result = self.set_audio_response(enabled);
                    let _ = reply.send(result);
                }
                Ok(ControlCommand::PauseWhenCoveredGet(reply)) => {
                    let _ = reply.send(Ok(self.settings_store.pause_when_covered()));
                }
                Ok(ControlCommand::PauseWhenCoveredSet(enabled, reply)) => {
                    let result = self.set_pause_when_covered(enabled);
                    let _ = reply.send(result);
                }
                Ok(ControlCommand::OcclusionReport(covered, reply)) => {
                    self.desktop_covered = covered;
                    self.sync_render_pause();
                    let _ = reply.send(Ok(self.status()));
                }
                Ok(ControlCommand::PauseWhenDisplayOffGet(reply)) => {
                    let _ = reply.send(Ok(self.settings_store.pause_when_display_off()));
                }
                Ok(ControlCommand::PauseWhenDisplayOffSet(enabled, reply)) => {
                    let result = self.set_pause_when_display_off(enabled);
                    let _ = reply.send(result);
                }
                Ok(ControlCommand::RendererDefaultsGet(reply)) => {
                    let _ = reply.send(Ok(self.settings_store.renderer_defaults().clone()));
                }
                Ok(ControlCommand::RendererDefaultsSet(patch, reply)) => {
                    let result = self
                        .settings_store
                        .renderer_defaults()
                        .patched(&patch)
                        .and_then(|next| self.settings_store.set_renderer_defaults(next))
                        .map(|_| self.settings_store.renderer_defaults().clone());
                    let _ = reply.send(result);
                }
                Ok(ControlCommand::DisplayPowerReport(asleep, reply)) => {
                    if self.displays_asleep != asleep {
                        eprintln!("event=display_power.verdict asleep={asleep}");
                    }
                    self.displays_asleep = asleep;
                    self.sync_render_pause();
                    let _ = reply.send(Ok(self.status()));
                }
                Ok(ControlCommand::LedSettingsGet(reply)) => {
                    let _ = reply.send(Ok(self.settings_store.led().clone()));
                }
                Ok(ControlCommand::LedSettingsSet(patch, reply)) => {
                    let result = self.set_led_settings(&patch);
                    let _ = reply.send(result);
                }
                Ok(ControlCommand::LedStatus(reply)) => {
                    let _ = reply.send(Ok(self.led.status()));
                }
                Ok(ControlCommand::LedReprobe(reply)) => {
                    let outcome = self.led.reprobe();
                    let _ = reply.send(Ok(LedReprobeReply {
                        outcome,
                        status: self.led.status(),
                    }));
                }
                Ok(ControlCommand::LedCanvasGet(reply)) => {
                    let _ = reply.send(Ok(self.led_canvas.canvas().clone()));
                }
                Ok(ControlCommand::LedCanvasSet(canvas, reply)) => {
                    let result = self.set_led_canvas(&canvas);
                    let _ = reply.send(result);
                }
                Ok(ControlCommand::LedIdentify {
                    device,
                    zone,
                    range,
                    ms,
                    reply,
                }) => {
                    let _ = reply.send(Ok(self.led.identify(&device, zone, range, ms)));
                }
                Ok(ControlCommand::QuarantinedIds(reply)) => {
                    let ids = self
                        .persisted
                        .records
                        .values()
                        .filter(|record| record.quarantined)
                        .map(|record| record.wallpaper_id.clone())
                        .collect();
                    let _ = reply.send(ids);
                }
                Ok(ControlCommand::Shutdown) | Err(mpsc::RecvTimeoutError::Disconnected) => {
                    // LED first and asynchronously: its restore runs while
                    // the renderers stop, then its grace is waited out.
                    self.led.begin_shutdown();
                    self.stop_all(false);
                    self.occlusion.shutdown();
                    self.display_power.shutdown();
                    self.capture.shutdown();
                    self.led.finish_shutdown();
                    return;
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {}
            }
            self.tick();
        }
    }

    /// Persists the global audio-output setting and, when it changed,
    /// respawns the live video/scene worker so the toggle takes effect
    /// immediately (`--mute` is decided in the spawn argv). A respawn
    /// blocked by a pending display handoff is deferred — the setting is
    /// already persisted and the next launch honors it. Returns the
    /// effective value.
    fn set_audio_output(&mut self, enabled: bool) -> Result<bool> {
        let changed = self.settings_store.set_audio_output(enabled)?;
        if changed
            && let Some(spec) = self.requested.clone()
            && matches!(spec.kind, RendererKind::Video | RendererKind::Scene)
            && !matches!(
                self.phase,
                WorkerPhase::Idle | WorkerPhase::Stopped | WorkerPhase::Quarantined
            )
            && let Err(error) = self.start_selected(spec, false)
        {
            eprintln!("event=settings.audio_respawn_deferred detail={error}");
        }
        Ok(self.settings_store.audio_output())
    }

    /// Persists the audio-response switch. A live scene or web worker is
    /// respawned, because its own capture is decided in the spawn argv
    /// (`--audio-response`). A
    /// respawn blocked by a pending display handoff is deferred — the
    /// setting is already persisted and the next launch honors it.
    fn set_audio_response(&mut self, enabled: bool) -> Result<bool> {
        let changed = self.settings_store.set_audio_response(enabled)?;
        if changed
            && let Some(spec) = self.requested.clone()
            && matches!(spec.kind, RendererKind::Scene | RendererKind::Web)
            && self.grant_store.grant(&spec.wallpaper_id).audio
            && !matches!(
                self.phase,
                WorkerPhase::Idle | WorkerPhase::Stopped | WorkerPhase::Quarantined
            )
            && let Err(error) = self.start_selected(spec, false)
        {
            eprintln!("event=settings.audio_response_respawn_deferred detail={error}");
        }
        Ok(self.settings_store.audio_response())
    }

    /// OpenRGB L3: persist first (the record only changes once the write
    /// succeeded), then apply live.
    fn set_led_settings(&mut self, patch: &LedPatch) -> Result<LedSettings> {
        let next = self.settings_store.led().patched(patch)?;
        if self.settings_store.set_led(next.clone())? {
            eprintln!(
                "event=led.settings enabled={} off_when_display_off={} game_mode={} mode={} brightness={} rate_hz={} disabled_devices={} white={} white_devices={} white_temperature={} full_brightness={}",
                next.enabled,
                next.off_when_display_off,
                next.game_mode,
                next.mode.as_str(),
                next.brightness,
                next.rate_hz,
                next.disabled_devices.len(),
                next.white,
                next.white_devices.len(),
                next.white_temperature,
                next.full_brightness
            );
            self.led.set_settings(next.clone());
            self.sync_display_power_detector();
            self.sync_occlusion_detector();
        }
        Ok(next)
    }

    /// Canvas C1b: persist first (the canvas only changes once the atomic
    /// write succeeded), then tell the worker to (re)load the file — or
    /// `led_canvas null` for the empty canvas.
    fn set_led_canvas(&mut self, canvas: &Canvas) -> Result<Canvas> {
        let effective = self.led_canvas.set(canvas)?;
        eprintln!("event=led.canvas placements={}", effective.placements.len());
        self.led.set_canvas(self.led_canvas.worker_path());
        Ok(effective)
    }

    /// Moves stored device ids (canvas, `led.disabled_devices`,
    /// `led.white_devices`) written
    /// under the old serial-less derivation to the ids the worker reports
    /// now (`led_ids`). Checked once per new worker status line; a failed
    /// write is logged and tried again with the next line.
    fn migrate_led_ids(&mut self) {
        let Some((at, devices)) = self.led.inventory() else {
            return;
        };
        if self.led_ids_checked == Some(at) {
            return;
        }
        self.led_ids_checked = Some(at);
        let canvas = crate::led_ids::migrate_canvas(self.led_canvas.canvas(), devices);
        let led = self.settings_store.led();
        let disabled = crate::led_ids::migrate_ids(&led.disabled_devices, devices);
        let white = crate::led_ids::migrate_ids(&led.white_devices, devices);
        if let Some(canvas) = canvas {
            match self.set_led_canvas(&canvas) {
                Ok(_) => eprintln!("event=led.ids_migrated store=canvas"),
                Err(error) => {
                    eprintln!("event=led.ids_migrate_failed store=canvas detail={error:#}")
                }
            }
        }
        if disabled.is_some() || white.is_some() {
            let patch = LedPatch {
                disabled_devices: disabled,
                white_devices: white,
                ..LedPatch::default()
            };
            match self.set_led_settings(&patch) {
                Ok(_) => eprintln!("event=led.ids_migrated store=settings"),
                Err(error) => {
                    eprintln!("event=led.ids_migrate_failed store=settings detail={error:#}");
                }
            }
        }
    }

    /// OpenRGB L3: level-triggered sync of the LED worker with the
    /// supervisor's own state — the active renderer's frame file (`None`
    /// when nothing is promoted) and the F3/F4 pause verdict — then one
    /// non-blocking lifecycle tick. Runs at the end of every supervisor
    /// tick, so apply, playlist advance, restart, rollback, stop, and every
    /// pause transition reach the worker without hooks in those paths.
    ///
    /// Game mode (`led.game_mode`): while a fullscreen window covers every
    /// display and the displays are awake, the screen capture helper runs
    /// and its frame file takes the renderer's place, so the lights follow
    /// the screen instead of being handed back. The renderer's own pause is
    /// untouched. Without a running helper everything is as without game
    /// mode.
    fn sync_led(&mut self) {
        let led = self.settings_store.led();
        let game = led.wants_occlusion() && self.desktop_covered && !self.displays_asleep;
        let rate_hz = led.rate_hz;
        self.capture.set_wanted(game, rate_hz);
        self.capture.tick();
        let captured = self.capture.frame().map(Path::to_path_buf);
        let frame = captured
            .clone()
            .or_else(|| self.active.as_ref().map(|worker| worker.frame_path.clone()));
        self.led.set_frame(frame.as_deref());
        // `game` implies the displays are awake, so the only pause reason
        // left is the covered desktop, which the capture answers.
        let paused = captured.is_none() && self.effective_render_pause();
        self.led.set_verdicts(paused, self.displays_asleep);
        self.led.tick();
        self.migrate_led_ids();
        self.config
            .led_audio_demand
            .store(self.led.audio_demand(), Ordering::Release);
    }

    /// F3 policy switch: persists, starts/stops the detector, and applies
    /// the new effective state to the live worker at once (turning the
    /// policy off while paused resumes immediately).
    fn set_pause_when_covered(&mut self, enabled: bool) -> Result<bool> {
        self.settings_store.set_pause_when_covered(enabled)?;
        self.sync_occlusion_detector();
        self.sync_render_pause();
        Ok(self.settings_store.pause_when_covered())
    }

    /// The occlusion helper runs while anything consumes its verdict: the
    /// F3 pause policy, or LED game mode. No detector → no verdict (a stale
    /// "covered" must not survive its consumers being switched off and on
    /// again).
    fn sync_occlusion_detector(&mut self) {
        let enabled =
            self.settings_store.pause_when_covered() || self.settings_store.led().wants_occlusion();
        self.occlusion.set_enabled(enabled);
        if !enabled && self.desktop_covered {
            self.desktop_covered = false;
            self.sync_render_pause();
        }
    }

    #[cfg(test)]
    fn occlusion_report_for_test(&mut self, covered: bool) -> WorkerStatus {
        self.desktop_covered = covered;
        self.sync_render_pause();
        self.status()
    }

    /// F4 policy switch: same contract as `set_pause_when_covered`, for the
    /// display power helper.
    fn set_pause_when_display_off(&mut self, enabled: bool) -> Result<bool> {
        self.settings_store.set_pause_when_display_off(enabled)?;
        self.sync_display_power_detector();
        self.sync_render_pause();
        Ok(self.settings_store.pause_when_display_off())
    }

    /// The display power helper runs while anything consumes its verdict:
    /// the F4 pause policy, or LED sync turning the lights off with the
    /// displays. No detector → no verdict (a stale "asleep" must not
    /// survive its consumers being switched off and on again).
    fn sync_display_power_detector(&mut self) {
        let enabled = self.settings_store.pause_when_display_off()
            || self.settings_store.led().wants_display_power();
        self.display_power.set_enabled(enabled);
        if !enabled {
            self.displays_asleep = false;
        }
    }

    #[cfg(test)]
    fn display_power_report_for_test(&mut self, asleep: bool) -> WorkerStatus {
        self.displays_asleep = asleep;
        self.sync_render_pause();
        self.status()
    }

    /// Either reason pauses; the worker only ever sees the combined state,
    /// so a fullscreen game ending while the displays are asleep (or the
    /// reverse) does not resume early.
    fn effective_render_pause(&self) -> bool {
        (self.settings_store.pause_when_covered() && self.desktop_covered)
            || (self.settings_store.pause_when_display_off() && self.displays_asleep)
    }

    /// Brings the active worker in line with the effective pause state.
    /// Candidates are never paused (the canary needs real frames); the
    /// promoted worker picks the state up here right after promotion, and
    /// a rolled-back worker re-synchronizes the same way.
    fn sync_render_pause(&mut self) {
        let desired = self.effective_render_pause();
        let generation = self.display_generation.max(1);
        let Some(worker) = self.active.as_mut() else {
            return;
        };
        if worker.render_paused == desired {
            return;
        }
        match RenderPause::new(generation, desired)
            .and_then(|message| encode_render_pause(&message))
        {
            Ok(bytes) => {
                let mut coalesced = 0;
                if let Err(error) = queue_control_message(
                    &worker.input,
                    bytes,
                    &mut worker.pending_pause,
                    &mut coalesced,
                ) {
                    eprintln!("event=renderer.pause_write_error detail={error}");
                    return;
                }
                worker.render_paused = desired;
                raise_ack_ceiling(worker, generation);
                eprintln!(
                    "event=renderer.render_pause paused={desired} generation={generation} pid={}",
                    worker.child.id()
                );
            }
            Err(error) => eprintln!("event=renderer.pause_encode_error detail={error}"),
        }
    }

    fn start_selected(&mut self, spec: StartSpec, clear_failure: bool) -> Result<WorkerStatus> {
        // The RPC layer validated this spec once (StartSpec::into_validated);
        // preflight must not run again here because it blocks the single
        // supervisor thread on up to 16 MiB of scene/web content reads.
        if self.retired.is_some() {
            bail!("display handoff is still awaiting acknowledgement");
        }
        self.stop_candidate(false);
        self.pending = None;
        self.restart_count = 0;
        self.last_failure = None;
        let identity = spec.identity();
        let legacy = spec.legacy_identity();
        if clear_failure {
            self.persisted.records.remove(&identity);
            self.persisted.records.remove(&legacy);
            self.store.save(&self.persisted)?;
        } else if let Some(record) = self
            .persisted
            .records
            .get(&identity)
            .or_else(|| self.persisted.records.get(&legacy))
            .filter(|record| record.quarantined)
            .cloned()
        {
            // Surface WHY it is quarantined: the record's last failure and
            // detail ride along in status() so the apply error can name the
            // cause instead of the bare phase (B4).
            self.last_failure = Some((record.last_failure, record.last_detail));
            self.requested = Some(spec);
            self.phase = if self.active.is_some() {
                WorkerPhase::RolledBack
            } else {
                WorkerPhase::Quarantined
            };
            return Ok(self.status());
        }
        self.requested = Some(spec.clone());
        match self.spawn_worker(spec.clone()) {
            Ok(worker) => {
                self.candidate = Some(worker);
                self.phase = if self.active.is_some() {
                    WorkerPhase::Canary
                } else {
                    WorkerPhase::Starting
                };
            }
            Err(error) => {
                self.handle_candidate_failure(FailureKind::LaunchFailed, error.to_string(), spec);
            }
        }
        Ok(self.status())
    }

    fn stop_selected(&mut self) -> Result<WorkerStatus> {
        self.pending = None;
        self.stop_all(true);
        self.phase = WorkerPhase::Stopped;
        self.store.save(&self.persisted)?;
        Ok(self.status())
    }

    fn acknowledge_display(&mut self, generation: u64) -> Result<WorkerStatus> {
        let expected = self
            .retired
            .as_ref()
            .map_or(self.display_generation, |retired| retired.generation);
        if generation != expected {
            bail!("display generation mismatch: current is {}", expected);
        }
        if let Some(retired) = self.retired.take() {
            let Some(spec) = self.active.as_ref().map(|worker| worker.spec.clone()) else {
                self.retired = Some(retired);
                bail!("cannot acknowledge a handoff without an active renderer");
            };
            if let Err(error) = self.persist_last_good(&spec, &retired.promotion_snapshot) {
                self.retired = Some(retired);
                return Err(error.context("persist promoted fallback before acknowledgement"));
            }
            self.stop_worker(retired.worker, true);
            self.clear_success_record(&spec);
        }
        if self.active.is_some() && self.candidate.is_none() {
            self.phase = WorkerPhase::Live;
        }
        Ok(self.status())
    }

    fn spawn_worker(&mut self, spec: StartSpec) -> Result<ActiveWorker> {
        self.launch_serial = self.launch_serial.wrapping_add(1);
        // Fails closed when this kind has no configured binary; the launch
        // never falls back to another kind's renderer.
        let renderer_path = self.config.renderer_path_for(spec.kind)?;
        let frame_path = self.config.runtime_dir.join(format!(
            "frame-{}-{}.bin",
            std::process::id(),
            self.launch_serial
        ));
        // Private per-worker HOME, chmod 0700: Chromium-style web renderers
        // take a profile lock under $HOME, so a shared HOME would let the
        // canary and the active worker contend on it during handoff.
        let home_dir = self
            .config
            .runtime_dir
            .join(format!("home-{}", self.launch_serial));
        fs::create_dir_all(&home_dir)
            .with_context(|| format!("create renderer home {}", home_dir.display()))?;
        fs::set_permissions(&home_dir, fs::Permissions::from_mode(0o700))
            .with_context(|| format!("protect renderer home {}", home_dir.display()))?;
        let mut command = ProcessCommand::new(&renderer_path);
        command
            .arg("--output")
            .arg(&frame_path)
            .arg("--width")
            .arg(spec.width.to_string())
            .arg("--height")
            .arg(spec.height.to_string())
            .arg("--fps")
            .arg(spec.fps.to_string())
            .arg("--scaling")
            .arg(spec.scaling.as_str());
        // Global wallpaper-audio setting (settings-v1.json, re-read per
        // spawn like grants): while audio output is disabled, video and
        // scene workers launch muted. Web workers are always muted by
        // their own policy and the test kind has no audio path, so
        // neither receives the flag.
        if matches!(spec.kind, RendererKind::Video | RendererKind::Scene)
            && !self.settings_store.audio_output()
        {
            command.arg("--mute");
        }
        // Audio response (scene and web kinds): the worker captures the
        // system audio itself and analyses it with the engine's response
        // analysis, so the gate is the spawn argv — the global
        // audio-response setting AND the wallpaper's audio grant, both
        // re-read per spawn. Without the flag it never opens a capture
        // stream. (The daemon's `audio_bands` are coarse levels for LED
        // sync; the OWE workers ignore them.)
        if matches!(spec.kind, RendererKind::Scene | RendererKind::Web)
            && self.settings_store.audio_response()
            && self.grant_store.grant(&spec.wallpaper_id).audio
        {
            command.arg("--audio-response");
        }
        if let Some(content) = &spec.content {
            let path = match content {
                ContentSpec::Video { path } | ContentSpec::Scene { path } => path,
                ContentSpec::Web { root } => root,
            };
            command.arg("--content").arg(path);
        }
        if spec.kind == RendererKind::Scene
            && let Some(assets_dir) = &self.config.scene_assets_dir
        {
            command.arg("--assets-dir").arg(assets_dir);
        }
        // SR-3b: the killable shader-compile helper, scene kind only.
        // Absent -> the flag is simply omitted (the renderer's own
        // sibling-resolution fallback still applies; see
        // `shader_helper::ShaderHelper::new`, kwe-scene-renderer).
        if spec.kind == RendererKind::Scene
            && let Some(shader_helper) = &self.config.shader_helper_path
        {
            command.arg("--shader-helper").arg(shader_helper);
        }
        if let Some(count) = spec.stderr_lines {
            command.arg("--stderr-lines").arg(count.to_string());
        }
        if spec.kind == RendererKind::Web {
            // The worker's session-scoped liveness heartbeat (a page wedged
            // after first paint otherwise looks alive forever behind the
            // keepalive re-publication).
            command
                .arg("--web-heartbeat-ms")
                .arg(self.config.web_heartbeat_ms.to_string())
                .arg("--web-heartbeat-max-failures")
                .arg(self.config.web_heartbeat_max_failures.to_string());
            // BETA_M2c: the per-wallpaper network grant is the only path to
            // --allow-network (the M2b per-request test hook is removed).
            // The record is re-read at every spawn, so a revocation makes
            // the next launch build the bwrap sandbox with --unshare-net
            // again; every ungranted worker keeps the netns isolation.
            if self.grant_store.grant(&spec.wallpaper_id).network {
                command.arg("--allow-network");
            }
        }
        command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .env_clear()
            .envs(env_allowlist(
                spec.kind,
                &home_dir,
                self.settings_store.audio_output(),
            ));
        // OWE scene workers compile scene shaders on load; a persistent
        // cache directory (the per-launch HOME is wiped on reap) keeps
        // restarts from paying the full compile again.
        if spec.kind == RendererKind::Scene {
            let cache_dir = self.config.state_dir.join("scene-shader-cache");
            if let Err(error) = fs::create_dir_all(&cache_dir) {
                eprintln!(
                    "event=renderer.scene_cache_dir_error path={} detail={error}",
                    cache_dir.display()
                );
            } else {
                let _ = fs::set_permissions(&cache_dir, fs::Permissions::from_mode(0o700));
                command.env("XDG_CACHE_HOME", &cache_dir);
            }
        }
        if let Some(fault) = &spec.test_fault {
            match fault {
                TestFault::StartupHang => {
                    command.arg("--startup-hang");
                }
                TestFault::Hang { after } => {
                    command.arg("--hang-after").arg(after.to_string());
                }
                TestFault::Corrupt { after } => {
                    command.arg("--corrupt-after").arg(after.to_string());
                }
                TestFault::Exit { after } => {
                    command.arg("--exit-after").arg(after.to_string());
                }
                TestFault::IgnoreTermHang { after } => {
                    command
                        .arg("--hang-after")
                        .arg(after.to_string())
                        .arg("--ignore-term");
                }
                TestFault::MemoryPressure { after, mib } => {
                    command
                        .arg("--memory-pressure-after")
                        .arg(after.to_string())
                        .arg("--memory-pressure-mib")
                        .arg(mib.to_string());
                }
            }
        }
        let expected_parent = i32::try_from(std::process::id()).context("daemon pid overflow")?;
        let resource_limits = self.config.resource_limits_for(spec.kind);
        // SAFETY: this closure runs in the child after fork and before exec. It
        // calls only async-signal-safe libc functions and does not allocate.
        unsafe {
            command.pre_exec(move || {
                if libc::setpgid(0, 0) != 0 {
                    return Err(io::Error::last_os_error());
                }
                if libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL, 0, 0, 0) != 0 {
                    return Err(io::Error::last_os_error());
                }
                if libc::getppid() != expected_parent {
                    return Err(io::Error::new(
                        io::ErrorKind::Interrupted,
                        "daemon exited before renderer exec",
                    ));
                }
                if libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 {
                    return Err(io::Error::last_os_error());
                }
                apply_resource_limits(resource_limits)?;
                Ok(())
            });
        }
        let mut child = match command.spawn() {
            Ok(child) => child,
            Err(error) => {
                cleanup_renderer_home(&home_dir);
                return Err(error)
                    .with_context(|| format!("launch renderer {}", renderer_path.display()));
            }
        };
        let channels = (|| -> Result<(ChildStdin, ChildStdout, ChildStderr)> {
            let input = child
                .stdin
                .take()
                .context("renderer input pipe unavailable")?;
            let input_ack = child
                .stdout
                .take()
                .context("renderer input acknowledgement pipe unavailable")?;
            let stderr = child
                .stderr
                .take()
                .context("renderer diagnostic pipe unavailable")?;
            set_nonblocking(input.as_raw_fd()).context("configure renderer input pipe")?;
            set_nonblocking(input_ack.as_raw_fd())
                .context("configure renderer acknowledgement pipe")?;
            set_nonblocking(stderr.as_raw_fd()).context("configure renderer diagnostic pipe")?;
            Ok((input, input_ack, stderr))
        })();
        let (input, input_ack, stderr) = match channels {
            Ok(channels) => channels,
            Err(error) => {
                terminate_and_reap(&mut child, self.config.stop_grace);
                // The renderer may already have created its frame file.
                let _ = fs::remove_file(&frame_path);
                cleanup_renderer_home(&home_dir);
                return Err(error);
            }
        };
        let now = Instant::now();
        Ok(ActiveWorker {
            spec,
            child,
            home_path: home_dir,
            frame_path,
            reader: None,
            started: now,
            last_progress: now,
            last_snapshot_saved: None,
            sequence: 0,
            input,
            input_ack,
            input_ack_buffer: Vec::with_capacity(MAX_ACK_BUFFER_BYTES),
            input_sequence: 0,
            input_ack_sequence: 0,
            pending_input: None,
            input_coalesced: 0,
            input_protocol_errors: 0,
            pointer_inside: false,
            pointer_x: 0,
            pointer_y: 0,
            pending_audio: None,
            audio_coalesced: 0,
            pending_media: None,
            media_coalesced: 0,
            pending_pause: None,
            render_paused: false,
            stderr,
            stderr_ring: StderrRing::default(),
        })
    }

    fn forward_pointer_input(
        &mut self,
        generation: u64,
        phase: PointerPhase,
        x: f64,
        y: f64,
        button: Option<PointerButton>,
    ) -> Result<WorkerStatus> {
        if generation == 0 || generation != self.display_generation {
            bail!("pointer input display generation is stale or invalid");
        }
        let worker = self
            .active
            .as_mut()
            .context("no promoted renderer is available for pointer input")?;
        let sequence = worker
            .input_sequence
            .checked_add(1)
            .context("pointer input sequence exhausted")?;
        let message = match button {
            Some(button) => PointerMessage::button_event(sequence, phase, button, x, y)?,
            None => PointerMessage::from_normalized(sequence, phase, x, y)?,
        };
        let bytes = encode_pointer_line(&message)?;
        queue_control_message(
            &worker.input,
            bytes,
            &mut worker.pending_input,
            &mut worker.input_coalesced,
        )?;
        worker.input_sequence = sequence;
        worker.pointer_inside = phase != PointerPhase::Leave;
        worker.pointer_x = message.x;
        worker.pointer_y = message.y;
        Ok(self.status())
    }

    /// An `audio.forward` frame from any other caller (tests, an external
    /// producer): renderer delivery follows the grant as always.
    #[cfg(test)]
    fn forward_audio_frame(&mut self, generation: u64, frame: AudioFrame) -> Result<WorkerStatus> {
        self.forward_audio_frame_from(generation, frame, false)
    }

    fn forward_audio_frame_from(
        &mut self,
        generation: u64,
        frame: AudioFrame,
        from_capture: bool,
    ) -> Result<WorkerStatus> {
        // Review fixes B: the renderer-less LED path. Before any renderer
        // was ever promoted (display generation 0) the capture worker sends
        // generation 0; such a frame reaches ONLY the LED worker, and only
        // while it would use it (audio mode, running, not paused). No
        // renderer exists to receive it, so the renderer gates below are
        // untouched; everything else about generation 0 stays rejected.
        if generation == 0 && self.display_generation == 0 && self.led.consumes_audio() {
            let bytes = encode_audio_frame(&frame)?;
            self.led.offer_audio(&bytes);
            return Ok(self.status());
        }
        if generation == 0 || generation != self.display_generation {
            bail!("audio frame display generation is stale or invalid");
        }
        let bytes = encode_audio_frame(&frame)?;
        // OpenRGB L3: tee the exact renderer line to the LED worker. Never
        // blocks (nonblocking pipe, one pending line, latest wins), and is
        // independent of the wallpaper's audio grant: the grant protects
        // the system audio from untrusted wallpaper content; the LED worker
        // is daemon-owned code the user enabled.
        self.led.offer_audio(&bytes);
        // The global audio-response setting sits above every grant: while
        // it is off no renderer hears the system, whoever produced the
        // frame (the daemon's capture may still run for LED sync). Not a
        // grant drop: nothing is counted or logged per frame. This replaces
        // the C2 (R2) rule that LED-only capture never reached renderers —
        // audio response is on by default now (maintainer decision
        // 2026-12-28), so a granted wallpaper is meant to hear it.
        let _ = from_capture;
        if !self.settings_store.audio_response() {
            return Ok(self.status());
        }
        let worker = self
            .active
            .as_mut()
            .context("no promoted renderer is available for audio forwarding")?;
        // BETA_M2c: the audio grant gates delivery, not capture — the
        // capture worker keeps running (capture is global) and frames for a
        // wallpaper without the audio grant are dropped silently latest-wins,
        // counted in status and logged at a bounded rate.
        if !self.grant_store.grant(&worker.spec.wallpaper_id).audio {
            self.audio_grant_dropped = self.audio_grant_dropped.saturating_add(1);
            log_audio_grant_drop();
            return Ok(self.status());
        }
        queue_control_message(
            &worker.input,
            bytes,
            &mut worker.pending_audio,
            &mut worker.audio_coalesced,
        )?;
        // The wire sequence carries the display generation by design; raise
        // the acceptance ceiling so the worker's echoed ack passes below
        // (mirrors the pointer path's bookkeeping).
        raise_ack_ceiling(worker, generation);
        Ok(self.status())
    }

    fn forward_media_state(&mut self, generation: u64, state: MediaState) -> Result<WorkerStatus> {
        if generation == 0 || generation != self.display_generation {
            bail!("media state display generation is stale or invalid");
        }
        let worker = self
            .active
            .as_mut()
            .context("no promoted renderer is available for media state")?;
        let bytes = encode_media_state(&state)?;
        queue_control_message(
            &worker.input,
            bytes,
            &mut worker.pending_media,
            &mut worker.media_coalesced,
        )?;
        // The wire sequence carries the display generation by design; raise
        // the acceptance ceiling so the worker's echoed ack passes below
        // (mirrors the pointer path's bookkeeping).
        raise_ack_ceiling(worker, generation);
        Ok(self.status())
    }

    fn service_active_input(&mut self) {
        let Some(worker) = self.active.as_mut() else {
            return;
        };
        drain_input_acks(worker);
        flush_pending(
            &worker.input,
            &mut worker.pending_input,
            &mut worker.input_protocol_errors,
            "renderer.input_write_error",
        );
        flush_pending(
            &worker.input,
            &mut worker.pending_audio,
            &mut worker.input_protocol_errors,
            "renderer.audio_write_error",
        );
        flush_pending(
            &worker.input,
            &mut worker.pending_media,
            &mut worker.input_protocol_errors,
            "renderer.media_write_error",
        );
        flush_pending(
            &worker.input,
            &mut worker.pending_pause,
            &mut worker.input_protocol_errors,
            "renderer.pause_write_error",
        );
    }

    fn tick(&mut self) {
        self.tick_renderers();
        self.sync_led();
    }

    fn tick_renderers(&mut self) {
        self.service_active_input();
        // F3: reap/restart the detector; losing it drops any covered verdict
        // so the wallpaper resumes rather than staying frozen.
        if self.occlusion.tick() && self.desktop_covered {
            self.desktop_covered = false;
            self.sync_render_pause();
        }
        // F4: same rule for the display power helper.
        if self.display_power.tick() && self.displays_asleep {
            self.displays_asleep = false;
            self.sync_render_pause();
        }
        if self
            .retired
            .as_ref()
            .is_some_and(|retired| Instant::now() >= retired.deadline)
        {
            self.complete_handoff_timeout();
        }

        if self.candidate.is_none()
            && let Some(pending) = self.pending.take()
        {
            if Instant::now() < pending.at {
                self.pending = Some(pending);
            } else {
                match self.spawn_worker(pending.spec.clone()) {
                    Ok(worker) => {
                        self.candidate = Some(worker);
                        self.phase = if self.active.is_some() {
                            WorkerPhase::Canary
                        } else {
                            WorkerPhase::Starting
                        };
                    }
                    Err(error) => self.handle_candidate_failure(
                        FailureKind::LaunchFailed,
                        error.to_string(),
                        pending.spec,
                    ),
                }
            }
        }

        let active_observation = self
            .active
            .as_mut()
            .and_then(|worker| inspect_worker(worker, &self.config));
        if let Some(observation) = active_observation {
            match observation {
                WorkerObservation::Progress => {
                    let should_save = self.retired.is_none()
                        && self.active.as_ref().is_some_and(|worker| {
                            worker.last_snapshot_saved.is_none_or(|saved| {
                                Instant::now().duration_since(saved) >= SNAPSHOT_INTERVAL
                            })
                        });
                    // The pixel copy is paid only here, not on every tick;
                    // a torn read (Busy) simply retries on the next tick.
                    let snapshot = should_save
                        .then(|| self.active.as_ref().and_then(worker_frame_snapshot))
                        .flatten();
                    if let Some(snapshot) = snapshot {
                        if let Some(worker) = self.active.as_mut() {
                            worker.last_snapshot_saved = Some(Instant::now());
                        }
                        let spec = self.active.as_ref().map(|worker| worker.spec.clone());
                        if let Some(spec) = spec
                            && let Err(error) = self.persist_last_good(&spec, &snapshot)
                        {
                            eprintln!("event=renderer.snapshot_error detail={error}");
                        }
                    }
                }
                WorkerObservation::Failure(kind, detail) => {
                    self.handle_active_failure(kind, detail);
                }
            }
        }

        let candidate_observation = self
            .candidate
            .as_mut()
            .and_then(|worker| inspect_worker(worker, &self.config));
        if let Some(observation) = candidate_observation {
            match observation {
                WorkerObservation::Progress => {
                    let ready = self.candidate.as_ref().is_some_and(|worker| {
                        worker.sequence >= 3
                            && Instant::now().duration_since(worker.started)
                                >= self.config.canary_duration
                    });
                    if ready {
                        // Promotion needs the pixels (last-good still); a torn
                        // read waits for the next progress tick.
                        if let Some(snapshot) =
                            self.candidate.as_ref().and_then(worker_frame_snapshot)
                        {
                            self.promote_candidate(snapshot);
                        }
                    } else if self.active.is_some() {
                        self.phase = WorkerPhase::Canary;
                    }
                }
                WorkerObservation::Failure(kind, detail) => {
                    if let Some(spec) = self.candidate.as_ref().map(|worker| worker.spec.clone()) {
                        self.stop_candidate(false);
                        self.handle_candidate_failure(kind, detail, spec);
                    }
                }
            }
        }
    }

    fn promote_candidate(&mut self, snapshot: FrameSnapshot) {
        let Some(mut promoted) = self.candidate.take() else {
            return;
        };
        promoted.last_snapshot_saved = Some(Instant::now());
        let promoted_spec = promoted.spec.clone();
        let previous = self.active.take();
        if previous.is_none()
            && let Err(error) = self.persist_last_good(&promoted_spec, &snapshot)
        {
            self.stop_worker(promoted, false);
            self.handle_candidate_failure(
                FailureKind::InvalidFrame,
                format!("persist_last_good:{error}"),
                promoted_spec,
            );
            return;
        }
        self.active = Some(promoted);
        self.display_generation = self.display_generation.wrapping_add(1).max(1);
        self.pending = None;
        self.restart_count = 0;
        // F3: the promoted worker rendered live for the canary; it inherits
        // the effective pause state only now that it is the display.
        self.sync_render_pause();
        if let Some(worker) = previous {
            self.retired = Some(RetiredWorker {
                worker,
                generation: self.display_generation,
                deadline: Instant::now() + self.config.handoff_timeout,
                promotion_snapshot: snapshot,
            });
            self.phase = WorkerPhase::AwaitingAck;
        } else {
            self.clear_success_record(&promoted_spec);
            self.phase = WorkerPhase::Live;
        }
        eprintln!(
            "event=renderer.promoted generation={} wallpaper_id={} content_hash={}",
            self.display_generation,
            self.active
                .as_ref()
                .map(|worker| worker.spec.wallpaper_id.as_str())
                .unwrap_or("unknown"),
            self.active
                .as_ref()
                .map(|worker| worker.spec.content_hash.as_str())
                .unwrap_or("unknown")
        );
    }

    fn handle_active_failure(&mut self, kind: FailureKind, detail: String) {
        let Some(worker) = self.active.take() else {
            return;
        };
        // A worker that already published and then exits 73/74 (web
        // heartbeat exit after first paint, say) failed at runtime: that is
        // a strike like any other exit, not a refusal.
        let kind = if kind == FailureKind::Refused {
            FailureKind::ProcessExit
        } else {
            kind
        };
        let spec = worker.spec.clone();
        self.stop_worker(worker, false);
        if let Some(retired) = self.retired.take() {
            self.active = Some(retired.worker);
            self.display_generation = self.display_generation.wrapping_add(1).max(1);
            self.sync_render_pause();
            self.requested = Some(spec.clone());
            let quarantined = self.record_failure(kind, &detail, &spec);
            if quarantined {
                self.phase = WorkerPhase::RolledBack;
                self.pending = None;
            } else {
                self.restart_count = self.restart_count.saturating_add(1);
                self.phase = WorkerPhase::Restarting;
                self.pending = Some(PendingRestart {
                    spec,
                    at: Instant::now() + self.config.restart_delay,
                });
            }
            eprintln!(
                "event=renderer.rollback generation={} detail={}",
                self.display_generation,
                truncate_detail(&detail)
            );
            return;
        }
        let quarantined = self.record_failure(kind, &detail, &spec);
        if self.candidate.is_some() {
            self.phase = WorkerPhase::Starting;
        } else if quarantined {
            self.requested = Some(spec);
            self.phase = WorkerPhase::Quarantined;
        } else {
            self.requested = Some(spec.clone());
            self.restart_count = self.restart_count.saturating_add(1);
            self.phase = WorkerPhase::Restarting;
            self.pending = Some(PendingRestart {
                spec,
                at: Instant::now() + self.config.restart_delay,
            });
        }
    }

    fn handle_candidate_failure(&mut self, kind: FailureKind, detail: String, spec: StartSpec) {
        if kind == FailureKind::Refused {
            // Refusal: the worker told us this content cannot run in this
            // environment/build. Retrying would only repeat the answer, and
            // three repeats used to ban the content (B4). Stop here, keep
            // the detail for status()/apply, strike nothing, persist
            // nothing; an active wallpaper stays on screen (RolledBack).
            self.last_failure = Some((kind, truncate_detail(&detail)));
            self.pending = None;
            self.requested = Some(spec.clone());
            self.phase = if self.active.is_some() {
                WorkerPhase::RolledBack
            } else {
                WorkerPhase::Stopped
            };
            eprintln!(
                "event=renderer.refused wallpaper_id={} content_hash={} detail={}",
                spec.wallpaper_id,
                spec.content_hash,
                truncate_detail(&detail)
            );
            return;
        }
        let quarantined = self.record_failure(kind, &detail, &spec);
        if quarantined {
            self.phase = if self.active.is_some() {
                WorkerPhase::RolledBack
            } else {
                WorkerPhase::Quarantined
            };
            self.pending = None;
            eprintln!(
                "event=renderer.quarantined wallpaper_id={} content_hash={}",
                spec.wallpaper_id, spec.content_hash
            );
        } else {
            self.restart_count = self.restart_count.saturating_add(1);
            self.phase = WorkerPhase::Restarting;
            self.pending = Some(PendingRestart {
                spec,
                at: Instant::now() + self.config.restart_delay,
            });
        }
    }

    fn record_failure(&mut self, kind: FailureKind, detail: &str, spec: &StartSpec) -> bool {
        let identity = spec.identity();
        // Migrate a pre-M1a `id:hash` record onto the kind-qualified key so
        // its failure history (and quarantine state) carries over instead of
        // restarting; from here on each kind is tracked independently.
        if let Some(record) = self.persisted.records.remove(&spec.legacy_identity())
            && !self.persisted.records.contains_key(&identity)
        {
            self.persisted.records.insert(identity.clone(), record);
        }
        if !self.persisted.records.contains_key(&identity)
            && self.persisted.records.len() >= MAX_RECORDS
            && let Some(oldest) = self
                .persisted
                .records
                .iter()
                .min_by_key(|(_, record)| record.updated_unix_seconds)
                .map(|(key, _)| key.clone())
        {
            self.persisted.records.remove(&oldest);
        }
        let record = self
            .persisted
            .records
            .entry(identity)
            .or_insert_with(|| FailureRecord {
                wallpaper_id: spec.wallpaper_id.clone(),
                content_hash: spec.content_hash.clone(),
                failures: 0,
                quarantined: false,
                last_failure: kind,
                last_detail: String::new(),
                updated_unix_seconds: 0,
            });
        record.failures = record.failures.saturating_add(1);
        record.quarantined = record.failures >= self.config.max_failures;
        record.last_failure = kind;
        record.last_detail = truncate_detail(detail);
        record.updated_unix_seconds = unix_seconds();
        let quarantined = record.quarantined;
        self.last_failure = Some((kind, record.last_detail.clone()));
        if let Err(error) = self.store.save(&self.persisted) {
            eprintln!("event=renderer.state_save_error detail={error}");
        }
        quarantined
    }

    fn complete_handoff_timeout(&mut self) {
        let Some(retired) = self.retired.take() else {
            return;
        };
        let Some(spec) = self.active.as_ref().map(|worker| worker.spec.clone()) else {
            self.active = Some(retired.worker);
            self.phase = WorkerPhase::RolledBack;
            self.sync_render_pause();
            return;
        };
        match self.persist_last_good(&spec, &retired.promotion_snapshot) {
            Ok(()) => {
                self.stop_worker(retired.worker, true);
                self.clear_success_record(&spec);
                self.phase = WorkerPhase::Live;
                eprintln!(
                    "event=renderer.handoff_timeout generation={} action=commit",
                    self.display_generation
                );
            }
            Err(error) => {
                let detail = format!("persist_last_good:{error}");
                if let Some(failed) = self.active.take() {
                    self.stop_worker(failed, false);
                }
                self.active = Some(retired.worker);
                self.display_generation = self.display_generation.wrapping_add(1).max(1);
                self.sync_render_pause();
                self.handle_candidate_failure(FailureKind::InvalidFrame, detail, spec);
            }
        }
    }

    fn clear_success_record(&mut self, spec: &StartSpec) {
        self.persisted.records.remove(&spec.identity());
        self.persisted.records.remove(&spec.legacy_identity());
        self.last_failure = None;
        if let Err(error) = self.store.save(&self.persisted) {
            eprintln!("event=renderer.state_save_error detail={error}");
        }
    }

    fn stop_worker(&mut self, mut worker: ActiveWorker, count_forced: bool) {
        let forced = terminate_and_reap(&mut worker.child, self.config.stop_grace);
        if forced && count_forced {
            self.persisted.forced_kill_count = self.persisted.forced_kill_count.saturating_add(1);
        }
        if let Err(error) = fs::remove_file(&worker.frame_path)
            && error.kind() != io::ErrorKind::NotFound
        {
            eprintln!("event=renderer.frame_cleanup_error detail={error}");
        }
        cleanup_renderer_home(&worker.home_path);
    }

    fn stop_candidate(&mut self, count_forced: bool) {
        if let Some(worker) = self.candidate.take() {
            self.stop_worker(worker, count_forced);
        }
    }

    fn stop_all(&mut self, count_forced: bool) {
        self.stop_candidate(count_forced);
        if let Some(retired) = self.retired.take() {
            self.stop_worker(retired.worker, count_forced);
        }
        if let Some(worker) = self.active.take() {
            self.stop_worker(worker, count_forced);
        }
    }

    fn persist_last_good(&mut self, spec: &StartSpec, snapshot: &FrameSnapshot) -> Result<()> {
        let previous = self.persisted.last_good.clone();
        let path = self.store.save_last_good(
            snapshot,
            previous.as_ref().map(|record| record.file.as_str()),
        )?;
        self.persisted.last_good = Some(LastGoodRecord {
            wallpaper_id: spec.wallpaper_id.clone(),
            content_hash: spec.content_hash.clone(),
            width: snapshot.spec.width,
            height: snapshot.spec.height,
            sequence: snapshot.sequence,
            file: path
                .file_name()
                .and_then(|name| name.to_str())
                .unwrap_or("last-good-a.ppm")
                .to_string(),
            updated_unix_seconds: unix_seconds(),
        });
        if let Err(error) = self.store.save(&self.persisted) {
            self.persisted.last_good = previous;
            return Err(error);
        }
        Ok(())
    }

    fn status(&self) -> WorkerStatus {
        let active = self.active.as_ref();
        let requested = self.requested.as_ref();
        let candidate = self.candidate.as_ref();
        let record = requested.and_then(|spec| {
            self.persisted
                .records
                .get(&spec.identity())
                .or_else(|| self.persisted.records.get(&spec.legacy_identity()))
        });
        // The active worker is the supervised process, so its kind names the
        // limits that were actually applied; idle/quarantined falls back to
        // the requested kind so the reported budget matches what will be
        // applied, then to the test budget as the former single policy.
        let status_kind = active
            .map(|worker| worker.spec.kind)
            .or_else(|| requested.map(|spec| spec.kind))
            .unwrap_or(RendererKind::Test);
        WorkerStatus {
            phase: self.phase,
            kind: status_kind,
            wallpaper_id: active.map(|worker| worker.spec.wallpaper_id.clone()),
            content_hash: active.map(|worker| worker.spec.content_hash.clone()),
            pid: active.map(|worker| worker.child.id()),
            frame_file: active.map(|worker| worker.frame_path.clone()),
            last_good_file: self
                .persisted
                .last_good
                .as_ref()
                .map(|record| self.store.directory.join(&record.file)),
            sequence: active.map_or(0, |worker| worker.sequence),
            failures: record.map_or(0, |record| record.failures),
            restart_count: self.restart_count,
            forced_kill_count: self.persisted.forced_kill_count,
            last_failure: self.last_failure.as_ref().map(|(kind, _)| *kind),
            last_failure_detail: self.last_failure.as_ref().map(|(_, detail)| detail.clone()),
            quarantined: record.is_some_and(|record| record.quarantined),
            scaling: active
                .map(|worker| worker.spec.scaling)
                .or_else(|| requested.map(|spec| spec.scaling))
                .unwrap_or_default(),
            requested_wallpaper_id: requested.map(|spec| spec.wallpaper_id.clone()),
            requested_content_hash: requested.map(|spec| spec.content_hash.clone()),
            candidate_pid: candidate.map(|worker| worker.child.id()),
            candidate_frame_file: candidate.map(|worker| worker.frame_path.clone()),
            candidate_sequence: candidate.map_or(0, |worker| worker.sequence),
            previous_pid: self
                .retired
                .as_ref()
                .map(|retired| retired.worker.child.id()),
            previous_frame_file: self
                .retired
                .as_ref()
                .map(|retired| retired.worker.frame_path.clone()),
            display_generation: self.display_generation,
            awaiting_display_ack: self.retired.is_some(),
            resource_limits: self.config.resource_limits_for(status_kind),
            input_sequence: active.map_or(0, |worker| worker.input_sequence),
            input_ack_sequence: active.map_or(0, |worker| worker.input_ack_sequence),
            input_pending: active.is_some_and(|worker| worker.pending_input.is_some()),
            input_coalesced: active.map_or(0, |worker| worker.input_coalesced),
            input_protocol_errors: active.map_or(0, |worker| worker.input_protocol_errors),
            pointer_inside: active.is_some_and(|worker| worker.pointer_inside),
            pointer_x: active.map_or(0, |worker| worker.pointer_x),
            pointer_y: active.map_or(0, |worker| worker.pointer_y),
            audio_pending: active.is_some_and(|worker| worker.pending_audio.is_some()),
            audio_coalesced: active.map_or(0, |worker| worker.audio_coalesced),
            audio_grant_dropped: self.audio_grant_dropped,
            media_pending: active.is_some_and(|worker| worker.pending_media.is_some()),
            media_coalesced: active.map_or(0, |worker| worker.media_coalesced),
            stderr_tail: active.map_or_else(Vec::new, |worker| worker.stderr_ring.tail.clone()),
            stderr_dropped_bytes: active.map_or(0, |worker| worker.stderr_ring.dropped_bytes),
            capability_limitations: active
                .map(|worker| worker.spec.capability_limitations.clone())
                .or_else(|| requested.map(|spec| spec.capability_limitations.clone()))
                .unwrap_or_default(),
            pause_when_covered: self.settings_store.pause_when_covered(),
            desktop_covered: self.desktop_covered,
            render_paused: active.is_some_and(|worker| worker.render_paused),
            occlusion_detector: self.occlusion.status(),
            pause_when_display_off: self.settings_store.pause_when_display_off(),
            displays_asleep: self.displays_asleep,
            display_power_detector: self.display_power.status(),
            screen_capture: self.capture.status(),
        }
    }
}

enum WorkerObservation {
    /// The frame sequence advanced since the last tick (header-only read).
    Progress,
    Failure(FailureKind, String),
}

/// Full pixel copy of the worker's current frame, for the few call sites
/// that consume pixels (promotion, the periodic last-good still). `None`
/// when the reader is not open yet or the read tore.
fn worker_frame_snapshot(worker: &ActiveWorker) -> Option<FrameSnapshot> {
    worker
        .reader
        .as_ref()
        .and_then(|reader| reader.snapshot().ok())
}

fn inspect_worker(
    worker: &mut ActiveWorker,
    config: &SupervisorConfig,
) -> Option<WorkerObservation> {
    match worker.child.try_wait() {
        Ok(Some(status)) => {
            // Drain the full diagnostic pipe once the child is gone so the
            // final stderr lands in the ring before the caller reaps it.
            drain_stderr(worker, usize::MAX);
            // Any worker exiting 71 declares a resource limit (memory
            // denied): the test renderer's memory-pressure fault and the
            // scene worker's QuickJS heap-cap hit both use it. The mapping
            // is unconditional — 71 is a resource-limit contract, not a
            // test-fault signal (the fault-flag gating was test-era).
            if status.code() == Some(71) {
                return Some(WorkerObservation::Failure(
                    FailureKind::ResourceLimit,
                    "memory_allocation_denied".to_string(),
                ));
            }
            if status.signal() == Some(libc::SIGXFSZ) {
                return Some(WorkerObservation::Failure(
                    FailureKind::ResourceLimit,
                    "file_size_limit_exceeded".to_string(),
                ));
            }
            let detail = if let Some(code) = status.code() {
                format!("exit_code_{code}")
            } else if let Some(signal) = status.signal() {
                format!("signal_{signal}")
            } else {
                "unknown_exit".to_string()
            };
            // Fold the drained ring tail into the detail so crash diagnostics
            // survive the worker drop and reach status()/quarantine records.
            let detail = append_stderr_tail(&detail, worker);
            // 73 (backend_reject) and 74 (no_drawable_content) are the
            // renderer contract's refusal codes; the candidate/active
            // handlers decide whether they strike (B4).
            let kind = match status.code() {
                Some(EXIT_BACKEND_REJECT | EXIT_NO_DRAWABLE_CONTENT) => FailureKind::Refused,
                _ => FailureKind::ProcessExit,
            };
            return Some(WorkerObservation::Failure(kind, detail));
        }
        Ok(None) => {}
        Err(error) => {
            drain_stderr(worker, STDERR_READ_BYTES_PER_TICK);
            return Some(WorkerObservation::Failure(
                FailureKind::ProcessExit,
                append_stderr_tail(&format!("wait_error:{error}"), worker),
            ));
        }
    }

    drain_stderr(worker, STDERR_READ_BYTES_PER_TICK);
    let now = Instant::now();
    if worker.reader.is_none() {
        match SharedFrameReader::open(&worker.frame_path) {
            Ok(reader) => worker.reader = Some(reader),
            Err(ProtocolError::Io(error)) if error.kind() == io::ErrorKind::NotFound => {}
            Err(_) => {}
        }
    }
    if let Some(reader) = &worker.reader {
        // Header-only read: the full snapshot copies the whole slot
        // (7-15 MB) and was being thrown away 25 times a second.
        match reader.peek() {
            Ok(header) if header.sequence > worker.sequence => {
                worker.sequence = header.sequence;
                worker.last_progress = now;
                return Some(WorkerObservation::Progress);
            }
            Ok(_) | Err(ProtocolError::Busy) => {}
            Err(error) if worker.sequence == 0 => {
                if now.duration_since(worker.started)
                    >= config.startup_timeout_for(worker.spec.kind)
                {
                    return Some(WorkerObservation::Failure(
                        FailureKind::StartupTimeout,
                        error.to_string(),
                    ));
                }
            }
            Err(error) => {
                return Some(WorkerObservation::Failure(
                    FailureKind::InvalidFrame,
                    error.to_string(),
                ));
            }
        }
    }
    if worker.sequence == 0
        && now.duration_since(worker.started) >= config.startup_timeout_for(worker.spec.kind)
    {
        return Some(WorkerObservation::Failure(
            FailureKind::StartupTimeout,
            "no_valid_frame".into(),
        ));
    }
    if worker.sequence > 0 && now.duration_since(worker.last_progress) >= config.frame_timeout {
        return Some(WorkerObservation::Failure(
            FailureKind::FrameTimeout,
            "frame_sequence_stalled".into(),
        ));
    }
    None
}

pub(crate) enum PipeWrite {
    Written,
    WouldBlock,
}

pub(crate) fn try_write_input(input: &ChildStdin, bytes: &[u8]) -> io::Result<PipeWrite> {
    if bytes.is_empty() || bytes.len() > MAX_INPUT_MESSAGE_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "renderer input message is outside its safety bound",
        ));
    }
    // Linux guarantees writes no larger than PIPE_BUF are atomic. Protocol
    // messages are capped far below that value, so a nonblocking write either
    // commits the complete message or reports backpressure.
    let written = unsafe {
        libc::write(
            input.as_raw_fd(),
            bytes.as_ptr().cast::<libc::c_void>(),
            bytes.len(),
        )
    };
    if written == bytes.len() as isize {
        return Ok(PipeWrite::Written);
    }
    if written < 0 {
        let error = io::Error::last_os_error();
        if error.kind() == io::ErrorKind::WouldBlock {
            return Ok(PipeWrite::WouldBlock);
        }
        return Err(error);
    }
    Err(io::Error::new(
        io::ErrorKind::WriteZero,
        "renderer input pipe accepted a partial atomic message",
    ))
}

/// Raise the ack acceptance ceiling without ever lowering it. Audio and
/// media wire sequences carry the display generation (a promotion counter
/// that routinely sits below the pointer sequence), so a plain assignment
/// would DECREASE the ceiling and reject in-flight pointer acks as protocol
/// errors. The pointer path increments the sequence per message; this helper
/// only ever lifts it.
fn raise_ack_ceiling(worker: &mut ActiveWorker, sequence: u64) {
    worker.input_sequence = worker.input_sequence.max(sequence);
}

fn drain_input_acks(worker: &mut ActiveWorker) {
    let mut total = 0_usize;
    while total < MAX_ACK_READ_BYTES_PER_TICK {
        let mut chunk = [0_u8; 512];
        let read = unsafe {
            libc::read(
                worker.input_ack.as_raw_fd(),
                chunk.as_mut_ptr().cast::<libc::c_void>(),
                chunk.len(),
            )
        };
        if read == 0 {
            break;
        }
        if read < 0 {
            let error = io::Error::last_os_error();
            if error.kind() != io::ErrorKind::WouldBlock {
                worker.input_protocol_errors = worker.input_protocol_errors.saturating_add(1);
            }
            break;
        }
        let read = read as usize;
        total += read;
        worker.input_ack_buffer.extend_from_slice(&chunk[..read]);
        while let Some(newline) = worker
            .input_ack_buffer
            .iter()
            .position(|byte| *byte == b'\n')
        {
            let line: Vec<u8> = worker.input_ack_buffer.drain(..=newline).collect();
            match decode_ack_line(&line) {
                // Last-wins acceptance: media/audio messages legitimately
                // repeat a sequence (the wire sequence is the display
                // generation), so strict monotonicity would reject valid
                // acks. The ceiling check still rejects stale echoes.
                Ok(ack) if ack.sequence <= worker.input_sequence => {
                    worker.input_ack_sequence = ack.sequence;
                }
                Ok(_) | Err(_) => {
                    worker.input_protocol_errors = worker.input_protocol_errors.saturating_add(1);
                }
            }
        }
        if worker.input_ack_buffer.len() > MAX_ACK_BUFFER_BYTES {
            worker.input_ack_buffer.clear();
            worker.input_protocol_errors = worker.input_protocol_errors.saturating_add(1);
        }
    }
}

/// Latest-wins queueing onto the active worker's control pipe: a newer
/// message replaces an unsent one instead of forming an unbounded queue.
fn queue_control_message(
    input: &ChildStdin,
    bytes: Vec<u8>,
    pending: &mut Option<Vec<u8>>,
    coalesced: &mut u64,
) -> Result<()> {
    if pending.take().is_some() {
        *coalesced = coalesced.saturating_add(1);
    }
    match try_write_input(input, &bytes)? {
        PipeWrite::Written => {}
        PipeWrite::WouldBlock => *pending = Some(bytes),
    }
    Ok(())
}

/// One bounded write attempt per tick for a previously backed-up control
/// message. `event` names the diagnostics stream for error logging.
fn flush_pending(
    input: &ChildStdin,
    pending: &mut Option<Vec<u8>>,
    protocol_errors: &mut u64,
    event: &str,
) {
    let Some(bytes) = pending.take() else {
        return;
    };
    match try_write_input(input, &bytes) {
        Ok(PipeWrite::Written) => {}
        Ok(PipeWrite::WouldBlock) => *pending = Some(bytes),
        Err(error) => {
            *protocol_errors = protocol_errors.saturating_add(1);
            eprintln!("event={event} detail={error}");
        }
    }
}

/// Per-kind environment allowlist. Every worker gets its own private HOME
/// (created per launch under the daemon runtime dir — web renderers hold a
/// profile lock in $HOME, so a shared HOME would make concurrent workers
/// contend during canary handoff) and a fixed PATH; Web additionally
/// inherits the daemon's XDG_RUNTIME_DIR for the future network/permission
/// grant lanes. Note that the path is a host path: /run is not bound inside
/// the bwrap root, so the directory does not exist inside the sandbox and
/// Chromium treats the variable as unset, falling back to its tmpfs
/// profile — a harmless no-op today, kept so the value rides along once
/// grants bind it in (M2c). It is deliberately not granted to the
/// test kind; video receives it only while the global audio-output
/// setting is enabled (libmpv needs the PipeWire socket to play the
/// video's own audio — without the variable a video worker is silent
/// no matter what mpv selects).
pub(crate) fn env_allowlist(
    kind: RendererKind,
    home: &Path,
    video_audio: bool,
) -> Vec<(String, String)> {
    let mut entries =
        env_allowlist_with_runtime(kind, home, video_audio, std::env::var_os("XDG_RUNTIME_DIR"));
    entries.extend(wayland_display_entry(
        kind,
        std::env::var_os("WAYLAND_DISPLAY"),
    ));
    entries
}

/// The web worker's CEF runs the Wayland ozone platform, and libwayland
/// falls back to `wayland-0` when WAYLAND_DISPLAY is unset. The session's
/// compositor socket is not always that name (KWin took `wayland-1` on the
/// maintainer's session), and then every web worker exits 73 at browser
/// init. Forward the daemon's own value to the web kind only: no other
/// worker connects to the compositor.
fn wayland_display_entry(
    kind: RendererKind,
    wayland_display: Option<OsString>,
) -> Option<(String, String)> {
    if kind != RendererKind::Web {
        return None;
    }
    let value = wayland_display?;
    if value.is_empty() {
        return None;
    }
    Some((
        "WAYLAND_DISPLAY".to_string(),
        value.to_string_lossy().into_owned(),
    ))
}

/// Every renderer HOME is a daemon-created 0700 directory. Remove it after
/// reaping the child so scene VideoLayer staging is cleaned even when the
/// worker exits through process::exit before Rust destructors can run.
///
/// Reused by `inspect::run_inspection` for the inspector's own per-launch
/// HOME dir — same daemon-created-0700-dir, same must-remove-on-every-exit
/// contract.
pub(crate) fn cleanup_renderer_home(home: &Path) {
    match fs::symlink_metadata(home) {
        Ok(meta) if meta.is_dir() && !meta.file_type().is_symlink() => {
            if let Err(error) = fs::remove_dir_all(home) {
                eprintln!(
                    "event=renderer.home_cleanup_error path={} detail={error}",
                    home.display()
                );
            }
        }
        Ok(_) => eprintln!(
            "event=renderer.home_cleanup_refused path={} detail=not-plain-directory",
            home.display()
        ),
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => eprintln!(
            "event=renderer.home_cleanup_error path={} detail={error}",
            home.display()
        ),
    }
}

fn env_allowlist_with_runtime(
    kind: RendererKind,
    home: &Path,
    video_audio: bool,
    runtime_dir: Option<OsString>,
) -> Vec<(String, String)> {
    let mut entries = vec![
        ("HOME".to_string(), home.to_string_lossy().into_owned()),
        ("PATH".to_string(), "/usr/bin:/usr/sbin:/bin".to_string()),
    ];
    // OWE backend: web (Chromium/CEF) and scene (the engine's PipeWire
    // audio output and audio-response capture) both need the session
    // runtime dir; the test kind deliberately does not get it. Video gets
    // it only while the global audio-output setting is enabled — least
    // privilege: a muted video worker has no reason to see the session
    // runtime dir at all.
    let grants_runtime = matches!(kind, RendererKind::Web | RendererKind::Scene)
        || (kind == RendererKind::Video && video_audio);
    if grants_runtime && let Some(runtime) = runtime_dir {
        entries.push((
            "XDG_RUNTIME_DIR".to_string(),
            runtime.to_string_lossy().into_owned(),
        ));
    }
    // libmpv's hwdec probe enumerates every Vulkan ICD; the loader then
    // initialises lavapipe (libLLVM, ~26 MB RSS plus a thread pool) in a
    // worker that only ever wants the GPU's driver. Mask the software ICD.
    if kind == RendererKind::Video {
        entries.push(("VK_LOADER_DRIVERS_DISABLE".to_string(), "*lvp*".to_string()));
    }
    entries
}

/// Bounded ring of worker stderr diagnostics, newest last. Oldest lines are
/// evicted (their bytes counted as dropped) whenever the 64-line or 16 KiB
/// budget binds; a single unterminated line that passes the byte budget is
/// dropped whole. Contents are advisory only and never parsed as commands.
/// Note `tail_bytes` counts post-newline-strip, lossy-conversion bytes, so it
/// is a diagnostics counter, not a wire-accurate mirror of the pipe: the
/// memory bound it enforces is unaffected by that accounting.
#[derive(Debug, Default)]
struct StderrRing {
    tail: Vec<String>,
    tail_bytes: usize,
    dropped_bytes: u64,
    pending: Vec<u8>,
}

impl StderrRing {
    fn push_bytes(&mut self, bytes: &[u8]) {
        self.pending.extend_from_slice(bytes);
        while let Some(newline) = self.pending.iter().position(|byte| *byte == b'\n') {
            let line: Vec<u8> = self.pending.drain(..=newline).collect();
            self.push_line(line);
        }
        self.enforce_budget();
    }

    fn push_line(&mut self, mut line: Vec<u8>) {
        line.pop(); // strip the trailing newline; the entry keeps its bytes
        let text = String::from_utf8_lossy(&line).into_owned();
        self.tail_bytes += text.len();
        self.tail.push(text);
        self.enforce_budget();
    }

    fn enforce_budget(&mut self) {
        while self.tail.len() > STDERR_RING_LINES
            || self.tail_bytes.saturating_add(self.pending.len()) > STDERR_RING_BYTES
        {
            if self.tail.is_empty() {
                // The unterminated line alone exceeds the whole budget.
                self.dropped_bytes = self.dropped_bytes.saturating_add(self.pending.len() as u64);
                self.pending.clear();
                break;
            }
            let evicted = self.tail.remove(0);
            self.tail_bytes -= evicted.len();
            self.dropped_bytes = self.dropped_bytes.saturating_add(evicted.len() as u64);
        }
    }
}

/// Fold the drained stderr ring tail into a failure detail: bounded to the
/// last 8 lines and the shared 256-char detail budget, newest line last.
/// Called on the exit path, where the ring would otherwise die with the
/// dropped ActiveWorker before status() could ever surface it.
fn append_stderr_tail(detail: &str, worker: &ActiveWorker) -> String {
    if worker.stderr_ring.tail.is_empty() {
        return detail.to_string();
    }
    let tail: Vec<&str> = worker
        .stderr_ring
        .tail
        .iter()
        .rev()
        .take(8)
        .rev()
        .map(String::as_str)
        .collect();
    format!("{detail} stderr=[{}]", truncate_detail(&tail.join(" | ")))
}

/// Nonblocking drain of worker stderr into the bounded ring. `budget` limits
/// bytes consumed per tick; `usize::MAX` drains everything once after exit.
fn drain_stderr(worker: &mut ActiveWorker, budget: usize) {
    let mut total = 0_usize;
    while total < budget {
        let mut chunk = [0_u8; 512];
        let read = unsafe {
            libc::read(
                worker.stderr.as_raw_fd(),
                chunk.as_mut_ptr().cast::<libc::c_void>(),
                chunk.len(),
            )
        };
        if read == 0 {
            break;
        }
        if read < 0 {
            if io::Error::last_os_error().kind() != io::ErrorKind::WouldBlock {
                // Best-effort diagnostics; a failed pipe only stops the tail.
                eprintln!("event=renderer.stderr_read_error");
            }
            break;
        }
        let read = read as usize;
        total += read;
        worker.stderr_ring.push_bytes(&chunk[..read]);
    }
}

pub(crate) fn set_nonblocking(descriptor: libc::c_int) -> io::Result<()> {
    let flags = unsafe { libc::fcntl(descriptor, libc::F_GETFL) };
    if flags < 0 {
        return Err(io::Error::last_os_error());
    }
    if unsafe { libc::fcntl(descriptor, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Identity of the build whose failures the persisted records describe:
/// the daemon's own version and executable (size + mtime) plus every
/// configured renderer binary's size + mtime, in kind order. Package
/// upgrades rewrite these files (new mtime, usually new size); the cargo
/// version alone is not enough because alpha package releases bump
/// `pkgrel` without it. Missing binaries are recorded as such so a later
/// install changes the identity too. Pure metadata — no hashing of
/// multi-megabyte binaries on every start.
pub(crate) fn build_identity(config: &SupervisorConfig) -> String {
    fn stamp(path: &Path) -> String {
        match fs::metadata(path) {
            Ok(metadata) => {
                let mtime = metadata
                    .modified()
                    .ok()
                    .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
                    .map_or(0, |duration| duration.as_secs());
                format!("{}:{}", metadata.len(), mtime)
            }
            Err(_) => "missing".to_string(),
        }
    }
    let mut parts = vec![format!(
        "daemon={}:{}",
        env!("CARGO_PKG_VERSION"),
        std::env::current_exe()
            .map(|exe| stamp(&exe))
            .unwrap_or_else(|_| "unknown".to_string())
    )];
    for (kind, path) in &config.renderer_paths {
        parts.push(format!("{}={}", kind.as_str(), stamp(path)));
    }
    parts.join(";")
}

pub(crate) fn apply_resource_limits(limits: RendererResourceLimits) -> io::Result<()> {
    let mib = 1024_u64 * 1024;
    set_resource_limit(libc::RLIMIT_AS, limits.address_space_mib * mib)?;
    set_resource_limit(libc::RLIMIT_FSIZE, limits.file_size_mib * mib)?;
    set_resource_limit(libc::RLIMIT_NOFILE, limits.open_files)?;
    set_resource_limit(libc::RLIMIT_NPROC, limits.processes)?;
    set_resource_limit(libc::RLIMIT_CORE, limits.core_dump_bytes)?;
    Ok(())
}

fn set_resource_limit(resource: libc::__rlimit_resource_t, value: u64) -> io::Result<()> {
    let value = libc::rlim_t::try_from(value)
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "resource limit overflow"))?;
    let limit = libc::rlimit {
        rlim_cur: value,
        rlim_max: value,
    };
    // SAFETY: `limit` is a valid immutable rlimit structure and `resource` is
    // one of the constants selected by `apply_resource_limits`.
    if unsafe { libc::setrlimit(resource, &limit) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn terminate_and_reap(child: &mut Child, grace: Duration) -> bool {
    if child.try_wait().ok().flatten().is_some() {
        return false;
    }
    let pid = child.id();
    signal_process_group(pid, libc::SIGTERM);
    let deadline = Instant::now() + grace;
    while Instant::now() < deadline {
        if child.try_wait().ok().flatten().is_some() {
            return false;
        }
        thread::sleep(Duration::from_millis(10));
    }
    signal_process_group(pid, libc::SIGKILL);
    let _ = child.kill();
    let _ = child.wait();
    true
}

pub(crate) fn signal_process_group(pid: u32, signal: libc::c_int) {
    if let Ok(pid) = i32::try_from(pid) {
        // SAFETY: the child is placed in a process group whose id equals its
        // pid before exec. A negative pid restricts delivery to that group.
        unsafe {
            libc::kill(-pid, signal);
        }
    }
}

fn encode_ppm(snapshot: &FrameSnapshot) -> Result<Vec<u8>> {
    let expected = snapshot.spec.pixel_bytes();
    if snapshot.pixels.len() != expected {
        bail!("snapshot pixel length changed during fallback encoding");
    }
    let header = format!(
        "P6\n{} {}\n255\n",
        snapshot.spec.width, snapshot.spec.height
    );
    let rgb_bytes = expected
        .checked_div(4)
        .and_then(|pixels| pixels.checked_mul(3))
        .context("fallback image size overflow")?;
    let mut output = Vec::with_capacity(header.len() + rgb_bytes);
    output.extend_from_slice(header.as_bytes());
    for pixel in snapshot.pixels.chunks_exact(4) {
        output.extend_from_slice(&[pixel[2], pixel[1], pixel[0]]);
    }
    Ok(output)
}

pub(crate) fn validate_identity_part(name: &str, value: &str) -> Result<()> {
    if value.is_empty()
        || value.len() > 128
        || !value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-'))
    {
        bail!("{name} must be 1..=128 ASCII letters, digits, '.', '_', or '-'");
    }
    Ok(())
}

fn truncate_detail(detail: &str) -> String {
    detail.chars().take(256).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::{Command, Stdio};

    use kwe_input_protocol::{InputAck, encode_ack_line};

    fn temporary_directory(label: &str) -> PathBuf {
        std::env::temp_dir().join(format!(
            "kwe-supervisor-{label}-{}-{}",
            std::process::id(),
            unix_nanos()
        ))
    }

    #[test]
    fn validates_bounded_identity_and_render_settings() {
        let valid = StartSpec {
            wallpaper_id: "431960-123".into(),
            content_hash: "abc123".into(),
            width: 1920,
            height: 1080,
            fps: 60,
            kind: RendererKind::Test,
            content: None,
            test_fault: None,
            stderr_lines: None,
            scaling: ScalingMode::Aspect,
            capability_limitations: Vec::new(),
        };
        assert!(valid.validate(None).is_ok());
        let mut invalid = valid.clone();
        invalid.wallpaper_id = "../escape".into();
        assert!(invalid.validate(None).is_err());
        invalid = valid.clone();
        invalid.fps = 0;
        assert!(invalid.validate(None).is_err());
        invalid = valid.clone();
        invalid.width = 8192;
        invalid.height = 8192;
        assert!(invalid.validate(None).is_err());
        let mut invalid_scene = StartSpec {
            wallpaper_id: "431960-123".into(),
            content_hash: "abc123".into(),
            width: 1920,
            height: 1080,
            fps: 60,
            kind: RendererKind::Scene,
            content: Some(ContentSpec::Scene {
                path: std::env::temp_dir().join("kwe-missing-scene.json"),
            }),
            test_fault: None,
            stderr_lines: None,
            scaling: ScalingMode::Aspect,
            capability_limitations: Vec::new(),
        };
        assert!(invalid_scene.validate(None).is_err());
        invalid_scene.kind = RendererKind::Test;
        invalid_scene.content = None;
        assert!(invalid_scene.validate(None).is_ok());
    }

    #[test]
    fn rejects_mismatched_kind_content_and_dev_only_stderr_lines() {
        let base = StartSpec {
            wallpaper_id: "431960-123".into(),
            content_hash: "abc123".into(),
            width: 960,
            height: 540,
            fps: 30,
            kind: RendererKind::Test,
            content: None,
            test_fault: None,
            stderr_lines: None,
            scaling: ScalingMode::Aspect,
            capability_limitations: Vec::new(),
        };
        // Test takes no content.
        let mut mismatched = base.clone();
        mismatched.content = Some(ContentSpec::Video {
            path: std::env::temp_dir().join("kwe-any.mp4"),
        });
        assert!(mismatched.validate(None).is_err());
        // Video requires video content.
        mismatched.kind = RendererKind::Video;
        assert!(mismatched.validate(None).is_err());
        // Missing video file fails the static video preflight.
        let missing_video = StartSpec {
            kind: RendererKind::Video,
            content: Some(ContentSpec::Video {
                path: std::env::temp_dir().join("kwe-missing-video.mp4"),
            }),
            ..base.clone()
        };
        assert!(missing_video.validate(None).is_err());
        // A symlinked video path is rejected before it could resolve.
        let root = temporary_directory("video-symlink");
        fs::create_dir_all(&root).unwrap();
        fs::write(root.join("real.mp4"), b"not a real video").unwrap();
        std::os::unix::fs::symlink(root.join("real.mp4"), root.join("link.mp4")).unwrap();
        let symlink_video = StartSpec {
            kind: RendererKind::Video,
            content: Some(ContentSpec::Video {
                path: root.join("link.mp4"),
            }),
            ..base.clone()
        };
        assert!(symlink_video.validate(None).is_err());
        // A disallowed extension is rejected at validation with the
        // preflight reason surfaced in the error.
        let bad_extension = root.join("garbage.bin");
        fs::write(&bad_extension, b"not a real video").unwrap();
        let bad_ext_video = StartSpec {
            kind: RendererKind::Video,
            content: Some(ContentSpec::Video {
                path: bad_extension,
            }),
            ..base.clone()
        };
        let error = format!("{}", bad_ext_video.validate(None).unwrap_err());
        assert!(
            error.contains("video preflight rejected")
                && error.contains("unsupported video extension"),
            "unexpected error: {error}"
        );
        fs::remove_dir_all(root).unwrap();
        // stderr_lines is a test-renderer dev helper.
        let mut dev_only = base.clone();
        dev_only.stderr_lines = Some(10);
        assert!(dev_only.validate(None).is_ok());
        dev_only.kind = RendererKind::Scene;
        assert!(dev_only.validate(None).is_err());
        dev_only.kind = RendererKind::Test;
        dev_only.stderr_lines = Some(0);
        assert!(dev_only.validate(None).is_err());
    }

    #[test]
    fn validates_renderer_resource_policy() {
        let valid = RendererResourceLimits {
            address_space_mib: 4096,
            file_size_mib: 160,
            open_files: 256,
            processes: 1024,
            core_dump_bytes: 0,
        };
        assert!(valid.validate().is_ok());
        assert!(
            RendererResourceLimits {
                address_space_mib: 128,
                ..valid
            }
            .validate()
            .is_err()
        );
        // The web kind's 128 GiB default and the 256 GiB bound top must pass
        // validation; the old 64 GiB cap would reject the web default.
        assert!(
            RendererResourceLimits {
                address_space_mib: 131_072,
                ..valid
            }
            .validate()
            .is_ok()
        );
        assert!(
            RendererResourceLimits {
                address_space_mib: 262_144,
                ..valid
            }
            .validate()
            .is_ok()
        );
        assert!(
            RendererResourceLimits {
                address_space_mib: 262_145,
                ..valid
            }
            .validate()
            .is_err()
        );
        assert!(
            RendererResourceLimits {
                core_dump_bytes: 1,
                ..valid
            }
            .validate()
            .is_err()
        );
    }

    #[test]
    fn persists_bounded_quarantine_state() {
        let directory = temporary_directory("state");
        let (store, mut state) = StateStore::open(directory.clone()).unwrap();
        state.records.insert(
            "wallpaper:hash".into(),
            FailureRecord {
                wallpaper_id: "wallpaper".into(),
                content_hash: "hash".into(),
                failures: 3,
                quarantined: true,
                last_failure: FailureKind::FrameTimeout,
                last_detail: "frame_sequence_stalled".into(),
                updated_unix_seconds: 1,
            },
        );
        store.save(&state).unwrap();
        let loaded = store.load().unwrap();
        assert!(loaded.records["wallpaper:hash"].quarantined);
        assert_eq!(loaded.records["wallpaper:hash"].failures, 3);
        fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn encodes_bgra_snapshot_as_portable_rgb_fallback() {
        let snapshot = FrameSnapshot {
            spec: FrameSpec::new(2, 1).unwrap(),
            sequence: 7,
            producer_state: kwe_frame_protocol::ProducerState::Running,
            pixels: vec![10, 20, 30, 255, 40, 50, 60, 255],
        };
        let ppm = encode_ppm(&snapshot).unwrap();
        assert!(ppm.starts_with(b"P6\n2 1\n255\n"));
        assert!(ppm.ends_with(&[30, 20, 10, 60, 50, 40]));
    }

    #[test]
    fn alternates_bounded_last_good_slots() {
        let directory = temporary_directory("fallback-slots");
        let (store, _) = StateStore::open(directory.clone()).unwrap();
        let snapshot = FrameSnapshot {
            spec: FrameSpec::new(1, 1).unwrap(),
            sequence: 1,
            producer_state: kwe_frame_protocol::ProducerState::Running,
            pixels: vec![1, 2, 3, 255],
        };
        let first = store.save_last_good(&snapshot, None).unwrap();
        let second = store
            .save_last_good(&snapshot, first.file_name().and_then(|name| name.to_str()))
            .unwrap();
        assert_eq!(first.file_name().unwrap(), "last-good-a.ppm");
        assert_eq!(second.file_name().unwrap(), "last-good-b.ppm");
        assert_eq!(fs::read_dir(&directory).unwrap().count(), 2);
        fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn refuses_symlinked_state_directory() {
        use std::os::unix::fs::symlink;

        let root = temporary_directory("symlink");
        let real = root.join("real");
        let link = root.join("link");
        fs::create_dir_all(&real).unwrap();
        symlink(&real, &link).unwrap();
        assert!(ensure_private_dir(&link).is_err());
        fs::remove_dir_all(root).unwrap();
    }

    fn validated_config(root: &Path) -> SupervisorConfig {
        let limits = RendererResourceLimits {
            address_space_mib: 4096,
            file_size_mib: 160,
            open_files: 256,
            processes: 1024,
            core_dump_bytes: 0,
        };
        SupervisorConfig {
            renderer_paths: BTreeMap::from([(
                RendererKind::Test,
                std::env::current_exe().unwrap(),
            )]),
            runtime_dir: root.join("runtime"),
            state_dir: root.join("state"),
            startup_timeout_ms_by_kind: BTreeMap::from([
                (RendererKind::Test, 3000),
                (RendererKind::Video, 6000),
                (RendererKind::Web, 10_000),
                (RendererKind::Scene, 3000),
            ]),
            frame_timeout: Duration::from_secs(2),
            stop_grace: Duration::from_millis(500),
            restart_delay: Duration::from_millis(250),
            canary_duration: Duration::from_secs(1),
            handoff_timeout: Duration::from_secs(5),
            max_failures: 3,
            web_heartbeat_ms: 5000,
            web_heartbeat_max_failures: 3,
            resource_limits_by_kind: BTreeMap::from([
                (RendererKind::Test, limits),
                (RendererKind::Video, limits),
                (
                    RendererKind::Web,
                    RendererResourceLimits {
                        address_space_mib: 16_384,
                        open_files: 1024,
                        ..limits
                    },
                ),
                (RendererKind::Scene, limits),
            ]),
            scene_assets_dir: None,
            shader_helper_path: None,
            occlusion_worker: None,
            display_power_worker: None,
            capture_worker: None,
            led_worker: None,
            led_audio_demand: Default::default(),
        }
        .validate()
        .unwrap()
    }

    #[test]
    fn env_allowlist_keeps_home_and_path_and_grants_runtime_to_web_and_scene() {
        let home = Path::new("/run/kwe/home-7");
        let expected_base = vec![
            ("HOME".to_string(), home.to_string_lossy().into_owned()),
            ("PATH".to_string(), "/usr/bin:/usr/sbin:/bin".to_string()),
        ];
        // Test never inherits the runtime dir; video only while the global
        // audio-output setting is enabled (libmpv needs the PipeWire socket).
        for video_audio in [false, true] {
            assert_eq!(
                env_allowlist_with_runtime(
                    RendererKind::Test,
                    home,
                    video_audio,
                    Some("/run/user/1000".into())
                ),
                expected_base,
                "the test kind must never inherit XDG_RUNTIME_DIR"
            );
        }
        let video_muted = env_allowlist_with_runtime(
            RendererKind::Video,
            home,
            false,
            Some("/run/user/1000".into()),
        );
        assert!(
            !video_muted
                .iter()
                .any(|(name, _)| name == "XDG_RUNTIME_DIR"),
            "a muted video worker must not inherit XDG_RUNTIME_DIR"
        );
        assert!(
            video_muted.contains(&("VK_LOADER_DRIVERS_DISABLE".to_string(), "*lvp*".to_string())),
            "video workers mask the lavapipe ICD"
        );
        assert!(video_muted.starts_with(&expected_base));
        let video_loud = env_allowlist_with_runtime(
            RendererKind::Video,
            home,
            true,
            Some("/run/user/1000".into()),
        );
        assert!(
            video_loud.contains(&("XDG_RUNTIME_DIR".to_string(), "/run/user/1000".to_string())),
            "a loud video worker inherits the runtime dir for PipeWire"
        );
        for kind in [RendererKind::Web, RendererKind::Scene] {
            assert_eq!(
                env_allowlist_with_runtime(kind, home, false, None),
                expected_base
            );
            let granted =
                env_allowlist_with_runtime(kind, home, false, Some("/run/user/1000".into()));
            assert_eq!(
                granted.len(),
                3,
                "kind {} inherits the runtime dir",
                kind.as_str()
            );
            assert!(
                granted.contains(&("XDG_RUNTIME_DIR".to_string(), "/run/user/1000".to_string()))
            );
        }
    }

    #[test]
    fn wayland_display_is_forwarded_to_the_web_kind_only() {
        let forwarded = wayland_display_entry(RendererKind::Web, Some("wayland-1".into()));
        assert_eq!(
            forwarded,
            Some(("WAYLAND_DISPLAY".to_string(), "wayland-1".to_string()))
        );
        // Unset or empty in the daemon: nothing to forward, libwayland's
        // own default applies.
        assert_eq!(wayland_display_entry(RendererKind::Web, None), None);
        assert_eq!(
            wayland_display_entry(RendererKind::Web, Some("".into())),
            None
        );
        for kind in [RendererKind::Scene, RendererKind::Video, RendererKind::Test] {
            assert_eq!(
                wayland_display_entry(kind, Some("wayland-1".into())),
                None,
                "kind {} must not see the compositor socket name",
                kind.as_str()
            );
        }
    }

    #[test]
    fn spawn_creates_a_private_home_per_launch_and_surfaces_exit_stderr_in_failure() {
        use std::os::unix::fs::PermissionsExt;

        let root = temporary_directory("stderr-exit");
        fs::create_dir_all(&root).unwrap();
        // A renderer that writes diagnostics and dies: the failure detail
        // must carry the stderr lines that were drained at exit.
        let script = root.join("stderr-renderer");
        fs::write(
            &script,
            "#!/bin/sh\necho diagnostic-line-1 >&2\necho diagnostic-line-2 >&2\nexit 3\n",
        )
        .unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
        let mut config = validated_config(&root);
        config.renderer_paths = BTreeMap::from([(RendererKind::Test, script.clone())]);
        let config = config.validate().unwrap();
        let (store, state) = StateStore::open(root.join("state")).unwrap();
        let mut runtime = SupervisorRuntime::new(
            config,
            store,
            state,
            GrantStore::open(&root.join("state")).unwrap(),
            SettingsStore::open(&root.join("state")).unwrap(),
        );
        let spec = StartSpec {
            wallpaper_id: "431960-123".into(),
            content_hash: "abc123".into(),
            width: 160,
            height: 90,
            fps: 30,
            kind: RendererKind::Test,
            content: None,
            test_fault: None,
            stderr_lines: None,
            scaling: ScalingMode::Aspect,
            capability_limitations: Vec::new(),
        };
        let mut worker = runtime.spawn_worker(spec).unwrap();
        // Each launch gets its own 0700 HOME under the daemon runtime dir.
        let home = root.join("runtime").join("home-1");
        let mode = fs::metadata(&home).unwrap().permissions().mode() & 0o777;
        assert_eq!(
            mode,
            0o700,
            "renderer home must be private: {}",
            home.display()
        );
        let mut observation = None;
        for _ in 0..200 {
            if let Some(found) = inspect_worker(&mut worker, &runtime.config) {
                observation = Some(found);
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        let (kind, detail) = match observation {
            Some(WorkerObservation::Failure(kind, detail)) => (kind, detail),
            _ => panic!("expected an exit failure observation"),
        };
        assert_eq!(kind, FailureKind::ProcessExit);
        assert!(
            detail.contains("exit_code_3"),
            "unexpected detail: {detail}"
        );
        assert!(
            detail.contains("diagnostic-line-1") && detail.contains("diagnostic-line-2"),
            "exit stderr must be folded into the failure detail: {detail}"
        );
        fs::remove_dir_all(root).unwrap();
    }

    /// SR-3b: `--shader-helper <path>` is passed for `RendererKind::Scene`
    /// only — a Video-kind spawn (or any other kind) never gets it, even
    /// with `shader_helper_path` configured. Proven by spawning a REAL
    /// (fake) renderer that dumps its own argv to a file, the same
    /// technique the other `spawn_worker` tests in this module use for
    /// exit/stderr behavior.
    #[test]
    fn shader_helper_flag_is_passed_for_scene_kind_only() {
        use std::os::unix::fs::PermissionsExt;

        // Each kind gets its own isolated root/runtime -- spawning two
        // kinds against the same runtime would engage canary/handoff
        // machinery unrelated to this test's own question (which argv a
        // fresh spawn gets), so this stays a single spawn per runtime,
        // matching every other `spawn_worker` test in this module.
        fn run_one(root: &Path, kind: RendererKind, shader_helper_path: Option<PathBuf>) -> String {
            fs::create_dir_all(root).unwrap();
            let argv_dump = root.join("argv.txt");
            let script = root.join("argv-dump-renderer");
            fs::write(
                &script,
                format!("#!/bin/sh\necho \"$@\" > {}\nexit 3\n", argv_dump.display()),
            )
            .unwrap();
            fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();

            let mut config = validated_config(root);
            config.renderer_paths = BTreeMap::from([(kind, script)]);
            config.shader_helper_path = shader_helper_path;
            let config = config.validate().unwrap();
            let (store, state) = StateStore::open(root.join("state")).unwrap();
            let mut runtime = SupervisorRuntime::new(
                config,
                store,
                state,
                GrantStore::open(&root.join("state")).unwrap(),
                SettingsStore::open(&root.join("state")).unwrap(),
            );
            let spec = StartSpec {
                wallpaper_id: "431960-123".into(),
                content_hash: "abc123".into(),
                width: 160,
                height: 90,
                fps: 30,
                kind,
                content: None,
                test_fault: None,
                stderr_lines: None,
                scaling: ScalingMode::Aspect,
                capability_limitations: Vec::new(),
            };
            let _worker = runtime.spawn_worker(spec).unwrap();
            for _ in 0..200 {
                if let Ok(contents) = fs::read_to_string(&argv_dump) {
                    return contents;
                }
                thread::sleep(Duration::from_millis(10));
            }
            panic!("timed out waiting for {} to appear", argv_dump.display());
        }

        let scene_root = temporary_directory("shader-helper-flag-scene");
        let helper_path = scene_root.join("kwe-shader-compiler");
        fs::create_dir_all(&scene_root).unwrap();
        fs::write(&helper_path, b"x").unwrap();
        let scene_argv = run_one(&scene_root, RendererKind::Scene, Some(helper_path.clone()));
        assert!(
            scene_argv.contains(&format!("--shader-helper {}", helper_path.display())),
            "scene kind must get --shader-helper: {scene_argv}"
        );
        fs::remove_dir_all(&scene_root).unwrap();

        let video_root = temporary_directory("shader-helper-flag-video");
        let video_argv = run_one(&video_root, RendererKind::Video, Some(helper_path));
        assert!(
            !video_argv.contains("--shader-helper"),
            "video kind must never get --shader-helper even when configured: {video_argv}"
        );
        fs::remove_dir_all(&video_root).unwrap();
    }

    #[test]
    fn identity_is_kind_qualified_and_migrates_legacy_records() {
        let root = temporary_directory("identity");
        fs::create_dir_all(&root).unwrap();
        let (store, state) = StateStore::open(root.join("state")).unwrap();
        let mut runtime = SupervisorRuntime::new(
            validated_config(&root),
            store,
            state,
            GrantStore::open(&root.join("state")).unwrap(),
            SettingsStore::open(&root.join("state")).unwrap(),
        );
        let base = StartSpec {
            wallpaper_id: "431960-123".into(),
            content_hash: "abc123".into(),
            width: 960,
            height: 540,
            fps: 30,
            kind: RendererKind::Test,
            content: None,
            test_fault: None,
            stderr_lines: None,
            scaling: ScalingMode::Aspect,
            capability_limitations: Vec::new(),
        };
        let video = StartSpec {
            kind: RendererKind::Video,
            content: Some(ContentSpec::Video {
                path: std::env::temp_dir().join("kwe-any.mp4"),
            }),
            ..base.clone()
        };
        assert_eq!(base.identity(), "431960-123:abc123:test");
        assert_eq!(video.identity(), "431960-123:abc123:video");
        assert_eq!(base.legacy_identity(), "431960-123:abc123");
        assert_ne!(base.identity(), video.identity());
        // A pre-M1a id:hash record (as persisted in old supervisor-v1.json
        // files) migrates onto the kind-qualified key, carrying its history.
        runtime.persisted.records.insert(
            base.legacy_identity(),
            FailureRecord {
                wallpaper_id: "431960-123".into(),
                content_hash: "abc123".into(),
                failures: 2,
                quarantined: false,
                last_failure: FailureKind::ProcessExit,
                last_detail: "legacy".into(),
                updated_unix_seconds: 1,
            },
        );
        let quarantined = runtime.record_failure(FailureKind::ProcessExit, "boom", &base);
        assert!(quarantined, "inherited failures must still quarantine");
        assert_eq!(runtime.persisted.records.len(), 1);
        let record = runtime
            .persisted
            .records
            .get(&base.identity())
            .expect("record must live under the kind-qualified key");
        assert_eq!(record.failures, 3);
        assert!(
            !runtime
                .persisted
                .records
                .contains_key(&base.legacy_identity())
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn into_validated_canonicalizes_the_video_content_path() {
        let root = temporary_directory("video-canonical");
        fs::create_dir_all(&root).unwrap();
        let real = root.join("real.mp4");
        fs::write(&real, b"not a real video").unwrap();
        let spec = StartSpec {
            wallpaper_id: "431960-123".into(),
            content_hash: "abc123".into(),
            width: 960,
            height: 540,
            fps: 30,
            kind: RendererKind::Video,
            content: Some(ContentSpec::Video { path: real.clone() }),
            test_fault: None,
            stderr_lines: None,
            scaling: ScalingMode::Aspect,
            capability_limitations: Vec::new(),
        };
        let validated = spec.into_validated(None).unwrap();
        let path = match validated.content.expect("video content kept") {
            ContentSpec::Video { path } => path,
            _ => panic!("expected video content"),
        };
        assert_eq!(path, fs::canonicalize(&real).unwrap());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn stderr_ring_evicts_oldest_lines_and_counts_dropped_bytes() {
        let mut ring = StderrRing::default();
        for index in 0..80 {
            ring.push_bytes(format!("line-{index}\n").as_bytes());
        }
        assert_eq!(ring.tail.len(), STDERR_RING_LINES);
        assert_eq!(ring.tail.first().unwrap(), "line-16");
        assert_eq!(ring.tail.last().unwrap(), "line-79");
        // Evicted lines 0..10 are 6 bytes, lines 10..16 are 7 bytes.
        assert_eq!(ring.dropped_bytes, 10 * 6 + 6 * 7);
    }

    #[test]
    fn stderr_ring_binds_on_bytes_before_lines() {
        let mut ring = StderrRing::default();
        for _ in 0..8 {
            ring.push_bytes(&vec![b'a'; 3000]);
            ring.push_bytes(b"\n");
        }
        // 6 * 3000 would exceed 16 KiB, so the oldest line is evicted each
        // time until 5 lines (15000 bytes) remain.
        assert_eq!(ring.tail.len(), 5);
        assert_eq!(ring.dropped_bytes, 3 * 3000);
    }

    #[test]
    fn stderr_ring_joins_lines_split_across_reads() {
        let mut ring = StderrRing::default();
        ring.push_bytes(b"first-half");
        assert!(ring.tail.is_empty());
        ring.push_bytes(b"-joined\nsecond\n");
        assert_eq!(ring.tail, vec!["first-half-joined", "second"]);
        assert_eq!(ring.dropped_bytes, 0);
    }

    #[test]
    fn stderr_ring_drops_an_unterminated_line_that_passes_the_budget() {
        let mut ring = StderrRing::default();
        ring.push_bytes(&vec![b'x'; 10 * 1024]);
        assert_eq!(ring.pending.len(), 10 * 1024);
        ring.push_bytes(&vec![b'y'; 10 * 1024]);
        assert!(ring.tail.is_empty());
        assert!(ring.pending.is_empty());
        assert_eq!(ring.dropped_bytes, 20 * 1024);
        ring.push_bytes(b"tail\n");
        assert_eq!(ring.tail, vec!["tail"]);
    }

    #[test]
    fn spawn_resolves_the_kind_specific_binary_and_fails_closed_when_missing() {
        let root = temporary_directory("kinds");
        fs::create_dir_all(&root).unwrap();
        let test_bin = root.join("test-renderer");
        let video_bin = root.join("video-renderer");
        fs::write(&test_bin, b"x").unwrap();
        fs::write(&video_bin, b"x").unwrap();
        let mut config = validated_config(&root);
        config.renderer_paths = BTreeMap::from([
            (RendererKind::Test, test_bin.clone()),
            (RendererKind::Video, video_bin.clone()),
        ]);
        let config = config.validate().unwrap();
        assert_eq!(
            config.renderer_path_for(RendererKind::Test).unwrap(),
            fs::canonicalize(&test_bin).unwrap()
        );
        assert_eq!(
            config.renderer_path_for(RendererKind::Video).unwrap(),
            fs::canonicalize(&video_bin).unwrap()
        );
        let error = config.renderer_path_for(RendererKind::Web).unwrap_err();
        assert!(
            format!("{error}").contains("no renderer binary configured for kind web"),
            "unexpected error: {error}"
        );
        let (store, state) = StateStore::open(root.join("state")).unwrap();
        let mut runtime = SupervisorRuntime::new(
            config,
            store,
            state,
            GrantStore::open(&root.join("state")).unwrap(),
            SettingsStore::open(&root.join("state")).unwrap(),
        );
        let spec = StartSpec {
            wallpaper_id: "431960-123".into(),
            content_hash: "abc123".into(),
            width: 960,
            height: 540,
            fps: 30,
            kind: RendererKind::Web,
            content: Some(ContentSpec::Web { root: root.clone() }),
            test_fault: None,
            stderr_lines: None,
            scaling: ScalingMode::Aspect,
            capability_limitations: Vec::new(),
        };
        let error = runtime
            .spawn_worker(spec)
            .err()
            .expect("spawning a web worker without a configured binary must fail");
        assert!(
            format!("{error}").contains("no renderer binary configured for kind web"),
            "unexpected error: {error}"
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn queued_audio_commands_coalesce_and_only_the_latest_reaches_the_worker() {
        use std::os::fd::OwnedFd;
        use std::os::unix::io::FromRawFd;

        let mut fds = [0_i32; 2];
        // SAFETY: fds is a valid writable pair buffer for a fresh pipe.
        assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
        set_nonblocking(fds[1]).unwrap();
        let input = ChildStdin::from(unsafe { OwnedFd::from_raw_fd(fds[1]) });
        let _read_end = unsafe { fs::File::from_raw_fd(fds[0]) };
        // Fill the pipe so every control message hits backpressure.
        let filler = vec![b'f'; 64 * 1024];
        // SAFETY: filler is a valid readable buffer and the write end is open.
        let written =
            unsafe { libc::write(fds[1], filler.as_ptr().cast::<libc::c_void>(), filler.len()) };
        assert_eq!(written, filler.len() as isize);
        let first =
            encode_audio_frame(&AudioFrame::new(1, vec![0.25; 64], vec![0.25; 64]).unwrap())
                .unwrap();
        let second =
            encode_audio_frame(&AudioFrame::new(2, vec![0.75; 64], vec![0.75; 64]).unwrap())
                .unwrap();
        let mut pending = None;
        let mut coalesced = 0_u64;
        queue_control_message(&input, first, &mut pending, &mut coalesced).unwrap();
        assert!(pending.is_some());
        queue_control_message(&input, second.clone(), &mut pending, &mut coalesced).unwrap();
        assert_eq!(coalesced, 1);
        assert_eq!(pending.as_ref().unwrap(), &second);
        // Make room, then the per-tick flush must deliver only the latest.
        let mut drain_buffer = vec![0_u8; 64 * 1024];
        let drained = unsafe {
            libc::read(
                fds[0],
                drain_buffer.as_mut_ptr().cast::<libc::c_void>(),
                drain_buffer.len(),
            )
        };
        assert_eq!(drained, filler.len() as isize);
        let mut errors = 0_u64;
        flush_pending(&input, &mut pending, &mut errors, "test");
        assert!(pending.is_none());
        let mut received = vec![0_u8; second.len()];
        let read = unsafe {
            libc::read(
                fds[0],
                received.as_mut_ptr().cast::<libc::c_void>(),
                received.len(),
            )
        };
        assert_eq!(read, second.len() as isize);
        assert_eq!(received, second);
        assert_eq!(errors, 0);
    }

    #[test]
    fn ack_ceiling_never_decreases_so_in_flight_pointer_acks_pass() {
        use std::os::fd::OwnedFd;
        use std::os::unix::io::FromRawFd;

        // Synthetic worker: every pipe end is real so drain_input_acks
        // exercises the actual read loop, but no process participates.
        let mut ack_fds = [0_i32; 2];
        // SAFETY: ack_fds is a valid writable pair buffer for a fresh pipe.
        assert_eq!(unsafe { libc::pipe(ack_fds.as_mut_ptr()) }, 0);
        set_nonblocking(ack_fds[0]).unwrap();
        let input_ack = ChildStdout::from(unsafe { OwnedFd::from_raw_fd(ack_fds[0]) });
        let ack_writer = unsafe { fs::File::from_raw_fd(ack_fds[1]) };

        let mut input_fds = [0_i32; 2];
        // SAFETY: input_fds is a valid writable pair buffer for a fresh pipe.
        assert_eq!(unsafe { libc::pipe(input_fds.as_mut_ptr()) }, 0);
        let input = ChildStdin::from(unsafe { OwnedFd::from_raw_fd(input_fds[1]) });
        let _input_read_end = unsafe { fs::File::from_raw_fd(input_fds[0]) };

        let mut child = Command::new("true").spawn().unwrap();
        let _ = child.wait();
        let mut stderr_command = Command::new("true");
        stderr_command.stderr(Stdio::piped());
        let mut stderr_child = stderr_command.spawn().unwrap();
        let _ = stderr_child.wait();
        let stderr = stderr_child.stderr.take().unwrap();

        let mut worker = ActiveWorker {
            spec: StartSpec {
                wallpaper_id: "431960-123".into(),
                content_hash: "abc123".into(),
                width: 1920,
                height: 1080,
                fps: 60,
                kind: RendererKind::Test,
                content: None,
                test_fault: None,
                stderr_lines: None,
                scaling: ScalingMode::Aspect,
                capability_limitations: Vec::new(),
            },
            child,
            home_path: PathBuf::new(),
            frame_path: PathBuf::new(),
            reader: None,
            started: Instant::now(),
            last_progress: Instant::now(),
            last_snapshot_saved: None,
            sequence: 0,
            input,
            input_ack,
            input_ack_buffer: Vec::new(),
            input_sequence: 0,
            input_ack_sequence: 0,
            pending_input: None,
            input_coalesced: 0,
            input_protocol_errors: 0,
            pointer_inside: false,
            pointer_x: 0,
            pointer_y: 0,
            pending_audio: None,
            audio_coalesced: 0,
            pending_media: None,
            media_coalesced: 0,
            pending_pause: None,
            render_paused: false,
            stderr,
            stderr_ring: StderrRing::default(),
        };
        let write_ack = |sequence: u64, writer: &fs::File| {
            let line = encode_ack_line(&InputAck::new(sequence).unwrap()).unwrap();
            // SAFETY: line is a valid readable buffer and the pipe write end
            // is open; the daemon treats a short write as a protocol error.
            let written = unsafe {
                libc::write(
                    writer.as_raw_fd(),
                    line.as_ptr().cast::<libc::c_void>(),
                    line.len(),
                )
            };
            assert_eq!(written, line.len() as isize);
        };

        // The pointer path advances the sequence per message.
        for _ in 0..5 {
            worker.input_sequence = worker.input_sequence.checked_add(1).unwrap();
        }
        // An audio frame carries the display generation (1), far below the
        // pointer sequence; the ceiling must NOT drop to it.
        raise_ack_ceiling(&mut worker, 1);
        assert_eq!(worker.input_sequence, 5);
        // The in-flight ack for pointer message 5 passes the raised ceiling.
        write_ack(5, &ack_writer);
        drain_input_acks(&mut worker);
        assert_eq!(worker.input_ack_sequence, 5);
        assert_eq!(worker.input_protocol_errors, 0);

        // Counterfactual: the pre-fix plain assignment (`input_sequence =
        // generation`) would reject the very same ack as a protocol error.
        worker.input_ack_sequence = 0;
        worker.input_protocol_errors = 0;
        worker.input_sequence = 1; // old buggy assignment
        write_ack(5, &ack_writer);
        drain_input_acks(&mut worker);
        assert_eq!(worker.input_ack_sequence, 0);
        assert_eq!(worker.input_protocol_errors, 1);
    }

    #[test]
    fn the_network_grant_appends_allow_network_and_revocation_removes_it() {
        use std::os::unix::fs::PermissionsExt;

        let root = temporary_directory("network-grant");
        fs::create_dir_all(&root).unwrap();
        // A fake web renderer that records its argv; HOME is the only
        // per-launch writable env the supervisor allowlist passes.
        let script = root.join("web-renderer");
        fs::write(
            &script,
            "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$HOME/argv.txt\"\nexit 0\n",
        )
        .unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
        let mut config = validated_config(&root);
        config.renderer_paths = BTreeMap::from([(RendererKind::Web, script.clone())]);
        let config = config.validate().unwrap();
        let mut grant_store = GrantStore::open(&root.join("state")).unwrap();
        grant_store
            .set(
                "431960-123",
                GrantPatch {
                    network: Some(true),
                    ..GrantPatch::default()
                },
            )
            .unwrap();
        let (store, state) = StateStore::open(root.join("state")).unwrap();
        let mut runtime = SupervisorRuntime::new(
            config,
            store,
            state,
            grant_store,
            SettingsStore::open(&root.join("state")).unwrap(),
        );
        let spec = StartSpec {
            wallpaper_id: "431960-123".into(),
            content_hash: "abc123".into(),
            width: 160,
            height: 90,
            fps: 30,
            kind: RendererKind::Web,
            content: Some(ContentSpec::Web { root: root.clone() }),
            test_fault: None,
            stderr_lines: None,
            scaling: ScalingMode::Aspect,
            capability_limitations: Vec::new(),
        };
        // The fake renderer records its argv asynchronously; poll for it
        // within a bounded window (the script writes before it exits).
        let read_argv = |home: &Path| {
            let path = home.join("argv.txt");
            for _ in 0..200 {
                if let Ok(argv) = fs::read_to_string(&path) {
                    return argv;
                }
                thread::sleep(Duration::from_millis(10));
            }
            panic!(
                "fake renderer never recorded its argv at {}",
                path.display()
            );
        };
        // Granted: the spawned web worker's argv carries --allow-network.
        let mut worker = runtime.spawn_worker(spec.clone()).unwrap();
        let argv = read_argv(&root.join("runtime/home-1"));
        assert!(
            argv.contains("--allow-network"),
            "granted web worker argv must carry --allow-network: {argv}"
        );
        let _ = inspect_worker(&mut worker, &runtime.config);
        // Revocation: the next spawn re-reads the store and drops the flag,
        // so the bwrap sandbox gets --unshare-net again (the M2b negative).
        runtime
            .grant_store
            .set(
                "431960-123",
                GrantPatch {
                    network: Some(false),
                    ..GrantPatch::default()
                },
            )
            .unwrap();
        let mut worker = runtime.spawn_worker(spec).unwrap();
        let argv = read_argv(&root.join("runtime/home-2"));
        assert!(
            !argv.contains("--allow-network"),
            "revoked web worker argv must not carry --allow-network: {argv}"
        );
        let _ = inspect_worker(&mut worker, &runtime.config);
        fs::remove_dir_all(root).unwrap();
    }

    /// F3: the pause policy reaches the ACTIVE worker as `render_pause`
    /// lines, is re-applied on promotion, and clears when the policy is
    /// switched off or the detector goes away.
    #[test]
    fn render_pause_follows_policy_and_coverage_on_the_active_worker() {
        let root = temporary_directory("render-pause");
        fs::create_dir_all(&root).unwrap();
        let script = root.join("renderer");
        // The fake worker mirrors its control pipe into a file and lives
        // until the supervisor stops it.
        fs::write(&script, "#!/bin/sh\nexec cat > \"$HOME/stdin.txt\"\n").unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
        let mut config = validated_config(&root);
        config.renderer_paths = BTreeMap::from([(RendererKind::Test, script.clone())]);
        let config = config.validate().unwrap();
        let (store, state) = StateStore::open(root.join("state")).unwrap();
        let mut runtime = SupervisorRuntime::new(
            config,
            store,
            state,
            GrantStore::open(&root.join("state")).unwrap(),
            SettingsStore::open(&root.join("state")).unwrap(),
        );
        let spec = StartSpec {
            wallpaper_id: "431960-123".into(),
            content_hash: "abc123".into(),
            width: 160,
            height: 90,
            fps: 30,
            kind: RendererKind::Test,
            content: None,
            test_fault: None,
            stderr_lines: None,
            scaling: ScalingMode::Aspect,
            capability_limitations: Vec::new(),
        };
        let read_lines = |home: &Path, expected: usize| -> Vec<String> {
            let path = home.join("stdin.txt");
            for _ in 0..200 {
                if let Ok(text) = fs::read_to_string(&path) {
                    let lines: Vec<String> = text.lines().map(str::to_string).collect();
                    if lines.len() >= expected {
                        return lines;
                    }
                }
                thread::sleep(Duration::from_millis(10));
            }
            panic!("fake renderer never mirrored {expected} control line(s)");
        };

        // A covered desktop with the policy OFF sends nothing.
        let candidate = runtime.spawn_worker(spec.clone()).unwrap();
        let home = candidate.home_path.clone();
        runtime.candidate = Some(candidate);
        runtime.desktop_covered = true;
        let snapshot = FrameSnapshot {
            spec: FrameSpec::new(160, 90).unwrap(),
            sequence: 1,
            producer_state: kwe_frame_protocol::ProducerState::Running,
            pixels: vec![0; 160 * 90 * 4],
        };
        runtime.promote_candidate(snapshot.clone());
        assert!(
            runtime.active.is_some(),
            "promotion must make the worker active"
        );
        assert!(!runtime.status().render_paused);

        // Policy ON with a covered desktop pauses the active worker at once.
        assert!(runtime.set_pause_when_covered(true).unwrap());
        assert!(runtime.status().render_paused);
        let lines = read_lines(&home, 1);
        assert_eq!(lines.len(), 1, "{lines:?}");
        let message = kwe_input_protocol::decode_render_pause(lines[0].as_bytes()).unwrap();
        assert!(message.paused);
        assert_eq!(message.sequence, runtime.display_generation);

        // An identical verdict is not re-sent; an uncovered desktop resumes.
        let _ = runtime.occlusion_report_for_test(true);
        assert_eq!(read_lines(&home, 1).len(), 1);
        let _ = runtime.occlusion_report_for_test(false);
        let lines = read_lines(&home, 2);
        assert!(
            !kwe_input_protocol::decode_render_pause(lines[1].as_bytes())
                .unwrap()
                .paused
        );
        assert!(!runtime.status().render_paused);

        // Covered again, then the policy goes off: that resumes too, and a
        // later verdict without the policy changes nothing.
        let _ = runtime.occlusion_report_for_test(true);
        assert_eq!(read_lines(&home, 3).len(), 3);
        assert!(!runtime.set_pause_when_covered(false).unwrap());
        let lines = read_lines(&home, 4);
        assert!(
            !kwe_input_protocol::decode_render_pause(lines[3].as_bytes())
                .unwrap()
                .paused
        );
        assert!(
            !runtime.status().desktop_covered,
            "policy off drops the verdict"
        );
        let _ = runtime.occlusion_report_for_test(true);
        thread::sleep(Duration::from_millis(50));
        assert_eq!(read_lines(&home, 4).len(), 4);

        // A freshly promoted worker inherits the effective state.
        runtime.set_pause_when_covered(true).unwrap();
        let _ = runtime.occlusion_report_for_test(true);
        let next = runtime.spawn_worker(spec).unwrap();
        let next_home = next.home_path.clone();
        runtime.candidate = Some(next);
        runtime.promote_candidate(snapshot);
        let lines = read_lines(&next_home, 1);
        assert!(
            kwe_input_protocol::decode_render_pause(lines[0].as_bytes())
                .unwrap()
                .paused
        );
        assert!(runtime.status().render_paused);

        // F4: the two reasons combine. With the desktop still covered, the
        // displays falling asleep and waking sends nothing new; once the
        // cover goes away while they are asleep the worker stays paused,
        // and only the wake resumes it.
        let sent = read_lines(&next_home, 1).len();
        assert!(runtime.set_pause_when_display_off(true).unwrap());
        let _ = runtime.display_power_report_for_test(true);
        let _ = runtime.occlusion_report_for_test(false);
        thread::sleep(Duration::from_millis(50));
        assert_eq!(read_lines(&next_home, sent).len(), sent);
        assert!(runtime.status().render_paused);
        assert!(runtime.status().displays_asleep);
        let _ = runtime.display_power_report_for_test(false);
        let lines = read_lines(&next_home, sent + 1);
        assert!(
            !kwe_input_protocol::decode_render_pause(lines[sent].as_bytes())
                .unwrap()
                .paused
        );
        assert!(!runtime.status().render_paused);

        // Asleep again, then the policy goes off: resumes. The verdict is
        // kept while LED sync still consumes it (lights off with the
        // displays) and dropped once nothing does.
        let _ = runtime.display_power_report_for_test(true);
        assert!(runtime.status().render_paused);
        assert!(!runtime.set_pause_when_display_off(false).unwrap());
        assert!(!runtime.status().render_paused);
        assert!(runtime.status().displays_asleep);
        runtime
            .set_led_settings(&LedPatch {
                off_when_display_off: Some(false),
                ..LedPatch::default()
            })
            .unwrap();
        assert!(!runtime.status().displays_asleep);

        runtime.stop_all(false);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn game_mode_captures_the_screen_only_while_covered_and_awake() {
        let root = temporary_directory("game-mode");
        fs::create_dir_all(&root).unwrap();
        let script = root.join("capture-worker");
        // `$2` is the `--output` path.
        fs::write(&script, "#!/bin/sh\ntouch \"$2\"\nexec sleep 30\n").unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
        let mut config = validated_config(&root);
        config.capture_worker = Some(script);
        let config = config.validate().unwrap();
        let settings_store = SettingsStore::open(&root.join("state")).unwrap();
        let (store, state) = StateStore::open(root.join("state")).unwrap();
        let mut runtime = SupervisorRuntime::new(
            config,
            store,
            state,
            GrantStore::open(&root.join("state")).unwrap(),
            settings_store,
        );

        // Off by default: a covered desktop starts nothing, and nothing
        // asks for the occlusion verdict.
        assert!(!runtime.status().occlusion_detector.enabled);
        runtime.desktop_covered = true;
        runtime.sync_led();
        assert!(runtime.status().screen_capture.pid.is_none());
        runtime.desktop_covered = false;

        // On: the detector is wanted even without the pause policy.
        runtime
            .set_led_settings(&LedPatch {
                game_mode: Some(true),
                ..LedPatch::default()
            })
            .unwrap();
        assert!(runtime.status().occlusion_detector.enabled);
        runtime.sync_led();
        assert!(!runtime.status().screen_capture.wanted);

        // Covered: the helper runs and its file is the LED frame.
        runtime.desktop_covered = true;
        runtime.sync_led();
        let status = runtime.status().screen_capture;
        assert!(status.wanted && status.pid.is_some());
        let frame = runtime.capture.frame().unwrap().to_path_buf();
        assert!(frame.starts_with(&runtime.config.runtime_dir));

        // Displays asleep: no capture, the blackout rules apply instead.
        runtime.displays_asleep = true;
        runtime.sync_led();
        assert!(runtime.status().screen_capture.pid.is_none());
        runtime.displays_asleep = false;
        runtime.sync_led();
        assert!(runtime.status().screen_capture.pid.is_some());

        // Uncovered: stopped, file gone.
        runtime.desktop_covered = false;
        runtime.sync_led();
        assert!(runtime.status().screen_capture.pid.is_none());
        assert!(runtime.capture.frame().is_none());

        // Setting off while covered: stopped, and the verdict nobody
        // consumes any more is dropped.
        runtime.desktop_covered = true;
        runtime.sync_led();
        assert!(runtime.status().screen_capture.pid.is_some());
        runtime
            .set_led_settings(&LedPatch {
                game_mode: Some(false),
                ..LedPatch::default()
            })
            .unwrap();
        runtime.sync_led();
        assert!(runtime.status().screen_capture.pid.is_none());
        assert!(!runtime.status().desktop_covered);

        runtime.stop_all(false);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn audio_output_setting_mutes_video_and_scene_spawns_but_never_web() {
        let root = temporary_directory("audio-output-argv");
        fs::create_dir_all(&root).unwrap();
        let script = root.join("renderer");
        fs::write(
            &script,
            "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$HOME/argv.txt\"\nexit 0\n",
        )
        .unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
        let mut config = validated_config(&root);
        config.renderer_paths = BTreeMap::from([
            (RendererKind::Video, script.clone()),
            (RendererKind::Web, script.clone()),
        ]);
        let config = config.validate().unwrap();
        let mut settings_store = SettingsStore::open(&root.join("state")).unwrap();
        settings_store.set_audio_output(false).unwrap();
        let (store, state) = StateStore::open(root.join("state")).unwrap();
        let mut runtime = SupervisorRuntime::new(
            config,
            store,
            state,
            GrantStore::open(&root.join("state")).unwrap(),
            settings_store,
        );
        let spec = StartSpec {
            wallpaper_id: "431960-123".into(),
            content_hash: "abc123".into(),
            width: 160,
            height: 90,
            fps: 30,
            kind: RendererKind::Video,
            content: Some(ContentSpec::Video {
                path: script.clone(),
            }),
            test_fault: None,
            stderr_lines: None,
            scaling: ScalingMode::Aspect,
            capability_limitations: Vec::new(),
        };
        let read_argv = |home: &Path| {
            let path = home.join("argv.txt");
            for _ in 0..200 {
                if let Ok(argv) = fs::read_to_string(&path) {
                    return argv;
                }
                thread::sleep(Duration::from_millis(10));
            }
            panic!(
                "fake renderer never recorded its argv at {}",
                path.display()
            );
        };
        // Disabled: the video worker launches with --mute.
        let mut worker = runtime.spawn_worker(spec.clone()).unwrap();
        let argv = read_argv(&root.join("runtime/home-1"));
        assert!(
            argv.contains("--mute"),
            "audio-output disabled must mute a video spawn: {argv}"
        );
        let _ = inspect_worker(&mut worker, &runtime.config);
        // A web worker never receives the flag (always muted by policy).
        let web_spec = StartSpec {
            kind: RendererKind::Web,
            content: Some(ContentSpec::Web { root: root.clone() }),
            ..spec.clone()
        };
        let mut worker = runtime.spawn_worker(web_spec).unwrap();
        let argv = read_argv(&root.join("runtime/home-2"));
        assert!(
            !argv.contains("--mute"),
            "a web spawn must not carry --mute: {argv}"
        );
        let _ = inspect_worker(&mut worker, &runtime.config);
        // Re-enabled (the per-spawn re-read): the next video launch is loud.
        runtime.settings_store.set_audio_output(true).unwrap();
        let mut worker = runtime.spawn_worker(spec).unwrap();
        let argv = read_argv(&root.join("runtime/home-3"));
        assert!(
            !argv.contains("--mute"),
            "audio-output enabled must not mute a video spawn: {argv}"
        );
        let _ = inspect_worker(&mut worker, &runtime.config);
        fs::remove_dir_all(root).unwrap();
    }

    /// Scene and web workers capture the system audio themselves, so the
    /// gate is the spawn argv: `--audio-response` only while the global
    /// setting is on AND the wallpaper holds the audio grant (the default).
    /// Video spawns never carry it.
    #[test]
    fn audio_response_flag_follows_the_setting_and_the_grant_for_scene_and_web_spawns() {
        let root = temporary_directory("audio-response-argv");
        fs::create_dir_all(&root).unwrap();
        let script = root.join("renderer");
        fs::write(
            &script,
            "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$HOME/argv.txt\"\nexit 0\n",
        )
        .unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
        let mut config = validated_config(&root);
        config.renderer_paths = BTreeMap::from([
            (RendererKind::Scene, script.clone()),
            (RendererKind::Web, script.clone()),
            (RendererKind::Video, script.clone()),
        ]);
        let config = config.validate().unwrap();
        let (store, state) = StateStore::open(root.join("state")).unwrap();
        let mut runtime = SupervisorRuntime::new(
            config,
            store,
            state,
            GrantStore::open(&root.join("state")).unwrap(),
            SettingsStore::open(&root.join("state")).unwrap(),
        );
        let spec = StartSpec {
            wallpaper_id: "431960-123".into(),
            content_hash: "abc123".into(),
            width: 160,
            height: 90,
            fps: 30,
            kind: RendererKind::Scene,
            content: Some(ContentSpec::Scene {
                path: script.clone(),
            }),
            test_fault: None,
            stderr_lines: None,
            scaling: ScalingMode::Aspect,
            capability_limitations: Vec::new(),
        };
        let mut launch = 0_u32;
        let mut spawn_argv = |runtime: &mut SupervisorRuntime, spec: StartSpec| {
            launch += 1;
            let mut worker = runtime.spawn_worker(spec).unwrap();
            let path = root.join(format!("runtime/home-{launch}/argv.txt"));
            let mut argv = None;
            for _ in 0..200 {
                if let Ok(text) = fs::read_to_string(&path) {
                    argv = Some(text);
                    break;
                }
                thread::sleep(Duration::from_millis(10));
            }
            let _ = inspect_worker(&mut worker, &runtime.config);
            argv.unwrap_or_else(|| panic!("no argv recorded at {}", path.display()))
        };
        // Defaults: setting on, grant on.
        let argv = spawn_argv(&mut runtime, spec.clone());
        assert!(argv.contains("--audio-response"), "default scene: {argv}");
        // A video spawn never carries it.
        let video = StartSpec {
            kind: RendererKind::Video,
            content: Some(ContentSpec::Video {
                path: script.clone(),
            }),
            ..spec.clone()
        };
        let argv = spawn_argv(&mut runtime, video);
        assert!(!argv.contains("--audio-response"), "video: {argv}");
        // A web spawn carries it under the same gates.
        let web = StartSpec {
            kind: RendererKind::Web,
            content: Some(ContentSpec::Web { root: root.clone() }),
            ..spec.clone()
        };
        let argv = spawn_argv(&mut runtime, web.clone());
        assert!(argv.contains("--audio-response"), "default web: {argv}");
        // Setting off (per-spawn re-read).
        runtime.settings_store.set_audio_response(false).unwrap();
        let argv = spawn_argv(&mut runtime, spec.clone());
        assert!(!argv.contains("--audio-response"), "setting off: {argv}");
        let argv = spawn_argv(&mut runtime, web);
        assert!(
            !argv.contains("--audio-response"),
            "setting off, web: {argv}"
        );
        // Setting on, grant revoked.
        runtime.settings_store.set_audio_response(true).unwrap();
        runtime
            .grant_store
            .set(
                "431960-123",
                GrantPatch {
                    audio: Some(false),
                    ..GrantPatch::default()
                },
            )
            .unwrap();
        let argv = spawn_argv(&mut runtime, spec);
        assert!(!argv.contains("--audio-response"), "grant revoked: {argv}");
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn audio_frames_drop_latest_wins_without_the_audio_grant_and_deliver_with_it() {
        use std::os::fd::OwnedFd;
        use std::os::unix::io::FromRawFd;

        let root = temporary_directory("audio-grant");
        fs::create_dir_all(&root).unwrap();
        let (store, state) = StateStore::open(root.join("state")).unwrap();
        let mut runtime = SupervisorRuntime::new(
            validated_config(&root),
            store,
            state,
            GrantStore::open(&root.join("state")).unwrap(),
            SettingsStore::open(&root.join("state")).unwrap(),
        );
        runtime.display_generation = 1;
        // Synthetic worker with real pipe ends (mirrors the ack-ceiling test).
        let mut input_fds = [0_i32; 2];
        // SAFETY: input_fds is a valid writable pair buffer for a fresh pipe.
        assert_eq!(unsafe { libc::pipe(input_fds.as_mut_ptr()) }, 0);
        let input = ChildStdin::from(unsafe { OwnedFd::from_raw_fd(input_fds[1]) });
        let _input_read_end = unsafe { fs::File::from_raw_fd(input_fds[0]) };
        let mut ack_fds = [0_i32; 2];
        // SAFETY: ack_fds is a valid writable pair buffer for a fresh pipe.
        assert_eq!(unsafe { libc::pipe(ack_fds.as_mut_ptr()) }, 0);
        set_nonblocking(ack_fds[0]).unwrap();
        let input_ack = ChildStdout::from(unsafe { OwnedFd::from_raw_fd(ack_fds[0]) });
        let _ack_writer = unsafe { fs::File::from_raw_fd(ack_fds[1]) };
        let mut child = Command::new("true").spawn().unwrap();
        let _ = child.wait();
        let mut stderr_command = Command::new("true");
        stderr_command.stderr(Stdio::piped());
        let mut stderr_child = stderr_command.spawn().unwrap();
        let _ = stderr_child.wait();
        let stderr = stderr_child.stderr.take().unwrap();
        let worker = ActiveWorker {
            spec: StartSpec {
                wallpaper_id: "431960-123".into(),
                content_hash: "abc123".into(),
                width: 1920,
                height: 1080,
                fps: 60,
                kind: RendererKind::Test,
                content: None,
                test_fault: None,
                stderr_lines: None,
                scaling: ScalingMode::Aspect,
                capability_limitations: Vec::new(),
            },
            child,
            home_path: PathBuf::new(),
            frame_path: PathBuf::new(),
            reader: None,
            started: Instant::now(),
            last_progress: Instant::now(),
            last_snapshot_saved: None,
            sequence: 0,
            input,
            input_ack,
            input_ack_buffer: Vec::new(),
            input_sequence: 0,
            input_ack_sequence: 0,
            pending_input: None,
            input_coalesced: 0,
            input_protocol_errors: 0,
            pointer_inside: false,
            pointer_x: 0,
            pointer_y: 0,
            pending_audio: None,
            audio_coalesced: 0,
            pending_media: None,
            media_coalesced: 0,
            pending_pause: None,
            render_paused: false,
            stderr,
            stderr_ring: StderrRing::default(),
        };
        runtime.active = Some(worker);
        // Revoked: the grant gates delivery (the default is granted).
        runtime
            .grant_store
            .set(
                "431960-123",
                GrantPatch {
                    audio: Some(false),
                    ..GrantPatch::default()
                },
            )
            .unwrap();
        let frame = AudioFrame::new(1, vec![0.5; 16], vec![0.5; 16]).unwrap();
        let status = runtime.forward_audio_frame(1, frame.clone()).unwrap();
        assert_eq!(
            status.audio_grant_dropped, 1,
            "the first ungranted frame must count a grant drop"
        );
        assert!(
            runtime.active.as_ref().unwrap().pending_audio.is_none(),
            "an ungranted frame must never reach the worker pipe"
        );
        assert_eq!(runtime.active.as_ref().unwrap().audio_coalesced, 0);
        // Grant audio: the next frame must be delivered to the worker.
        runtime
            .grant_store
            .set(
                "431960-123",
                GrantPatch {
                    audio: Some(true),
                    ..GrantPatch::default()
                },
            )
            .unwrap();
        let status = runtime.forward_audio_frame(1, frame.clone()).unwrap();
        assert_eq!(
            status.audio_grant_dropped, 1,
            "a granted frame must not count another drop"
        );
        let expected = encode_audio_frame(&frame).unwrap();
        let mut received = vec![0_u8; expected.len()];
        let read = unsafe {
            libc::read(
                input_fds[0],
                received.as_mut_ptr().cast::<libc::c_void>(),
                received.len(),
            )
        };
        assert_eq!(read, expected.len() as isize);
        assert_eq!(&received[..read as usize], &expected[..]);
        fs::remove_dir_all(root).unwrap();
    }

    /// B4: a script renderer for refusal/strike tests; `body` is the shell
    /// body after the shebang.
    fn script_renderer(root: &Path, name: &str, body: &str) -> PathBuf {
        fs::create_dir_all(root).unwrap();
        let script = root.join(name);
        fs::write(&script, format!("#!/bin/sh\n{body}\n")).unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
        script
    }

    fn script_runtime(root: &Path, script: PathBuf) -> SupervisorRuntime {
        let mut config = validated_config(root);
        config.renderer_paths = BTreeMap::from([(RendererKind::Test, script)]);
        let config = config.validate().unwrap();
        let (store, state) = StateStore::open(root.join("state")).unwrap();
        SupervisorRuntime::new(
            config,
            store,
            state,
            GrantStore::open(&root.join("state")).unwrap(),
            SettingsStore::open(&root.join("state")).unwrap(),
        )
    }

    fn test_spec() -> StartSpec {
        StartSpec {
            wallpaper_id: "431960-123".into(),
            content_hash: "abc123".into(),
            width: 160,
            height: 90,
            fps: 30,
            kind: RendererKind::Test,
            content: None,
            test_fault: None,
            stderr_lines: None,
            scaling: ScalingMode::Aspect,
            capability_limitations: Vec::new(),
        }
    }

    /// Tick until the candidate is gone (it exited) or `limit` elapses.
    fn tick_until_candidate_settles(runtime: &mut SupervisorRuntime, limit: Duration) {
        let deadline = Instant::now() + limit;
        while runtime.candidate.is_some() && Instant::now() < deadline {
            runtime.tick();
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    #[test]
    fn refusal_exit_codes_do_not_strike_restart_or_persist() {
        for (code, name) in [(73, "backend-reject"), (74, "no-drawable")] {
            let root = temporary_directory(&format!("refused-{name}"));
            let script = script_renderer(
                &root,
                "refuse.sh",
                &format!("echo event=renderer.refusal.{name} >&2\nexit {code}"),
            );
            let mut runtime = script_runtime(&root, script);
            let status = runtime.start_selected(test_spec(), false).unwrap();
            assert_eq!(status.phase, WorkerPhase::Starting);
            tick_until_candidate_settles(&mut runtime, Duration::from_secs(5));
            assert!(
                runtime.candidate.is_none(),
                "exit {code} worker must be reaped"
            );
            let status = runtime.status();
            assert_eq!(
                status.phase,
                WorkerPhase::Stopped,
                "exit {code}: no restart, no quarantine"
            );
            assert_eq!(status.last_failure, Some(FailureKind::Refused));
            let detail = status.last_failure_detail.unwrap();
            assert!(detail.starts_with(&format!("exit_code_{code}")), "{detail}");
            assert!(
                detail.contains(&format!("renderer.refusal.{name}")),
                "{detail}"
            );
            assert!(
                runtime.pending.is_none(),
                "a refusal never schedules a restart"
            );
            assert!(
                runtime.persisted.records.is_empty(),
                "a refusal is not a strike"
            );
            assert!(!status.quarantined);
            assert_eq!(status.failures, 0);
        }
    }

    #[test]
    fn ordinary_exit_still_strikes_and_restarts() {
        let root = temporary_directory("strike-exit-3");
        let script = script_renderer(&root, "crash.sh", "exit 3");
        let mut runtime = script_runtime(&root, script);
        runtime.start_selected(test_spec(), false).unwrap();
        tick_until_candidate_settles(&mut runtime, Duration::from_secs(5));
        let status = runtime.status();
        assert_eq!(status.phase, WorkerPhase::Restarting);
        assert_eq!(status.last_failure, Some(FailureKind::ProcessExit));
        assert_eq!(status.failures, 1);
        assert!(runtime.pending.is_some());
    }

    #[test]
    fn refusal_from_an_active_worker_is_a_runtime_strike() {
        // A worker that already published and then exits 73 (web heartbeat
        // after first paint) failed at runtime: it strikes like any exit.
        let root = temporary_directory("active-refused");
        let script = script_renderer(&root, "sleep.sh", "sleep 30");
        let mut runtime = script_runtime(&root, script);
        let worker = runtime.spawn_worker(test_spec()).unwrap();
        runtime.active = Some(worker);
        runtime.requested = Some(test_spec());
        runtime.phase = WorkerPhase::Live;
        runtime.handle_active_failure(FailureKind::Refused, "exit_code_73".into());
        let record = runtime
            .persisted
            .records
            .get(&test_spec().identity())
            .expect("an active-worker exit 73 must be recorded");
        assert_eq!(record.failures, 1);
        assert_eq!(record.last_failure, FailureKind::ProcessExit);
        assert_eq!(
            runtime.status().last_failure,
            Some(FailureKind::ProcessExit)
        );
        assert_eq!(runtime.phase, WorkerPhase::Restarting);
    }

    #[test]
    fn quarantined_start_reports_the_record_and_its_reason() {
        let root = temporary_directory("quarantined-status");
        let script = script_renderer(&root, "never-run.sh", "exit 0");
        let mut runtime = script_runtime(&root, script);
        let spec = test_spec();
        runtime.persisted.records.insert(
            spec.identity(),
            FailureRecord {
                wallpaper_id: spec.wallpaper_id.clone(),
                content_hash: spec.content_hash.clone(),
                failures: 3,
                quarantined: true,
                last_failure: FailureKind::ProcessExit,
                last_detail: "exit_code_73 stderr=[zygote could not fork]".into(),
                updated_unix_seconds: 1,
            },
        );
        let status = runtime.start_selected(spec.clone(), false).unwrap();
        assert_eq!(status.phase, WorkerPhase::Quarantined);
        assert!(
            status.quarantined,
            "status must say the identity is quarantined"
        );
        assert_eq!(status.failures, 3);
        assert_eq!(status.last_failure, Some(FailureKind::ProcessExit));
        assert_eq!(
            status.last_failure_detail.as_deref(),
            Some("exit_code_73 stderr=[zygote could not fork]")
        );
        assert!(
            runtime.candidate.is_none(),
            "a quarantined start spawns nothing"
        );
        // Retry clears exactly this identity and spawns.
        let status = runtime.start_selected(spec, true).unwrap();
        assert_eq!(status.phase, WorkerPhase::Starting);
        assert!(!status.quarantined);
        assert!(runtime.persisted.records.is_empty());
        runtime.stop_candidate(false);
    }

    #[test]
    fn records_from_another_build_are_dropped_at_load() {
        let root = temporary_directory("build-id");
        let dir = root.join("state");
        let (store, mut state) = StateStore::open(dir.clone()).unwrap();
        state.records.insert(
            "a:b:test".into(),
            FailureRecord {
                wallpaper_id: "a".into(),
                content_hash: "b".into(),
                failures: 3,
                quarantined: true,
                last_failure: FailureKind::ProcessExit,
                last_detail: "old build".into(),
                updated_unix_seconds: 1,
            },
        );
        state.forced_kill_count = 7;
        state.build_id = Some("build-1".into());
        store.save(&state).unwrap();

        // Same build: everything survives.
        let (_, same) = StateStore::open_for_build(dir.clone(), "build-1").unwrap();
        assert_eq!(same.records.len(), 1);
        assert_eq!(same.build_id.as_deref(), Some("build-1"));
        // New build: records go, the rest stays, the file now names the
        // new build so the next load keeps what this build earns.
        let (_, fresh) = StateStore::open_for_build(dir.clone(), "build-2").unwrap();
        assert!(fresh.records.is_empty());
        assert_eq!(fresh.forced_kill_count, 7);
        assert_eq!(fresh.build_id.as_deref(), Some("build-2"));
        let (_, again) = StateStore::open(dir.clone()).unwrap();
        assert_eq!(again.build_id.as_deref(), Some("build-2"));
        // A pre-B4 file (no build_id) is an unknown build: dropped once.
        let legacy = serde_json::json!({
            "schema_version": 1,
            "records": {"x:y:test": {
                "wallpaper_id": "x", "content_hash": "y", "failures": 3,
                "quarantined": true, "last_failure": "process_exit",
                "last_detail": "legacy", "updated_unix_seconds": 1}},
            "last_good": null,
        });
        atomic_write(
            &dir.join("supervisor-v1.json"),
            &serde_json::to_vec(&legacy).unwrap(),
        )
        .unwrap();
        let (_, migrated) = StateStore::open_for_build(dir, "build-2").unwrap();
        assert!(migrated.records.is_empty());
        assert_eq!(migrated.build_id.as_deref(), Some("build-2"));
    }

    #[test]
    fn build_identity_follows_the_renderer_binaries() {
        let root = temporary_directory("build-identity");
        let script = script_renderer(&root, "renderer.sh", "exit 0");
        let mut config = validated_config(&root);
        config.renderer_paths = BTreeMap::from([(RendererKind::Test, script.clone())]);
        let config = config.validate().unwrap();
        let first = build_identity(&config);
        assert!(first.starts_with(&format!("daemon={}:", env!("CARGO_PKG_VERSION"))));
        assert!(first.contains("test="));
        assert_eq!(build_identity(&config), first, "stable across calls");
        // A replaced renderer (different size) changes the identity.
        fs::write(&script, "#!/bin/sh\necho upgraded\nexit 0\n").unwrap();
        assert_ne!(build_identity(&config), first);
        // A missing renderer is part of the identity too.
        fs::remove_file(&script).unwrap();
        assert!(build_identity(&config).contains("test=missing"));
    }

    /// OpenRGB L3: a supervisor whose LED worker is the recording fake.
    fn led_runtime(
        root: &Path,
        renderer_body: &str,
        led_body: &str,
    ) -> (SupervisorRuntime, PathBuf) {
        let renderer = script_renderer(root, "renderer", renderer_body);
        let led_worker = crate::led::tests::fake_worker(root, led_body);
        let mut config = validated_config(root);
        config.renderer_paths = BTreeMap::from([(RendererKind::Test, renderer)]);
        config.led_worker = Some(LedWorkerConfig {
            worker_path: led_worker.clone(),
            port: None,
        });
        let config = config.validate().unwrap();
        let (store, state) = StateStore::open(root.join("state")).unwrap();
        let runtime = SupervisorRuntime::new(
            config,
            store,
            state,
            GrantStore::open(&root.join("state")).unwrap(),
            SettingsStore::open(&root.join("state")).unwrap(),
        );
        (runtime, led_worker)
    }

    /// A fake LED worker that reports one connected (`server.reachable`)
    /// `active` status line, then mirrors its stdin to `$0.stdin` — R1:
    /// LED sync demands capture only while connected.
    fn connected_recording_body() -> String {
        format!(
            "printf '%s\\n' '{}'\nexec /bin/cat > \"$0.stdin\"",
            crate::led::tests::connected_status_json("active", "spectrum", None)
        )
    }

    fn promote_test_renderer(runtime: &mut SupervisorRuntime) -> PathBuf {
        let candidate = runtime.spawn_worker(test_spec()).unwrap();
        let home = candidate.home_path.clone();
        runtime.candidate = Some(candidate);
        runtime.promote_candidate(FrameSnapshot {
            spec: FrameSpec::new(160, 90).unwrap(),
            sequence: 1,
            producer_state: kwe_frame_protocol::ProducerState::Running,
            pixels: vec![0; 160 * 90 * 4],
        });
        assert!(runtime.active.is_some());
        home
    }

    fn led_stdin(worker: &Path, count: usize) -> Vec<kwe_led_protocol::Control> {
        let path = PathBuf::from(format!("{}.stdin", worker.display()));
        for _ in 0..1000 {
            if let Ok(text) = fs::read_to_string(&path) {
                let lines: Vec<_> = text
                    .lines()
                    .map(|line| kwe_led_protocol::decode_control(line.as_bytes()).unwrap())
                    .collect();
                if lines.len() >= count {
                    return lines;
                }
            }
            thread::sleep(Duration::from_millis(10));
        }
        panic!("LED fake never mirrored {count} line(s)");
    }

    /// OpenRGB L3: the supervisor's own state reaches the LED worker —
    /// `led_frame` follows the ACTIVE renderer's frame file (null when none
    /// is promoted), the F3/F4 pause verdict becomes mode `off`, resume
    /// restores the configured mode, and `led.*` settings apply live.
    #[test]
    fn led_worker_follows_the_active_frame_and_the_pause_verdict() {
        use kwe_led_protocol::{ConfigPatch, Control, Mode};
        let root = temporary_directory("led-sync");
        let (mut runtime, led_worker) = led_runtime(
            &root,
            "exec cat > \"$HOME/stdin.txt\"",
            crate::led::tests::RECORDING_BODY,
        );
        for _ in 0..50 {
            runtime.sync_led();
            if runtime.led.running_pid().is_some() {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        let led_pid = runtime.led.running_pid().expect("enabled by default");
        assert_eq!(led_stdin(&led_worker, 1)[0], Control::Frame(None));

        let _home = promote_test_renderer(&mut runtime);
        let frame = runtime.active.as_ref().unwrap().frame_path.clone();
        runtime.sync_led();
        assert_eq!(led_stdin(&led_worker, 2)[1], Control::Frame(Some(frame)));

        // Covered with the policy on → off; uncovered → configured mode.
        runtime.set_pause_when_covered(true).unwrap();
        let _ = runtime.occlusion_report_for_test(true);
        runtime.sync_led();
        let off = Control::Config(ConfigPatch {
            mode: Some(Mode::Off),
            ..ConfigPatch::default()
        });
        assert_eq!(led_stdin(&led_worker, 3)[2], off);
        let _ = runtime.occlusion_report_for_test(false);
        runtime.sync_led();
        assert_eq!(
            led_stdin(&led_worker, 4)[3],
            Control::Config(ConfigPatch {
                mode: Some(Mode::Ambient),
                ..ConfigPatch::default()
            })
        );
        // Displays asleep: the LEDs go black (one blackout line, no
        // hand-back through mode off even with the F4 pause on), and come
        // back on wake.
        runtime.set_pause_when_display_off(true).unwrap();
        let _ = runtime.display_power_report_for_test(true);
        runtime.sync_led();
        assert_eq!(
            led_stdin(&led_worker, 5)[4],
            Control::Config(ConfigPatch {
                blackout: Some(true),
                ..ConfigPatch::default()
            })
        );
        let _ = runtime.display_power_report_for_test(false);

        // settings.set led.* is live: one led_config, persisted.
        runtime.sync_led();
        assert_eq!(
            led_stdin(&led_worker, 6)[5],
            Control::Config(ConfigPatch {
                blackout: Some(false),
                ..ConfigPatch::default()
            })
        );
        let settings = runtime
            .set_led_settings(&LedPatch {
                rate_hz: Some(5),
                ..LedPatch::default()
            })
            .unwrap();
        assert_eq!(settings.rate_hz, 5);
        let lines = led_stdin(&led_worker, 7);
        assert_eq!(
            lines[6],
            Control::Config(ConfigPatch {
                rate_hz: Some(5),
                ..ConfigPatch::default()
            })
        );
        assert_eq!(runtime.settings_store.led().rate_hz, 5);

        // Stop → no renderer live → led_frame null; same LED process.
        runtime.stop_selected().unwrap();
        runtime.sync_led();
        assert_eq!(led_stdin(&led_worker, 8)[7], Control::Frame(None));
        assert_eq!(runtime.led.running_pid(), Some(led_pid));

        // Disabling stops the worker (and shutdown would wait for it).
        runtime
            .set_led_settings(&LedPatch {
                enabled: Some(false),
                ..LedPatch::default()
            })
            .unwrap();
        assert_eq!(runtime.led.running_pid(), None);
        runtime.led.finish_shutdown();
        // SAFETY: signal 0 only probes existence.
        assert_ne!(unsafe { libc::kill(led_pid as i32, 0) }, 0);
        fs::remove_dir_all(root).ok();
    }

    /// Canvas C1b: `led.canvas.set` persists `led-canvas-v1.json` in the
    /// state directory (exact codec output, 0600), forwards `led_canvas
    /// <path>` to the running worker, and an invalid canvas changes
    /// nothing; a restarted daemon (same state dir) loads it and sends the
    /// path to its new worker right after the frame line; a corrupt file at
    /// start is quarantined and the daemon runs with the empty canvas.
    #[test]
    fn led_canvas_persists_forwards_reloads_and_survives_a_corrupt_file() {
        use kwe_led_protocol::{Canvas, Control, Layout, Placement};
        use std::os::unix::fs::PermissionsExt;
        let root = temporary_directory("led-canvas");
        let file = root.join("state").join(crate::led_canvas::CANVAS_FILE);
        let canvas = Canvas {
            zone_names: Vec::new(),
            version: 1,
            placements: vec![Placement {
                device: "0123456789abcdef".into(),
                zone: 0,
                zone_name: "Channel A1".into(),
                label: "Front Panel".into(),
                first: 3,
                count: 7,
                x: 0.0,
                y: 0.0,
                w: 1.0,
                h: 0.1,
                rotation: 90,
                reverse: true,
                layout: Layout::Line,
            }],
        };
        {
            let (mut runtime, led_worker) = led_runtime(
                &root,
                "exec cat > /dev/null",
                crate::led::tests::RECORDING_BODY,
            );
            assert!(runtime.led_canvas.canvas().is_empty(), "empty state");
            for _ in 0..50 {
                runtime.sync_led();
                if runtime.led.running_pid().is_some() {
                    break;
                }
                thread::sleep(Duration::from_millis(10));
            }
            assert!(runtime.led.running_pid().is_some());
            assert_eq!(led_stdin(&led_worker, 1)[0], Control::Frame(None));

            let effective = runtime.set_led_canvas(&canvas).unwrap();
            assert_eq!(effective, canvas);
            assert_eq!(
                fs::read(&file).unwrap(),
                kwe_led_protocol::encode_canvas_file(&canvas).unwrap()
            );
            assert_eq!(
                fs::metadata(&file).unwrap().permissions().mode() & 0o777,
                0o600
            );
            assert_eq!(
                led_stdin(&led_worker, 2)[1],
                Control::Canvas(Some(file.clone()))
            );
            // Invalid: rejected, file and worker untouched.
            let mut bad = canvas.clone();
            bad.placements[0].w = 0.0;
            assert!(runtime.set_led_canvas(&bad).is_err());
            assert_eq!(runtime.led_canvas.canvas(), &canvas);
            assert_eq!(
                fs::read(&file).unwrap(),
                kwe_led_protocol::encode_canvas_file(&canvas).unwrap()
            );
            runtime.sync_led();
            thread::sleep(Duration::from_millis(50));
            assert_eq!(
                led_stdin(&led_worker, 2).len(),
                2,
                "no line for a rejected set"
            );
            runtime.led.finish_shutdown();
        }
        // "Daemon restart": a new runtime on the same state directory.
        let mirrored = root.join("led-worker.stdin");
        fs::remove_file(&mirrored).ok();
        {
            let (mut runtime, led_worker) = led_runtime(
                &root,
                "exec cat > /dev/null",
                crate::led::tests::RECORDING_BODY,
            );
            assert_eq!(runtime.led_canvas.canvas(), &canvas, "reloaded");
            for _ in 0..50 {
                runtime.sync_led();
                if runtime.led.running_pid().is_some() {
                    break;
                }
                thread::sleep(Duration::from_millis(10));
            }
            let lines = led_stdin(&led_worker, 2);
            assert_eq!(lines[0], Control::Frame(None));
            assert_eq!(lines[1], Control::Canvas(Some(file.clone())));
            // Emptying it tells the worker `null`.
            assert!(
                runtime
                    .set_led_canvas(&Canvas::default())
                    .unwrap()
                    .is_empty()
            );
            assert_eq!(led_stdin(&led_worker, 3)[2], Control::Canvas(None));
            runtime.led.finish_shutdown();
        }
        // Corrupt file at start: quarantined, empty canvas, daemon runs.
        fs::write(&file, b"{not json").unwrap();
        fs::remove_file(&mirrored).ok();
        {
            let (mut runtime, led_worker) = led_runtime(
                &root,
                "exec cat > /dev/null",
                crate::led::tests::RECORDING_BODY,
            );
            assert!(runtime.led_canvas.canvas().is_empty());
            assert!(!file.exists(), "moved aside");
            let quarantined = fs::read_dir(root.join("state"))
                .unwrap()
                .filter_map(|entry| entry.ok())
                .filter(|entry| {
                    entry
                        .file_name()
                        .to_string_lossy()
                        .starts_with("led-canvas-v1.json.invalid-")
                })
                .count();
            assert_eq!(quarantined, 1);
            for _ in 0..50 {
                runtime.sync_led();
                if runtime.led.running_pid().is_some() {
                    break;
                }
                thread::sleep(Duration::from_millis(10));
            }
            assert_eq!(led_stdin(&led_worker, 1)[0], Control::Frame(None));
            // The next set writes a fresh file.
            runtime.set_led_canvas(&canvas).unwrap();
            assert_eq!(
                led_stdin(&led_worker, 2)[1],
                Control::Canvas(Some(file.clone()))
            );
            runtime.led.finish_shutdown();
        }
        fs::remove_dir_all(root).ok();
    }

    /// OpenRGB L3: an LED worker that never reads its stdin must not delay
    /// audio to the renderer — every frame still reaches the renderer pipe
    /// path and the forwarding loop stays fast.
    #[test]
    fn a_stalled_led_worker_never_delays_audio_to_the_renderer() {
        let root = temporary_directory("led-stall");
        let (mut runtime, _led_worker) = led_runtime(
            &root,
            "exec cat > \"$HOME/stdin.txt\"",
            "exec /bin/sleep 60",
        );
        for _ in 0..50 {
            runtime.sync_led();
            if runtime.led.running_pid().is_some() {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(runtime.led.running_pid().is_some());
        let home = promote_test_renderer(&mut runtime);
        runtime
            .grant_store
            .set(
                "431960-123",
                GrantPatch {
                    audio: Some(true),
                    ..GrantPatch::default()
                },
            )
            .unwrap();
        let generation = runtime.display_generation;
        let frame = AudioFrame::new(generation, vec![0.25; 64], vec![0.75; 64]).unwrap();
        let started = Instant::now();
        for i in 0..3000 {
            runtime
                .forward_audio_frame(generation, frame.clone())
                .unwrap();
            if i % 50 == 0 {
                runtime.service_active_input();
                runtime.sync_led();
            }
        }
        let elapsed = started.elapsed();
        assert!(
            elapsed < Duration::from_secs(5),
            "forwarding took {elapsed:?}"
        );
        let tee = runtime.led.status().tee;
        assert!(tee.audio_coalesced > 2000, "LED pipe must be full: {tee:?}");
        // The renderer kept receiving the exact audio line.
        let expected = String::from_utf8(encode_audio_frame(&frame).unwrap()).unwrap();
        let path = home.join("stdin.txt");
        let mut delivered = 0;
        for _ in 0..200 {
            runtime.service_active_input();
            delivered = fs::read_to_string(&path)
                .unwrap_or_default()
                .lines()
                .filter(|line| format!("{line}\n") == expected)
                .count();
            if delivered >= 100 {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(delivered >= 100, "renderer got {delivered} audio lines");
        runtime.stop_all(false);
        runtime.led.finish_shutdown();
        fs::remove_dir_all(root).ok();
    }

    /// Review fixes B (item 5): LED sync in an audio mode publishes its
    /// capture demand; before any renderer was promoted a generation-0
    /// frame reaches the LED worker ONLY; once a wallpaper WITHOUT the audio
    /// grant is live it still receives nothing — the renderer gates are the
    /// same whatever started capture.
    #[test]
    fn led_only_audio_never_reaches_an_ungranted_wallpaper() {
        use kwe_led_protocol::Control;
        let root = temporary_directory("led-audio-only");
        let (mut runtime, led_worker) = led_runtime(
            &root,
            "exec cat > \"$HOME/stdin.txt\"",
            &connected_recording_body(),
        );
        let demand = runtime.config.led_audio_demand.clone();
        for _ in 0..50 {
            runtime.sync_led();
            if runtime.led.running_pid().is_some() {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(runtime.led.running_pid().is_some());
        assert!(
            !demand.load(Ordering::Acquire),
            "ambient: no capture demand"
        );
        let frame = AudioFrame::new(1, vec![0.5; 32], vec![0.5; 32]).unwrap();
        // Ambient + nothing promoted: generation 0 is rejected as before.
        assert!(runtime.forward_audio_frame(0, frame.clone()).is_err());

        runtime
            .set_led_settings(&LedPatch {
                mode: Some(kwe_led_protocol::Mode::Spectrum),
                ..LedPatch::default()
            })
            .unwrap();
        for _ in 0..200 {
            runtime.sync_led();
            if demand.load(Ordering::Acquire) {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(
            demand.load(Ordering::Acquire),
            "spectrum + connected wants capture"
        );
        // Nothing promoted: the LED worker gets the frame, nobody else.
        assert_eq!(runtime.display_generation, 0);
        let status = runtime.forward_audio_frame(0, frame.clone()).unwrap();
        assert_eq!(status.audio_grant_dropped, 0);
        let lines = led_stdin(&led_worker, 3);
        assert!(
            matches!(&lines[2], Control::Audio(audio) if audio.left.len() == 32),
            "{lines:?}"
        );
        // Paused (mode off): the renderer-less path closes again.
        runtime.set_pause_when_covered(true).unwrap();
        let _ = runtime.occlusion_report_for_test(true);
        runtime.sync_led();
        assert!(runtime.forward_audio_frame(0, frame.clone()).is_err());
        let _ = runtime.occlusion_report_for_test(false);
        runtime.set_pause_when_covered(false).unwrap();
        runtime.sync_led();

        // A wallpaper whose audio grant was revoked goes live.
        let home = promote_test_renderer(&mut runtime);
        let live_id = runtime.active.as_ref().unwrap().spec.wallpaper_id.clone();
        runtime
            .grant_store
            .set(
                &live_id,
                GrantPatch {
                    audio: Some(false),
                    ..GrantPatch::default()
                },
            )
            .unwrap();
        runtime.sync_led();
        let generation = runtime.display_generation;
        assert_ne!(generation, 0);
        assert!(
            runtime.forward_audio_frame(0, frame.clone()).is_err(),
            "generation 0 is stale once a renderer was promoted"
        );
        let before = led_stdin(&led_worker, 1).len();
        for _ in 0..5 {
            let status = runtime
                .forward_audio_frame(generation, frame.clone())
                .unwrap();
            assert!(status.audio_grant_dropped > 0);
            runtime.service_active_input();
        }
        assert_eq!(runtime.audio_grant_dropped, 5);
        assert!(runtime.active.as_ref().unwrap().pending_audio.is_none());
        // The LED worker got them all; the renderer's stdin has no audio.
        let lines = led_stdin(&led_worker, before + 5);
        assert!(
            lines[before..]
                .iter()
                .filter(|line| matches!(line, Control::Audio(_)))
                .count()
                >= 5,
            "{lines:?}"
        );
        thread::sleep(Duration::from_millis(100));
        let renderer_stdin = fs::read_to_string(home.join("stdin.txt")).unwrap_or_default();
        assert!(
            !renderer_stdin.contains("audio_bands"),
            "an ungranted wallpaper received audio: {renderer_stdin}"
        );
        runtime.stop_all(false);
        runtime.led.finish_shutdown();
        fs::remove_dir_all(root).ok();
    }

    /// The global audio-response setting sits above every grant: while it
    /// is off the daemon's capture (still running for LED sync) reaches the
    /// LED worker and NO renderer — even a wallpaper holding the audio
    /// grant, whoever produced the frame — and nothing counts as a grant
    /// drop. Turned back on, the granted wallpaper receives the frames.
    /// (Replaces the C2 R2 rule keyed on `--audio-capture`.)
    #[test]
    fn audio_response_setting_off_keeps_capture_from_a_granted_wallpaper() {
        use kwe_led_protocol::Control;
        let root = temporary_directory("led-capture-flag");
        let (mut runtime, led_worker) = led_runtime(
            &root,
            "exec cat > \"$HOME/stdin.txt\"",
            &connected_recording_body(),
        );
        assert!(!runtime.set_audio_response(false).unwrap());
        for _ in 0..50 {
            runtime.sync_led();
            if runtime.led.running_pid().is_some() {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        let home = promote_test_renderer(&mut runtime);
        runtime
            .grant_store
            .set(
                "431960-123",
                GrantPatch {
                    audio: Some(true),
                    ..GrantPatch::default()
                },
            )
            .unwrap();
        runtime.sync_led();
        let generation = runtime.display_generation;
        let frame = AudioFrame::new(generation, vec![0.5; 32], vec![0.5; 32]).unwrap();
        let renderer_audio = |runtime: &mut SupervisorRuntime| {
            for _ in 0..20 {
                runtime.service_active_input();
                thread::sleep(Duration::from_millis(10));
            }
            fs::read_to_string(home.join("stdin.txt"))
                .unwrap_or_default()
                .lines()
                .filter(|line| line.contains("audio_bands"))
                .count()
        };

        // Setting off: the LED worker gets every frame, the granted
        // renderer none, and nothing counts as a grant drop.
        let before = led_stdin(&led_worker, 1).len();
        for _ in 0..3 {
            let status = runtime
                .forward_audio_frame_from(generation, frame.clone(), true)
                .unwrap();
            assert_eq!(status.audio_grant_dropped, 0);
        }
        let lines = led_stdin(&led_worker, before + 3);
        assert!(
            lines[before..]
                .iter()
                .filter(|line| matches!(line, Control::Audio(_)))
                .count()
                >= 3,
            "{lines:?}"
        );
        assert_eq!(
            renderer_audio(&mut runtime),
            0,
            "a granted wallpaper heard the system with audio response off"
        );
        // Another caller's frame is held back by the setting as well.
        runtime
            .forward_audio_frame_from(generation, frame.clone(), false)
            .unwrap();
        assert_eq!(renderer_audio(&mut runtime), 0, "external producer");
        // Setting on: the granted wallpaper receives the capture.
        assert!(runtime.set_audio_response(true).unwrap());
        runtime
            .forward_audio_frame_from(generation, frame.clone(), true)
            .unwrap();
        assert_eq!(renderer_audio(&mut runtime), 1, "setting on: delivered");
        runtime.stop_all(false);
        runtime.led.finish_shutdown();
        fs::remove_dir_all(root).ok();
    }

    /// Review fixes C2 (N4): a user who turned LED sync off and whose `led`
    /// record later fails to load (here: a mode an older daemon does not
    /// know) keeps LED sync off — no worker is ever spawned.
    #[test]
    fn a_broken_led_record_with_sync_off_never_spawns_the_worker() {
        let root = temporary_directory("led-broken-off");
        fs::create_dir_all(root.join("state")).unwrap();
        fs::write(
            root.join("state").join("settings-v1.json"),
            br#"{"schema_version":1,"led":{"enabled":false,"mode":"aurora","rate_hz":60}}"#,
        )
        .unwrap();
        let (mut runtime, led_worker) = led_runtime(
            &root,
            "exec cat > /dev/null",
            crate::led::tests::RECORDING_BODY,
        );
        for _ in 0..30 {
            runtime.sync_led();
            thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(runtime.led.running_pid(), None, "no device takeover");
        assert_eq!(runtime.led.status().state, "disabled");
        assert!(
            !PathBuf::from(format!("{}.argv", led_worker.display())).exists(),
            "the worker never ran"
        );
        fs::remove_dir_all(root).ok();
    }
}
