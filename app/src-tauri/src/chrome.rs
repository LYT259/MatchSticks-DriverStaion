//! Window chrome the web UI cannot do by itself: the stock macOS titlebar buttons and SF Symbols.
#![allow(unsafe_code)]

use tauri::{WebviewWindow, Window, WindowEvent};

#[derive(serde::Serialize)]
pub struct SymbolImage {
    /// `data:image/png;base64,…`: black on transparent, tinted by CSS.
    src: String,
    /// Size in points, the box SwiftUI gives the symbol.
    w: f64,
    h: f64,
}

/// Renders an SF Symbol at `size` points with the weight of the text beside it. `None` off macOS,
/// where the UI falls back to its drawn icons.
#[tauri::command]
pub fn symbol_image(name: String, size: f64, weight: Option<String>, scale: Option<f64>) -> Option<SymbolImage> {
    #[cfg(target_os = "macos")]
    { return mac::render_symbol(&name, size, weight.as_deref(), scale.unwrap_or(2.0)); }
    #[cfg(not(target_os = "macos"))]
    { let _ = (name, size, weight, scale); None }
}

/// Debug builds only: MDS_UI_THEME=light|dark pins the UI appearance for parity screenshots.
#[tauri::command]
pub fn appearance_override() -> Option<String> {
    #[cfg(debug_assertions)]
    { std::env::var("MDS_UI_THEME").ok().filter(|v| v == "light" || v == "dark") }
    #[cfg(not(debug_assertions))]
    { None }
}

/// Called once the main window exists.
pub fn apply(window: &WebviewWindow) {
    #[cfg(target_os = "macos")]
    {
        let ns_window = window.ns_window().ok();
        mac::place_traffic_lights(ns_window);
        // Debug builds only: put the window on the built-in display for screenshots. Same switch as the
        // SwiftUI app (AGENTS.md: test windows stay off the user's work display).
        #[cfg(debug_assertions)]
        {
            if let Ok(size) = std::env::var("MDS_WINDOW_SIZE") {
                let (w, h) = size.split_once('x').unwrap_or_default();
                if let (Ok(w), Ok(h)) = (w.parse::<u32>(), h.parse::<u32>()) {
                    let _ = window.set_size(tauri::PhysicalSize::new(w, h));
                }
            }
            if std::env::var("MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN").as_deref() == Ok("builtin") {
                if let Some(ptr) = ns_window { mac::place_on_builtin(ptr); }
            }
        }
    }
    #[cfg(not(target_os = "macos"))]
    { let _ = window; }
}

/// AppKit lays its titlebar buttons out again on some window events; put ours back afterwards.
pub fn keep(window: &Window, event: &WindowEvent) {
    #[cfg(target_os = "macos")]
    {
        use WindowEvent::*;
        match event {
            Resized(_) | Moved(_) | Focused(_) | ScaleFactorChanged { .. } | ThemeChanged(_) => {
                mac::place_traffic_lights(window.ns_window().ok());
            }
            _ => {}
        }
    }
    #[cfg(not(target_os = "macos"))]
    { let _ = (window, event); }
}

#[cfg(target_os = "macos")]
mod mac {
    use super::SymbolImage;
    use base64::Engine;
    use objc2_app_kit::{
        NSBitmapImageFileType, NSBitmapImageRep, NSFontWeightBold, NSFontWeightLight, NSFontWeightMedium,
        NSFontWeightRegular, NSFontWeightSemibold, NSImage, NSImageSymbolConfiguration, NSScreen, NSWindow, NSWindowButton,
    };
    use objc2_foundation::{NSDictionary, NSPoint, NSRect, NSSize, NSString};

    /// Frames of the stock titlebar buttons in the SwiftUI build (x, top inset, width, height, in
    /// points from the window's top-left corner). The window library hands them out for the newest
    /// SDK metrics instead: 32 pt titlebar, 23 pt pitch, 2 pt lower.
    const LIGHT_FRAMES: [(f64, f64, f64, f64); 3] = [(9.0, 6.0, 14.0, 16.0), (29.0, 6.0, 14.0, 16.0), (49.0, 6.0, 14.0, 16.0)];

    pub fn place_traffic_lights(window: Option<*mut std::ffi::c_void>) {
        let Some(ptr) = window else { return };
        let window = unsafe { &*ptr.cast::<NSWindow>() };
        let buttons = [NSWindowButton::CloseButton, NSWindowButton::MiniaturizeButton, NSWindowButton::ZoomButton]
            .map(|kind| window.standardWindowButton(kind));
        let debug = std::env::var_os("MDS_DEBUG_CHROME").is_some();
        for (i, button) in buttons.iter().enumerate() {
            let Some(button) = button else { continue };
            let bar = unsafe { button.superview() };
            let bar_frame = bar.as_ref().map(|v| v.frame()).unwrap_or_default();
            // Where the top edge of the titlebar view sits, in the window's coordinates.
            let bar_top = bar.as_ref()
                .and_then(|v| unsafe { v.superview() }.map(|container| (v, container)))
                .map(|(v, container)| container.frame().origin.y + v.frame().origin.y + v.frame().size.height)
                .unwrap_or_else(|| window.frame().size.height - bar_frame.size.height);
            let bar_bottom = bar_top - bar_frame.size.height;
            let (x, top, width, height) = LIGHT_FRAMES[i];
            let before = button.frame();
            button.setFrame(NSRect::new(NSPoint::new(x, bar_top - top - height - bar_bottom), NSSize::new(width, height)));
            if debug { eprintln!("MDS_CHROME: light {i} {before:?} -> {:?}", button.frame()); }
        }
    }

    /// Debug helper: centres the window in the built-in display, 40 pt below its menu bar.
    #[cfg(debug_assertions)]
    pub fn place_on_builtin(ptr: *mut std::ffi::c_void) {
        let window = unsafe { &*ptr.cast::<NSWindow>() };
        let debug = std::env::var_os("MDS_DEBUG_CHROME").is_some();
        let Some(mtm) = objc2::MainThreadMarker::new() else { eprintln!("MDS_CHROME: not on the main thread"); return };
        let screens = NSScreen::screens(mtm);
        if debug {
            for s in screens.iter() { eprintln!("MDS_CHROME: screen \"{}\" {:?}", s.localizedName(), s.frame()); }
        }
        let Some(screen) = screens.iter().find(|s| s.localizedName().to_string().contains("Built-in")) else { return };
        let visible = screen.visibleFrame();
        let mut frame = window.frame();
        frame.origin.x = (visible.origin.x + (visible.size.width - frame.size.width) / 2.0).floor();
        frame.origin.y = visible.origin.y + visible.size.height - frame.size.height - 40.0;
        window.setFrame_display(frame, false);
        if debug { eprintln!("MDS_CHROME: window -> {:?} (visible {:?})", window.frame(), visible); }
    }

    pub fn render_symbol(name: &str, size: f64, weight: Option<&str>, scale: f64) -> Option<SymbolImage> {
        unsafe {
            let name = NSString::from_str(name);
            let base = NSImage::imageWithSystemSymbolName_accessibilityDescription(&name, None)?;
            let weight = match weight {
                Some("light") => NSFontWeightLight,
                Some("medium") => NSFontWeightMedium,
                Some("semibold") => NSFontWeightSemibold,
                Some("bold") => NSFontWeightBold,
                _ => NSFontWeightRegular,
            };
            let config = NSImageSymbolConfiguration::configurationWithPointSize_weight(size, weight);
            let image = base.imageWithSymbolConfiguration(&config)?;
            let point = image.size();
            // Symbol images are vectors: drawn at `scale` times the point size they rasterise sharply
            // on a Retina screen instead of being blown up.
            image.setSize(NSSize::new(point.width * scale, point.height * scale));
            let tiff = image.TIFFRepresentation()?;
            let rep = NSBitmapImageRep::imageRepWithData(&tiff)?;
            let png = rep.representationUsingType_properties(NSBitmapImageFileType::PNG, &NSDictionary::new())?;
            Some(SymbolImage {
                src: format!("data:image/png;base64,{}", base64::engine::general_purpose::STANDARD.encode(png.to_vec())),
                w: point.width,
                h: point.height,
            })
        }
    }
}
