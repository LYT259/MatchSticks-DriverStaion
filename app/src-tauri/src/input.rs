//! Gamepad capture via gilrs, mapped to the DSCore joystick JSON (Xbox-style layout for now).
//! Device-specific mappings (DireWolf 4, F310, Attack3, Extreme 3D Pro) are refined in the
//! Phase 0 risk validation against DSCore's GamepadProfile golden samples.
#![allow(non_snake_case)] // JSON keys must match the Swift JoystickInput decoding
use gilrs::{Axis, Button, Gilrs};
use serde::Serialize;

#[derive(Serialize)]
struct Joystick {
    axes: Vec<f32>,
    buttons: u64,
    buttonCount: i32,
    povs: Vec<i16>,
    isXbox: bool,
    r#type: i8,
    name: String,
    axisTypes: Vec<u8>,
    povCount: i32,
}

pub struct Gamepads {
    gilrs: Option<Gilrs>,
}

impl Gamepads {
    pub fn new() -> Self {
        match Gilrs::new() {
            Ok(gilrs) => { log(&format!("gamepads: {} connected", gilrs.gamepads().count())); Self { gilrs: Some(gilrs) } }
            Err(e) => { log(&format!("gamepads: gilrs unavailable ({e})")); Self { gilrs: None } }
        }
    }

    /// One 20 ms tick: drain hotplug events, then read the current state of every gamepad.
    /// Returns the joystick JSON array and the number of connected gamepads (for the status bar).
    pub fn snapshot(&mut self) -> (String, usize) {
        let Some(gilrs) = self.gilrs.as_mut() else { return ("[]".to_string(), 0) };
        while gilrs.next_event().is_some() {}
        let mut sticks: Vec<Joystick> = Vec::new();
        for (_id, pad) in gilrs.gamepads() {
            if !pad.is_connected() { continue; }
            let mut buttons: u64 = 0;
            // NI DS XInput convention: 1=A 2=B 3=X 4=Y 5=LB 6=RB 7=Back 8=Start 9=L3 10=R3 11=Guide
            for (bit, button) in [
                Button::South, Button::East, Button::West, Button::North, Button::LeftTrigger,
                Button::RightTrigger, Button::Select, Button::Start, Button::LeftThumb, Button::RightThumb, Button::Mode,
            ].iter().enumerate() {
                if pad.is_pressed(*button) { buttons |= 1u64 << bit; }
            }
            let dpad = pov_from_dpad(&pad);
            let axes = vec![
                pad.value(Axis::LeftStickX), -pad.value(Axis::LeftStickY),
                pad.value(Axis::RightStickX), -pad.value(Axis::RightStickY),
                pad.value(Axis::LeftZ), pad.value(Axis::RightZ),
            ];
            let name = pad.name().to_string();
            sticks.push(Joystick {
                axes, buttons, buttonCount: 11, povs: vec![dpad],
                isXbox: true, r#type: 1, name,
                axisTypes: vec![0, 1, 2, 5, 4, 4], povCount: 1,
            });
        }
        let count = sticks.len();
        (serde_json::to_string(&sticks).unwrap_or_else(|_| "[]".into()), count)
    }
}

fn pov_from_dpad(pad: &gilrs::Gamepad) -> i16 {
    let pressed = |b: Button| pad.is_pressed(b);
    let up = pressed(Button::DPadUp); let down = pressed(Button::DPadDown);
    let left = pressed(Button::DPadLeft); let right = pressed(Button::DPadRight);
    match (up, down, left, right) {
        (true, _, false, false) => 0, (true, _, _, true) => 45, (_, _, false, true) => 90,
        (_, true, _, true) => 135, (_, true, false, false) => 180, (_, true, true, _) => 225,
        (true, _, true, _) => 315, (_, _, true, false) => 270, _ => -1,
    }
}

fn log(message: &str) { eprintln!("{message}"); }
