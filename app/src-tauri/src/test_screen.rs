#[cfg(not(target_os = "macos"))]
use tauri::WebviewWindow;

#[cfg(target_os = "macos")]
mod imp {
    use std::ffi::{c_char, c_void, CStr, CString};
    use tauri::WebviewWindow;

    type Object = *mut c_void;
    type Selector = *const c_void;

    #[repr(C)]
    #[derive(Clone, Copy, Debug)]
    struct Point {
        x: f64,
        y: f64,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Debug)]
    struct Size {
        width: f64,
        height: f64,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Debug)]
    struct Rect {
        origin: Point,
        size: Size,
    }

    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        fn CGDisplayBounds(display: u32) -> Rect;
        fn CGDisplayIsBuiltin(display: u32) -> i32;
    }

    #[link(name = "AppKit", kind = "framework")]
    extern "C" {
        static NSApp: Object;
    }

    extern "C" {
        fn objc_getClass(name: *const c_char) -> Object;
        fn sel_registerName(name: *const c_char) -> Selector;
        fn objc_msgSend(receiver: Object, selector: Selector) -> i64;
    }

    unsafe fn selector(name: &str) -> Selector {
        let name = CString::new(name).expect("Objective-C selector without NUL");
        sel_registerName(name.as_ptr())
    }

    unsafe fn class(name: &str) -> Object {
        let name = CString::new(name).expect("Objective-C class without NUL");
        objc_getClass(name.as_ptr())
    }

    unsafe fn send0(receiver: Object, selector: Selector) -> Object {
        let function: unsafe extern "C" fn(Object, Selector) -> Object =
            std::mem::transmute(objc_msgSend as *const ());
        function(receiver, selector)
    }

    unsafe fn send1(receiver: Object, selector: Selector, argument: Object) -> Object {
        let function: unsafe extern "C" fn(Object, Selector, Object) -> Object =
            std::mem::transmute(objc_msgSend as *const ());
        function(receiver, selector, argument)
    }

    unsafe fn send_index(receiver: Object, selector: Selector, index: usize) -> Object {
        let function: unsafe extern "C" fn(Object, Selector, usize) -> Object =
            std::mem::transmute(objc_msgSend as *const ());
        function(receiver, selector, index)
    }

    unsafe fn send_usize(receiver: Object, selector: Selector) -> usize {
        let function: unsafe extern "C" fn(Object, Selector) -> usize =
            std::mem::transmute(objc_msgSend as *const ());
        function(receiver, selector)
    }

    unsafe fn send_u64(receiver: Object, selector: Selector) -> u64 {
        let function: unsafe extern "C" fn(Object, Selector) -> u64 =
            std::mem::transmute(objc_msgSend as *const ());
        function(receiver, selector)
    }

    unsafe fn send_i64(receiver: Object, selector: Selector, argument: i64) -> bool {
        let function: unsafe extern "C" fn(Object, Selector, i64) -> bool =
            std::mem::transmute(objc_msgSend as *const ());
        function(receiver, selector, argument)
    }

    unsafe fn send_point(receiver: Object, selector: Selector, point: Point) {
        let function: unsafe extern "C" fn(Object, Selector, Point) =
            std::mem::transmute(objc_msgSend as *const ());
        function(receiver, selector, point);
    }

    unsafe fn ns_string(value: &str) -> Object {
        let value = CString::new(value).expect("NSString without NUL");
        send1(class("NSString"), selector("stringWithUTF8String:"), value.as_ptr() as Object)
    }

    unsafe fn screen_id(screen: Object) -> Result<u32, String> {
        if screen.is_null() {
            return Err("window has no NSScreen".into());
        }
        let description = send0(screen, selector("deviceDescription"));
        let number = send1(description, selector("objectForKey:"), ns_string("NSScreenNumber"));
        if number.is_null() {
            return Err("NSScreen has no display number".into());
        }
        Ok(send_u64(number, selector("unsignedIntegerValue")) as u32)
    }

    unsafe fn screen_name(screen: Object) -> String {
        let name = send0(screen, selector("localizedName"));
        if name.is_null() {
            return "unknown".into();
        }
        let utf8 = send0(name, selector("UTF8String"));
        if utf8.is_null() {
            return "unknown".into();
        }
        CStr::from_ptr(utf8 as *const c_char).to_string_lossy().into_owned()
    }

    /// 目标屏（开盖 = 内建屏；合盖 = 主屏）的左上角，用于窗口首次显示前就定位过去。
    pub fn target_origin() -> Result<(f64, f64), String> {
        let (_, bounds) = target_display()?;
        Ok((bounds.origin.x, bounds.origin.y))
    }

    fn target_display() -> Result<(u32, Rect), String> {
        unsafe {
            let screens = send0(class("NSScreen"), selector("screens"));
            if screens.is_null() {
                return Err("NSScreen.screens is unavailable".into());
            }
            let count = send_usize(screens, selector("count"));
            let mut first: Option<(u32, Rect)> = None;
            for index in 0..count {
                let screen = send_index(screens, selector("objectAtIndex:"), index);
                let id = screen_id(screen)?;
                if index == 0 {
                    first = Some((id, CGDisplayBounds(id)));
                }
                if CGDisplayIsBuiltin(id) != 0 {
                    return Ok((id, CGDisplayBounds(id)));
                }
            }
            first.ok_or_else(|| "no target NSScreen".into())
        }
    }

    pub fn place_and_verify(window: &WebviewWindow) -> Result<String, String> {
        let ns_window = window.ns_window().map_err(|error| error.to_string())?;
        unsafe {
            let screens = send0(class("NSScreen"), selector("screens"));
            if screens.is_null() {
                return Err("NSScreen.screens is unavailable".into());
            }
            let count = send_usize(screens, selector("count"));
            let mut first_screen = std::ptr::null_mut();
            let mut first_id = 0;
            let mut target_screen = std::ptr::null_mut();
            let mut target_id = 0;
            for index in 0..count {
                let screen = send_index(screens, selector("objectAtIndex:"), index);
                let id = screen_id(screen)?;
                if index == 0 {
                    first_screen = screen;
                    first_id = id;
                }
                if CGDisplayIsBuiltin(id) != 0 {
                    target_screen = screen;
                    target_id = id;
                    break;
                }
            }
            if target_screen.is_null() {
                target_screen = first_screen;
                target_id = first_id;
            }
            if target_screen.is_null() {
                return Err("no target NSScreen".into());
            }
            let bounds = CGDisplayBounds(target_id);
            send_point(ns_window, selector("setFrameOrigin:"), bounds.origin);
            let actual_id = screen_id(send0(ns_window, selector("screen")))?;
            if actual_id != target_id {
                return Err(format!("expected display {target_id}, got {actual_id}"));
            }
            let target_name = screen_name(target_screen);
            let built_in = CGDisplayIsBuiltin(target_id) != 0;
            Ok(format!("MDS_REFERENCE: window screen \"{target_name}\" id={target_id} built_in={built_in} bounds={bounds:?}"))
        }
    }

    /// 仅限测试模式（WindowMode::Smoke）：设为 prohibited 策略，从系统层禁止测试进程激活应用或抢占前台焦点。
    /// 生产模式（WindowMode::Normal）绝不调用。
    pub fn prepare_non_activating_test_app() {
        unsafe {
            if !NSApp.is_null() {
                // NSApplicationActivationPolicyProhibited = 2
                let _ = send_i64(NSApp, selector("setActivationPolicy:"), 2);
            }
        }
    }

    /// 仅限测试模式：放置并核对目标屏后，以 `orderFront:`（不激活、不成为 key 窗口）显示窗口，
    /// 显示后再次回读实际屏幕 ID，确认开盖时仍在内建屏（合盖时仍在主屏）。
    pub fn show_window_without_activating(window: &WebviewWindow) -> Result<String, String> {
        prepare_non_activating_test_app();
        let placement = place_and_verify(window)?;
        let ns_window = window.ns_window().map_err(|error| error.to_string())?;
        unsafe {
            let _ = send1(ns_window, selector("orderFront:"), std::ptr::null_mut());
            let (expected_id, _) = target_display()?;
            let actual_id = screen_id(send0(ns_window, selector("screen")))?;
            if actual_id != expected_id {
                let _ = send1(ns_window, selector("orderOut:"), std::ptr::null_mut());
                return Err(format!("after orderFront expected display {expected_id}, got {actual_id}"));
            }
        }
        Ok(placement)
    }

    /// 仅限测试模式：测试结束或暂不需要 WKWebView 渲染时立即隐藏窗口。
    pub fn hide_window(window: &WebviewWindow) {
        if let Ok(ns_window) = window.ns_window() {
            unsafe {
                let _ = send1(ns_window, selector("orderOut:"), std::ptr::null_mut());
            }
        }
    }
}

#[cfg(target_os = "macos")]
pub use imp::{hide_window, place_and_verify, prepare_non_activating_test_app, show_window_without_activating, target_origin};

#[cfg(not(target_os = "macos"))]
pub fn prepare_non_activating_test_app() {}

#[cfg(not(target_os = "macos"))]
pub fn show_window_without_activating(window: &WebviewWindow) -> Result<String, String> {
    let placement = place_and_verify(window)?;
    window.show().map_err(|error| error.to_string())?;
    Ok(placement)
}

#[cfg(not(target_os = "macos"))]
pub fn hide_window(window: &WebviewWindow) {
    let _ = window.hide();
}

#[cfg(not(target_os = "macos"))]
pub fn target_origin() -> Result<(f64, f64), String> {
    // 调用方须在主线程；这里拿不到 AppHandle，按惯例用主屏原点 (0, 0)
    Ok((0.0, 0.0))
}

#[cfg(not(target_os = "macos"))]
pub fn place_and_verify(window: &WebviewWindow) -> Result<String, String> {
    let primary = window.primary_monitor().ok().flatten().ok_or("no primary monitor")?;
    let origin = primary.position().clone();
    let name = primary.name().map_or("unknown", String::as_str);
    window.set_position(origin.clone()).map_err(|error| error.to_string())?;
    let actual_origin = window.current_monitor().ok().flatten().map(|m| m.position().clone());
    if actual_origin.as_ref() != Some(&origin) {
        return Err(format!("expected monitor at {origin:?}, got {actual_origin:?}"));
    }
    Ok(format!("MDS_REFERENCE: window screen \"{name}\" at {origin:?}"))
}
