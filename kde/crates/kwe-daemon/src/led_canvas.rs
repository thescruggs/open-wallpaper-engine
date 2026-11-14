// SPDX-License-Identifier: GPL-3.0-or-later
//! Lighting canvas C1b: the daemon's persisted canvas (where each OpenRGB
//! zone sits on the wallpaper frame; contract `docs/LED_PROTOCOL_V1.md`
//! §Canvas file, RPCs `docs/SUPERVISOR_API_V1.md` §Lighting canvas).
//!
//! Own file `led-canvas-v1.json` beside `settings-v1.json` in the private
//! state directory — deliberately not part of the `led` settings record:
//! it is up to 64 KiB, and the worker reads it itself from the path sent in
//! `led_canvas` (the 4096-byte stdin line cannot carry it). The file is
//! exactly `kwe_led_protocol::encode_canvas_file` output, written with the
//! shared atomic-write helper (0600 in the 0700 state directory), so the
//! worker decodes it with the same codec.
//!
//! On load a missing file is the empty canvas. An unreadable or invalid one
//! never stops the daemon: one `event=led_canvas.reset` line, the file is
//! quarantined (`led-canvas-v1.json.invalid-<unix>-<nanos>`, the settings
//! store's precedent, so a hand-edited canvas is kept for diagnosis) and
//! the canvas starts empty; the next `led.canvas.set` writes a fresh file.

use std::{
    fs::OpenOptions,
    io::Read,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
};

use anyhow::{Context, Result};
use kwe_led_protocol::{Canvas, MAX_CANVAS_FILE_BYTES, decode_canvas_file, encode_canvas_file};

use crate::persist::{atomic_write, quarantine_invalid_state};

/// File name of the canvas in the state directory.
pub const CANVAS_FILE: &str = "led-canvas-v1.json";

pub struct CanvasStore {
    path: PathBuf,
    canvas: Canvas,
}

impl CanvasStore {
    /// Loads `<directory>/led-canvas-v1.json` (the directory is the
    /// supervisor's already-verified private state directory). Never fails:
    /// a bad file is logged, quarantined and replaced by the empty canvas.
    pub fn open(directory: &Path) -> Self {
        let path = directory.join(CANVAS_FILE);
        // The worker needs an absolute path (`validate_canvas_path`); a
        // relative `--state-dir` is resolved against the daemon's cwd once.
        let path = std::path::absolute(&path).unwrap_or(path);
        let canvas = match load(&path) {
            Ok(canvas) => canvas.unwrap_or_default(),
            Err(error) => {
                let detail: String = format!("{error:#}").chars().take(200).collect();
                eprintln!("event=led_canvas.reset detail={detail:?}");
                quarantine_invalid_state(&path);
                Canvas::default()
            }
        };
        Self { path, canvas }
    }

    /// The effective (normalised) canvas; empty when none is stored.
    pub fn canvas(&self) -> &Canvas {
        &self.canvas
    }

    /// The path to send in `led_canvas`: the file while it holds at least
    /// one placement, `None` (= `led_canvas null`) for the empty canvas.
    pub fn worker_path(&self) -> Option<&Path> {
        (!self.canvas.is_empty()).then_some(self.path.as_path())
    }

    /// Validates, normalises and persists `canvas` atomically; the
    /// in-memory canvas changes only once the write succeeded. Returns the
    /// effective canvas. An empty canvas is persisted too (the file then
    /// says "nothing placed").
    pub fn set(&mut self, canvas: &Canvas) -> Result<Canvas> {
        let bytes = encode_canvas_file(canvas).map_err(|error| anyhow::anyhow!("{error}"))?;
        let effective =
            decode_canvas_file(&bytes).map_err(|error| anyhow::anyhow!("re-decode: {error}"))?;
        atomic_write(&self.path, &bytes)
            .with_context(|| format!("write {}", self.path.display()))?;
        self.canvas = effective.clone();
        Ok(effective)
    }
}

/// `Ok(None)` = no file; `Err` = present but unusable.
fn load(path: &Path) -> Result<Option<Canvas>> {
    let file = match OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW)
        .open(path)
    {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error).context("open"),
    };
    let metadata = file.metadata().context("metadata")?;
    if !metadata.is_file() || metadata.len() > MAX_CANVAS_FILE_BYTES as u64 {
        anyhow::bail!("not a regular file of at most {MAX_CANVAS_FILE_BYTES} bytes");
    }
    let mut bytes = Vec::with_capacity(metadata.len() as usize);
    file.take(MAX_CANVAS_FILE_BYTES as u64 + 1)
        .read_to_end(&mut bytes)
        .context("read")?;
    decode_canvas_file(&bytes)
        .map(Some)
        .map_err(|error| anyhow::anyhow!("{error}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use kwe_led_protocol::{Layout, Placement};
    use std::{fs, os::unix::fs::PermissionsExt};

    fn placement(zone: u32) -> Placement {
        Placement {
            device: "0123456789abcdef".into(),
            zone,
            zone_name: "Channel A1".into(),
            label: String::new(),
            first: 0,
            count: 0,
            x: 0.0,
            y: 0.0,
            w: 1.0,
            h: 0.1,
            rotation: 0,
            reverse: false,
            layout: Layout::Auto,
        }
    }

    fn directory(label: &str) -> PathBuf {
        let directory = std::env::temp_dir().join(format!(
            "kwe-canvas-{label}-{}-{}",
            std::process::id(),
            crate::persist::unix_nanos()
        ));
        fs::create_dir_all(&directory).unwrap();
        directory
    }

    fn invalid_siblings(directory: &Path) -> usize {
        fs::read_dir(directory)
            .unwrap()
            .filter_map(|entry| entry.ok())
            .filter(|entry| {
                entry
                    .file_name()
                    .to_string_lossy()
                    .starts_with("led-canvas-v1.json.invalid-")
            })
            .count()
    }

    #[test]
    fn missing_file_is_the_empty_canvas_and_sends_null() {
        let dir = directory("missing");
        let store = CanvasStore::open(&dir);
        assert_eq!(store.canvas(), &Canvas::default());
        assert!(store.worker_path().is_none());
        assert!(!dir.join(CANVAS_FILE).exists(), "open writes nothing");
        fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn set_persists_normalised_atomic_private_and_reloads() {
        let dir = directory("set");
        let mut store = CanvasStore::open(&dir);
        let mut overshoot = placement(1);
        overshoot.x = -0.0005;
        overshoot.w = 1.0005;
        // Two labelled parts of zone 2 (LEDs 0–6 and 7 to the end).
        let front = Placement {
            label: "Front Panel".into(),
            count: 7,
            ..placement(2)
        };
        let gpu = Placement {
            label: "Graphics Card Under".into(),
            first: 7,
            ..placement(2)
        };
        let canvas = Canvas {
            zone_names: Vec::new(),
            version: 1,
            placements: vec![placement(0), overshoot, front.clone(), gpu.clone()],
        };
        let effective = store.set(&canvas).unwrap();
        assert!(effective.placements[1].x >= 0.0, "normalised");
        assert_eq!(store.canvas(), &effective);
        let path = dir.join(CANVAS_FILE);
        assert_eq!(store.worker_path(), Some(path.as_path()));
        let bytes = fs::read(&path).unwrap();
        assert_eq!(bytes, encode_canvas_file(&effective).unwrap());
        let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        // No temp file left behind.
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 1);
        let reloaded = CanvasStore::open(&dir);
        assert_eq!(reloaded.canvas(), &effective);
        assert_eq!(&effective.placements[2..], &[front, gpu]);
        assert_eq!(reloaded.worker_path(), Some(path.as_path()));

        // Back to empty: persisted, worker told `null`.
        let empty = store.set(&Canvas::default()).unwrap();
        assert!(empty.is_empty());
        assert!(store.worker_path().is_none());
        assert!(CanvasStore::open(&dir).canvas().is_empty());
        fs::remove_dir_all(dir).ok();
    }

    /// A file written by release 18 (parts, no zone names) loads unchanged
    /// and is rewritten byte-identically; names are persisted and reloaded,
    /// and a names-only canvas tells the worker `null` (nothing placed).
    #[test]
    fn release_18_files_load_unchanged_and_zone_names_persist() {
        let dir = directory("r18");
        let release_18 = b"{\"version\":1,\"placements\":[{\"device\":\"0123456789abcdef\",\"zone\":0,\"zone_name\":\"Channel A1\",\"label\":\"Front Panel\",\"count\":7,\"x\":0.02,\"y\":0.1,\"w\":0.06,\"h\":0.6,\"rotation\":90,\"reverse\":false,\"layout\":\"line\"},{\"device\":\"0123456789abcdef\",\"zone\":0,\"zone_name\":\"Channel A1\",\"label\":\"Graphics Card Under\",\"first\":7,\"x\":0.25,\"y\":0.88,\"w\":0.5,\"h\":0.07,\"rotation\":0,\"reverse\":false,\"layout\":\"line\"}]}\n";
        fs::write(dir.join(CANVAS_FILE), release_18).unwrap();
        let mut store = CanvasStore::open(&dir);
        assert_eq!(store.canvas().placements.len(), 2);
        assert!(store.canvas().zone_names.is_empty());
        let same = store.canvas().clone();
        store.set(&same).unwrap();
        assert_eq!(
            fs::read(dir.join(CANVAS_FILE)).unwrap(),
            release_18.to_vec()
        );
        assert_eq!(invalid_siblings(&dir), 0);

        let mut named = same.clone();
        named.zone_names = vec![kwe_led_protocol::ZoneName {
            device: "0123456789abcdef".into(),
            zone: 0,
            zone_name: "Channel A1".into(),
            name: "Case front".into(),
        }];
        store.set(&named).unwrap();
        assert_eq!(CanvasStore::open(&dir).canvas(), &named);
        let names_only = Canvas {
            placements: Vec::new(),
            ..named
        };
        store.set(&names_only).unwrap();
        assert!(store.worker_path().is_none());
        assert_eq!(CanvasStore::open(&dir).canvas(), &names_only);
        fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn invalid_set_changes_nothing() {
        let dir = directory("invalid");
        let mut store = CanvasStore::open(&dir);
        let good = Canvas {
            zone_names: Vec::new(),
            version: 1,
            placements: vec![placement(0)],
        };
        store.set(&good).unwrap();
        let before = fs::read(dir.join(CANVAS_FILE)).unwrap();
        let mut bad = placement(1);
        bad.rotation = 45;
        let duplicate = Canvas {
            zone_names: Vec::new(),
            version: 1,
            placements: vec![placement(0), placement(0)],
        };
        let overlap = Canvas {
            zone_names: Vec::new(),
            version: 1,
            placements: vec![
                Placement {
                    count: 5,
                    ..placement(1)
                },
                Placement {
                    first: 4,
                    ..placement(1)
                },
            ],
        };
        for canvas in [
            Canvas {
                zone_names: Vec::new(),
                version: 1,
                placements: vec![placement(0), bad],
            },
            duplicate,
            overlap,
            Canvas {
                zone_names: Vec::new(),
                version: 2,
                placements: vec![],
            },
        ] {
            assert!(store.set(&canvas).is_err(), "{canvas:?}");
        }
        assert_eq!(store.canvas(), &good);
        assert_eq!(fs::read(dir.join(CANVAS_FILE)).unwrap(), before);
        fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn corrupt_or_oversized_file_is_quarantined_and_loads_empty() {
        for (label, bytes) in [
            ("garbage", b"not json".to_vec()),
            ("version", br#"{"version":2,"placements":[]}"#.to_vec()),
            (
                "bounds",
                br#"{"version":1,"placements":[{"device":"0123456789abcdef","zone":0,"zone_name":"","x":0.5,"y":0,"w":1,"h":1}]}"#.to_vec(),
            ),
            ("oversized", vec![b' '; MAX_CANVAS_FILE_BYTES + 1]),
        ] {
            let dir = directory(label);
            fs::write(dir.join(CANVAS_FILE), &bytes).unwrap();
            let mut store = CanvasStore::open(&dir);
            assert!(store.canvas().is_empty(), "{label}");
            assert!(store.worker_path().is_none(), "{label}");
            assert!(!dir.join(CANVAS_FILE).exists(), "{label}: moved aside");
            assert_eq!(invalid_siblings(&dir), 1, "{label}: kept for diagnosis");
            // The next set writes a fresh file.
            let canvas = Canvas {
                zone_names: Vec::new(),
                version: 1,
                placements: vec![placement(0)],
            };
            store.set(&canvas).unwrap();
            assert_eq!(CanvasStore::open(&dir).canvas(), &canvas, "{label}");
            fs::remove_dir_all(dir).ok();
        }
    }

    #[test]
    fn a_symlinked_canvas_file_is_not_followed() {
        let dir = directory("symlink");
        let target = dir.join("elsewhere.json");
        fs::write(&target, encode_canvas_file(&Canvas::default()).unwrap()).unwrap();
        std::os::unix::fs::symlink(&target, dir.join(CANVAS_FILE)).unwrap();
        let store = CanvasStore::open(&dir);
        assert!(store.canvas().is_empty());
        assert!(target.exists(), "the target is untouched");
        assert_eq!(invalid_siblings(&dir), 1);
        fs::remove_dir_all(dir).ok();
    }
}
