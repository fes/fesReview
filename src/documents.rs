// Finder sends Apple Events both at launch and when an app is already running.
#[cfg(target_os = "macos")]
mod finder {
    use std::{
        cell::RefCell,
        ffi::{c_char, CStr, OsStr},
        os::unix::ffi::OsStrExt,
        path::PathBuf,
    };
    extern "C" {
        fn fes_install_documents();
        fn fes_next_document(accept: extern "C" fn(*const c_char));
    }
    thread_local! {static NEXT: RefCell<Option<PathBuf>> = const { RefCell::new(None) };}
    extern "C" fn accept(path: *const c_char) {
        if !path.is_null() {
            // The receiver keeps the NSString alive for the duration of this callback.
            let bytes = unsafe { CStr::from_ptr(path) }.to_bytes();
            NEXT.set(Some(OsStr::from_bytes(bytes).into()));
        }
    }
    pub fn install() {
        unsafe { fes_install_documents() }
    }
    pub fn next() -> Option<PathBuf> {
        unsafe { fes_next_document(accept) }
        NEXT.take()
    }
}
#[cfg(target_os = "macos")]
pub use finder::*;
#[cfg(not(target_os = "macos"))]
pub fn install() {}
#[cfg(not(target_os = "macos"))]
pub fn next() -> Option<std::path::PathBuf> {
    None
}
