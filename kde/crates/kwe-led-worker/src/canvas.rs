// SPDX-License-Identifier: GPL-3.0-or-later
//! Reads the lighting canvas file named by `led_canvas` (contract:
//! `docs/LED_PROTOCOL_V1.md` §Canvas file). Same file discipline as the
//! frame reader: `O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`, regular files
//! only, bounded read, descriptor closed before returning. Runs once per
//! `led_canvas` line, never per tick.

use std::fs::OpenOptions;
use std::io::{self, Read};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

use kwe_led_protocol::{Canvas, MAX_CANVAS_FILE_BYTES, decode_canvas_file};

/// Reads and decodes the canvas at `path`; the error is a short text for
/// status `canvas.error`.
pub fn read_canvas_file(path: &Path) -> Result<Canvas, String> {
    let file = match OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_NOCTTY)
        .open(path)
    {
        Ok(f) => f,
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            return Err("canvas file: not found".into());
        }
        Err(e) if e.raw_os_error() == Some(libc::ELOOP) => {
            return Err("canvas file: symlink".into());
        }
        Err(_) => return Err("canvas file: open failed".into()),
    };
    let meta = file
        .metadata()
        .map_err(|_| "canvas file: stat failed".to_string())?;
    if !meta.is_file() {
        return Err("canvas file: not a regular file".into());
    }
    if meta.len() > MAX_CANVAS_FILE_BYTES as u64 {
        return Err(format!("canvas file exceeds {MAX_CANVAS_FILE_BYTES} bytes"));
    }
    let mut bytes = Vec::with_capacity(meta.len() as usize);
    file.take(MAX_CANVAS_FILE_BYTES as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| "canvas file: read failed".to_string())?;
    decode_canvas_file(&bytes).map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir() -> PathBuf {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let d = std::env::temp_dir().join(format!("kwe-led-canvas-{}-{nonce}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn reads_valid_files_and_reports_every_failure() {
        let dir = temp_dir();
        let good = dir.join("c.json");
        std::fs::write(&good, br#"{"version":1,"placements":[]}"#).unwrap();
        assert!(read_canvas_file(&good).unwrap().is_empty());
        // Zone names (display only) decode and change no mapping.
        let named = dir.join("named.json");
        std::fs::write(
            &named,
            br#"{"version":1,"placements":[{"device":"0123456789abcdef","zone":0,"zone_name":"Channel A1","x":0,"y":0,"w":1,"h":0.1}],"zone_names":[{"device":"0123456789abcdef","zone":0,"zone_name":"Channel A1","name":"Case front"}]}"#,
        )
        .unwrap();
        let canvas = read_canvas_file(&named).unwrap();
        assert_eq!(canvas.placements.len(), 1);
        assert_eq!(canvas.zone_names[0].name, "Case front");

        assert_eq!(
            read_canvas_file(&dir.join("missing")).unwrap_err(),
            "canvas file: not found"
        );
        let link = dir.join("link.json");
        std::os::unix::fs::symlink(&good, &link).unwrap();
        assert_eq!(read_canvas_file(&link).unwrap_err(), "canvas file: symlink");
        assert_eq!(
            read_canvas_file(&dir).unwrap_err(),
            "canvas file: not a regular file"
        );
        let big = dir.join("big.json");
        std::fs::write(&big, vec![b' '; MAX_CANVAS_FILE_BYTES + 1]).unwrap();
        assert!(read_canvas_file(&big).unwrap_err().contains("exceeds"));
        let bad = dir.join("bad.json");
        std::fs::write(&bad, br#"{"version":2,"placements":[]}"#).unwrap();
        assert!(read_canvas_file(&bad).unwrap_err().contains("version 2"));
        std::fs::remove_dir_all(dir).ok();
    }
}
