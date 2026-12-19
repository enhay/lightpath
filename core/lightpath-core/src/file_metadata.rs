use crate::{Candidate, FileSearchCriteria};
use std::time::UNIX_EPOCH;

/// Read attributes missing from the index only after the name, location and priority checks.
pub(crate) fn enrich(candidate: &mut Candidate, criteria: &FileSearchCriteria) {
    if !criteria.needs_metadata() { return; }
    let missing_size = criteria.needs_size() && !candidate.is_folder && candidate.size_bytes.is_none();
    if criteria.needs_created() || missing_size {
        if let Ok(metadata) = std::fs::metadata(&candidate.path) {
            if criteria.needs_created() {
                candidate.created_at = metadata.created().ok().and_then(|time| time.duration_since(UNIX_EPOCH).ok()).map(|time| time.as_secs() as i64);
            }
            if missing_size { candidate.size_bytes = Some(metadata.len()); }
        }
    }
    #[cfg(target_os = "macos")]
    platform::enrich(candidate, criteria);
}

#[cfg(target_os = "macos")]
mod platform {
    use super::*;
    use std::ffi::{CString, c_void};

    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        fn CFDataCreate(allocator: *const c_void, bytes: *const u8, length: isize) -> *const c_void;
        fn CFPropertyListCreateWithData(allocator: *const c_void, data: *const c_void, options: usize,
            format: *mut isize, error: *mut *const c_void) -> *const c_void;
        fn CFRelease(value: *const c_void);
        fn CFGetTypeID(value: *const c_void) -> usize;
        fn CFArrayGetTypeID() -> usize;
        fn CFStringGetTypeID() -> usize;
        fn CFArrayGetCount(array: *const c_void) -> isize;
        fn CFArrayGetValueAtIndex(array: *const c_void, index: isize) -> *const c_void;
        fn CFStringGetLength(string: *const c_void) -> isize;
        fn CFStringGetMaximumSizeForEncoding(length: isize, encoding: u32) -> isize;
        fn CFStringGetCString(string: *const c_void, buffer: *mut i8, size: isize, encoding: u32) -> bool;
    }

    pub(super) fn enrich(candidate: &mut Candidate, criteria: &FileSearchCriteria) {
        let Ok(path) = CString::new(candidate.path.as_bytes()) else { return; };
        if criteria.needs_added() {
            let mut attrs = libc::attrlist { bitmapcount: libc::ATTR_BIT_MAP_COUNT, reserved: 0,
                commonattr: 0x10000000, volattr: 0, dirattr: 0, fileattr: 0, forkattr: 0 };
            let mut buffer = [0u8; 4 + std::mem::size_of::<libc::timespec>()];
            if unsafe { libc::getattrlist(path.as_ptr(), &mut attrs as *mut _ as *mut c_void,
                buffer.as_mut_ptr() as *mut c_void, buffer.len(), 0) } == 0 {
                let time = unsafe { std::ptr::read_unaligned(buffer.as_ptr().add(4) as *const libc::timespec) };
                if time.tv_sec > 0 { candidate.added_at = Some(time.tv_sec); }
            }
        }
        if !criteria.source_terms.is_empty() || !criteria.preferred_source_terms.is_empty() {
            candidate.where_froms = sources(&path);
        }
    }

    fn sources(path: &CString) -> Vec<String> {
        let name = c"com.apple.metadata:kMDItemWhereFroms";
        let size = unsafe { libc::getxattr(path.as_ptr(), name.as_ptr(), std::ptr::null_mut(), 0, 0, 0) };
        if size <= 0 { return Vec::new(); }
        let mut bytes = vec![0u8; size as usize];
        let read = unsafe { libc::getxattr(path.as_ptr(), name.as_ptr(), bytes.as_mut_ptr() as *mut c_void, bytes.len(), 0, 0) };
        if read < 0 { return Vec::new(); }
        unsafe {
            let data = CFDataCreate(std::ptr::null(), bytes.as_ptr(), read);
            if data.is_null() { return Vec::new(); }
            let list = CFPropertyListCreateWithData(std::ptr::null(), data, 0, std::ptr::null_mut(), std::ptr::null_mut());
            CFRelease(data);
            if list.is_null() { return Vec::new(); }
            let mut result = Vec::new();
            if CFGetTypeID(list) == CFArrayGetTypeID() {
                for index in 0..CFArrayGetCount(list) {
                    let value = CFArrayGetValueAtIndex(list, index);
                    if value.is_null() || CFGetTypeID(value) != CFStringGetTypeID() { continue; }
                    let size = CFStringGetMaximumSizeForEncoding(CFStringGetLength(value), 0x08000100) + 1;
                    let mut text = vec![0u8; size as usize];
                    if CFStringGetCString(value, text.as_mut_ptr() as *mut i8, size, 0x08000100) {
                        if let Ok(value) = std::ffi::CStr::from_ptr(text.as_ptr() as *const i8).to_str() { result.push(value.to_owned()); }
                    }
                }
            }
            CFRelease(list);
            result
        }
    }
}
