//! Gamepad capture via gilrs, mapped to the DSCore joystick JSON.
//!
//! 轴序与 `axisTypes` 对齐 WPILib `XboxController` 与 `Sources/DSCore/XInputAxisOrder.swift`
//! （Issue #710）：`[LeftX, LeftY, LeftTrigger, RightTrigger, RightX, RightY]`，
//! `axisTypes = [0, 1, 2, 3, 0, 1]`，Y 族轴按 FRC 约定翻转（向上 = -1）。
#![allow(non_snake_case)] // JSON keys must match the Swift JoystickInput decoding
use gilrs::{Axis, Button, Gilrs};
use serde::Serialize;

/// FRC / WPILib `XboxController` 标准轴类型表（与 `DSModel.swift` 对应）：
/// `[LeftX(0), LeftY(1), LeftTrigger(2), RightTrigger(3), RightX(0), RightY(1)]`。
pub const XINPUT_AXIS_TYPES: [u8; 6] = [0, 1, 2, 3, 0, 1];

/// gilrs 读出的原始 Xbox 六轴值（gilrs 约定：Y 轴向上为 +1）。
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct RawXboxAxes {
    pub left_x: f32,
    pub left_y: f32,
    pub left_trigger: f32,
    pub right_trigger: f32,
    pub right_x: f32,
    pub right_y: f32,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Joystick {
    pub axes: Vec<f32>,
    pub buttons: u64,
    pub buttonCount: i32,
    pub povs: Vec<i16>,
    pub isXbox: bool,
    pub r#type: i8,
    pub name: String,
    pub axisTypes: Vec<u8>,
    pub povCount: i32,
}

/// 将 gilrs 原始 Xbox 轴值重排并翻转 Y 族符号为 FRC 标准 XInput 六轴序：
/// `[LeftX, LeftY, LeftTrigger, RightTrigger, RightX, RightY]`（Y 轴向上 = -1）。
pub fn map_xinput_axes(raw: RawXboxAxes) -> [f32; 6] {
    let negate_y = |value: f32| if value == 0.0 { 0.0 } else { -value };
    [
        raw.left_x,
        negate_y(raw.left_y),
        raw.left_trigger,
        raw.right_trigger,
        raw.right_x,
        negate_y(raw.right_y),
    ]
}

/// 按 FRC XInput 布局构造一只手柄快照（供 `Gamepads::snapshot` 与单元测试共用）。
pub fn build_xinput_joystick(name: String, raw_axes: RawXboxAxes, buttons: u64, dpad: i16) -> Joystick {
    Joystick {
        axes: map_xinput_axes(raw_axes).to_vec(),
        buttons,
        buttonCount: 11,
        povs: vec![dpad],
        isXbox: true,
        r#type: 1,
        name,
        axisTypes: XINPUT_AXIS_TYPES.to_vec(),
        povCount: 1,
    }
}

pub struct Gamepads {
    gilrs: Option<Gilrs>,
}

impl Gamepads {
    pub fn new() -> Self {
        match Gilrs::new() {
            Ok(gilrs) => {
                log(&format!("gamepads: {} connected", gilrs.gamepads().count()));
                Self { gilrs: Some(gilrs) }
            }
            Err(e) => {
                log(&format!("gamepads: gilrs unavailable ({e})"));
                Self { gilrs: None }
            }
        }
    }

    /// One 20 ms tick: drain hotplug events, then read the current state of every gamepad.
    pub fn snapshot(&mut self) -> String {
        let Some(gilrs) = self.gilrs.as_mut() else { return "[]".to_string() };
        while gilrs.next_event().is_some() {}
        let mut sticks: Vec<Joystick> = Vec::new();
        for (_id, pad) in gilrs.gamepads() {
            if !pad.is_connected() {
                continue;
            }
            let mut buttons: u64 = 0;
            // NI DS XInput convention: 1=A 2=B 3=X 4=Y 5=LB 6=RB 7=Back 8=Start 9=L3 10=R3 11=Guide
            for (bit, button) in [
                Button::South,
                Button::East,
                Button::West,
                Button::North,
                Button::LeftTrigger,
                Button::RightTrigger,
                Button::Select,
                Button::Start,
                Button::LeftThumb,
                Button::RightThumb,
                Button::Mode,
            ]
            .iter()
            .enumerate()
            {
                if pad.is_pressed(*button) {
                    buttons |= 1u64 << bit;
                }
            }
            let dpad = pov_from_dpad(&pad);
            let raw_axes = RawXboxAxes {
                left_x: pad.value(Axis::LeftStickX),
                left_y: pad.value(Axis::LeftStickY),
                left_trigger: trigger_value(&pad, Button::LeftTrigger2, Axis::LeftZ),
                right_trigger: trigger_value(&pad, Button::RightTrigger2, Axis::RightZ),
                right_x: pad.value(Axis::RightStickX),
                right_y: pad.value(Axis::RightStickY),
            };
            sticks.push(build_xinput_joystick(pad.name().to_string(), raw_axes, buttons, dpad));
        }
        serde_json::to_string(&sticks).unwrap_or_else(|_| "[]".into())
    }
}

/// 读取扳机模拟量：SDL GameControllerDB 映射的手柄把左右扳机放在 `Button::LeftTrigger2` /
/// `RightTrigger2` 的模拟值上；未经该映射的设备回退到 `Axis::LeftZ` / `Axis::RightZ`。
fn trigger_value(pad: &gilrs::Gamepad, button: Button, axis: Axis) -> f32 {
    if let Some(data) = pad.button_data(button) {
        data.value()
    } else {
        pad.value(axis)
    }
}

fn pov_from_dpad(pad: &gilrs::Gamepad) -> i16 {
    let pressed = |b: Button| pad.is_pressed(b);
    let up = pressed(Button::DPadUp);
    let down = pressed(Button::DPadDown);
    let left = pressed(Button::DPadLeft);
    let right = pressed(Button::DPadRight);
    match (up, down, left, right) {
        (true, _, false, false) => 0,
        (true, _, _, true) => 45,
        (_, _, false, true) => 90,
        (_, true, _, true) => 135,
        (_, true, false, false) => 180,
        (_, true, true, _) => 225,
        (true, _, true, _) => 315,
        (_, _, true, false) => 270,
        _ => -1,
    }
}

fn log(message: &str) {
    eprintln!("{message}");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn xinput_axes_follow_frc_wpilib_standard_order() {
        let raw = RawXboxAxes {
            left_x: 0.11,
            left_y: 0.22,
            left_trigger: 0.33,
            right_trigger: 0.44,
            right_x: 0.55,
            right_y: -0.66,
        };
        let mapped = map_xinput_axes(raw);
        assert_eq!(mapped, [0.11, -0.22, 0.33, 0.44, 0.55, 0.66]);
        // 零值 Y 轴不产生负零（避免无意义 JSON 串抖动）
        let zero = map_xinput_axes(RawXboxAxes::default());
        assert_eq!(zero, [0.0; 6]);
        assert!(!zero[1].is_sign_negative());
        assert!(!zero[5].is_sign_negative());
    }

    #[test]
    fn xinput_joystick_descriptor_uses_frc_axis_types() {
        let stick = build_xinput_joystick(
            "Xbox Controller".into(),
            RawXboxAxes {
                left_x: 0.25,
                left_y: 0.5,
                left_trigger: 0.75,
                right_trigger: 1.0,
                right_x: -0.5,
                right_y: -1.0,
            },
            0b101,
            90,
        );
        assert_eq!(stick.axes, vec![0.25, -0.5, 0.75, 1.0, -0.5, 1.0]);
        assert_eq!(stick.axisTypes, vec![0, 1, 2, 3, 0, 1]);
        assert!(stick.isXbox);
        assert_eq!(stick.r#type, 1);
        assert_eq!(stick.buttonCount, 11);
        assert_eq!(stick.povs, vec![90]);
        assert_eq!(stick.povCount, 1);
    }
}
