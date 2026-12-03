use std::{ffi::c_void, ptr};
use unicode_segmentation::UnicodeSegmentation;

type Cf = *const c_void;
const UTF8: u32 = 0x08000100;

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFStringCreateWithBytes(a: Cf, bytes: *const u8, len: isize, enc: u32, external: u8) -> Cf;
    fn CFStringCreateMutableCopy(a: Cf, max: isize, source: Cf) -> Cf;
    fn CFStringTransform(s: Cf, range: *mut c_void, transform: Cf, reverse: u8) -> u8;
    static kCFStringTransformMandarinLatin: Cf;
    static kCFStringTransformStripDiacritics: Cf;
    fn CFStringGetLength(s: Cf) -> isize;
    fn CFStringGetCharacters(s: Cf, range: Range, buf: *mut u16);
    fn CFRelease(obj: Cf);
}

#[repr(C)]
struct Range {
    location: isize,
    length: isize,
}
struct Owned(Cf);
impl Drop for Owned {
    fn drop(&mut self) {
        unsafe { CFRelease(self.0) }
    }
}
pub fn fields(text: &str) -> (String, String) {
    let end = text
        .grapheme_indices(true)
        .nth(512)
        .map_or(text.len(), |(i, _)| i);
    // The two transform identifiers and their order match the native macOS application.
    let transformed = unsafe {
        let source = CFStringCreateWithBytes(ptr::null(), text.as_ptr(), end as isize, UTF8, 0);
        assert!(!source.is_null());
        let source = Owned(source);
        let work = CFStringCreateMutableCopy(ptr::null(), 0, source.0);
        assert!(!work.is_null());
        let work = Owned(work);
        CFStringTransform(work.0, ptr::null_mut(), kCFStringTransformMandarinLatin, 0);
        CFStringTransform(
            work.0,
            ptr::null_mut(),
            kCFStringTransformStripDiacritics,
            0,
        );
        let length = CFStringGetLength(work.0);
        let mut units = vec![0; length as usize];
        CFStringGetCharacters(
            work.0,
            Range {
                location: 0,
                length,
            },
            units.as_mut_ptr(),
        );
        String::from_utf16_lossy(&units).to_lowercase()
    };
    let mut full = String::new();
    let mut initials = String::new();
    let mut start = true;
    for g in transformed.graphemes(true) {
        if g.chars().next().is_some_and(char::is_alphanumeric) {
            full.push_str(g);
            if start {
                initials.push_str(g);
            }
            start = false;
        } else {
            start = true;
        }
    }
    (full, initials)
}
