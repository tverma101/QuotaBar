//! Linux AppIndicator does not deliver tray click events to Tauri. GTK/Wayland cannot reliably
//! distinguish primary vs secondary tray opens for our menu, so we do not intercept the menu.
//!
//! - **Primary click:** opens the GTK context menu (platform default).
//! - **Middle-click** (or shift+click on some hosts): `app_indicator_set_secondary_activate_target`
//!   runs the same action as **Show Stats**.
//!
//! Do not open the window from the menu's GTK `show` signal: replacing the menu fires it with no
//! click, while GNOME and KDE panels draw the menu themselves and never fire it.

use gtk::glib::translate::ToGlibPtr;
use gtk::prelude::*;
use gtk_sys::GtkWidget;
use libappindicator::AppIndicator;
use libappindicator_sys as sys;
use tauri::Wry;
use tauri::tray::TrayIcon;

const _: () =
    assert!(std::mem::size_of::<AppIndicator>() == std::mem::size_of::<*mut std::ffi::c_void>());

pub fn wire_tray_extras(tray: &TrayIcon<Wry>) -> tauri::Result<()> {
    tray.with_inner_tray_icon(move |inner| {
        let wrapper = unsafe { inner.app_indicator() };
        let c_ai: *mut sys::AppIndicator =
            unsafe { std::ptr::read(wrapper as *const *mut sys::AppIndicator) };
        if c_ai.is_null() {
            return;
        }

        let gtk_menu_ptr = unsafe { sys::app_indicator_get_menu(c_ai) };
        if gtk_menu_ptr.is_null() {
            return;
        }

        let menu: gtk::Menu = unsafe { gtk::glib::translate::from_glib_none(gtk_menu_ptr) };

        for w in menu.children() {
            let Some(mi) = w.downcast_ref::<gtk::MenuItem>() else {
                continue;
            };
            if !mi.is_sensitive() {
                continue;
            }
            let matches = mi
                .label()
                .as_ref()
                .is_some_and(|g| g.as_str() == "Show Stats");
            if !matches {
                continue;
            }

            let widget_ptr: *mut GtkWidget =
                ToGlibPtr::<*mut GtkWidget>::to_glib_none(mi.upcast_ref::<gtk::Widget>()).0;
            unsafe {
                sys::app_indicator_set_secondary_activate_target(c_ai, widget_ptr);
            }
            log::debug!("Linux tray: secondary activate → Show Stats");
            break;
        }
    })?;
    Ok(())
}
