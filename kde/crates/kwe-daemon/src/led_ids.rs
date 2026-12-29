// SPDX-License-Identifier: GPL-3.0-or-later
//! Moves stored device ids to the current `kwe_led_protocol::device_id`.
//!
//! Until the id of a serial-less device stopped following its
//! `/dev/hidrawN` number, a replug or reboot gave such a device a new id:
//! its canvas placements went stale and a disabled device came back
//! enabled. Ids written under that derivation are still in
//! `led-canvas-v1.json`, `led.disabled_devices` and `led.white_devices`. Once the worker reports
//! its inventory, a stored id that no live device has and that is a legacy
//! id of a live device (`is_legacy_device_id`) is replaced by that device's
//! id. Only ever driven by a live device, so an id whose device is not
//! connected is left alone until it is.

use kwe_led_protocol::{Canvas, DeviceInfo, is_legacy_device_id};

/// The current id for stored id `id`: `None` when a live device has `id`
/// (nothing to do) or no live device ever had it.
fn current_id<'a>(id: &str, devices: &'a [DeviceInfo]) -> Option<&'a str> {
    if devices.iter().any(|d| d.id == id) {
        return None;
    }
    devices
        .iter()
        .find(|d| is_legacy_device_id(id, &d.name, &d.vendor, &d.serial, &d.location))
        .map(|d| d.id.as_str())
}

/// The canvas with legacy ids replaced, or `None` when nothing changes. A
/// legacy id is left as it is when the canvas already places (or, for zone
/// names, names) something under the current id: the user has redone it
/// and the two must not be merged.
pub fn migrate_canvas(canvas: &Canvas, devices: &[DeviceInfo]) -> Option<Canvas> {
    let mut next = canvas.clone();
    for p in &mut next.placements {
        if let Some(id) = current_id(&p.device, devices)
            && !canvas.placements.iter().any(|q| q.device == id)
        {
            p.device = id.to_owned();
        }
    }
    for n in &mut next.zone_names {
        if let Some(id) = current_id(&n.device, devices)
            && !canvas.zone_names.iter().any(|m| m.device == id)
        {
            n.device = id.to_owned();
        }
    }
    (next != *canvas).then_some(next)
}

/// A stored id list (`disabled_devices`, `white_devices`) with legacy ids
/// replaced (order kept, no duplicates), or `None` when nothing changes.
pub fn migrate_ids(ids: &[String], devices: &[DeviceInfo]) -> Option<Vec<String>> {
    let mut next: Vec<String> = Vec::with_capacity(ids.len());
    for id in ids {
        let id = current_id(id, devices).unwrap_or(id);
        if !next.iter().any(|seen| seen == id) {
            next.push(id.to_owned());
        }
    }
    (next != ids).then_some(next)
}

#[cfg(test)]
mod tests {
    use super::*;
    use kwe_led_protocol::{Layout, Placement, ZoneName, device_id, device_key_hash};

    fn device(name: &str, serial: &str, location: &str) -> DeviceInfo {
        DeviceInfo {
            id: device_id(name, "V", serial, location),
            name: name.into(),
            vendor: "V".into(),
            serial: serial.into(),
            location: location.into(),
            kind: 5,
            leds: 1,
            enabled: true,
            controlled: true,
            white: false,
            zones: Vec::new(),
            zones_truncated: false,
        }
    }

    fn placement(device: &str, zone: u32) -> Placement {
        Placement {
            device: device.into(),
            zone,
            zone_name: "Keyboard".into(),
            label: String::new(),
            first: 0,
            count: 0,
            x: 0.0,
            y: 0.0,
            w: 0.5,
            h: 0.5,
            rotation: 0,
            reverse: false,
            layout: Layout::Auto,
        }
    }

    #[test]
    fn legacy_ids_follow_the_live_device() {
        // Stored while the keyboard was hidraw21; it is hidraw1 now.
        let old = device_key_hash("Kbd", "V", "", "HID: /dev/hidraw21");
        let kbd = device("Kbd", "", "HID: /dev/hidraw1");
        let hub = device("Hub", "SN", "HID: /dev/hidraw6");
        let gone = device_key_hash("Other", "V", "", "HID: /dev/hidraw3");
        let devices = [hub.clone(), kbd.clone()];
        assert_ne!(old, kbd.id);

        let canvas = Canvas {
            version: 1,
            placements: vec![
                placement(&old, 0),
                placement(&hub.id, 0),
                placement(&gone, 0),
            ],
            zone_names: vec![ZoneName {
                device: old.clone(),
                zone: 0,
                zone_name: "Keyboard".into(),
                name: "Desk".into(),
            }],
        };
        let next = migrate_canvas(&canvas, &devices).expect("changed");
        assert_eq!(next.placements[0].device, kbd.id);
        assert_eq!(next.placements[1], canvas.placements[1]);
        assert_eq!(next.placements[2].device, gone, "device not connected");
        assert_eq!(next.zone_names[0].device, kbd.id);
        // Settled: a second pass changes nothing.
        assert_eq!(migrate_canvas(&next, &devices), None);
        // No inventory, nothing to go by.
        assert_eq!(migrate_canvas(&canvas, &[]), None);

        // Already placed again under the current id: the old one stays.
        let redone = Canvas {
            version: 1,
            placements: vec![placement(&old, 0), placement(&kbd.id, 0)],
            zone_names: Vec::new(),
        };
        assert_eq!(migrate_canvas(&redone, &devices), None);

        let disabled = vec![old.clone(), hub.id.clone(), kbd.id.clone(), gone.clone()];
        assert_eq!(
            migrate_ids(&disabled, &devices),
            Some(vec![kbd.id.clone(), hub.id.clone(), gone.clone()])
        );
        assert_eq!(migrate_ids(&[hub.id.clone(), gone], &devices), None);
    }
}
