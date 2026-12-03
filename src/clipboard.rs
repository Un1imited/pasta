use objc2::{AnyThread, ClassType, rc::Retained, runtime::AnyObject};
use objc2_app_kit::{
    NSBitmapImageFileType, NSBitmapImageRep, NSImage, NSPasteboard, NSPasteboardTypePNG,
    NSPasteboardTypeRTF, NSPasteboardTypeString, NSPasteboardTypeTIFF,
    NSPasteboardURLReadingFileURLsOnlyKey,
};
use objc2_foundation::{NSArray, NSCharacterSet, NSData, NSDictionary, NSNumber, NSString, NSURL};
use std::ffi::c_void;

const SENSITIVE: &[&str] = &[
    "com.1password.1password",
    "com.agilebits.onepassword",
    "org.keepassxc.keepassxc",
    "com.bitwarden.desktop",
    "com.apple.keychainaccess",
    "com.apple.passwords",
];
type Emit = extern "C" fn(*mut c_void, u32, *const NSString, *const NSData);
#[unsafe(no_mangle)]
extern "C" fn pasta_capture(
    board: &NSPasteboard,
    remote: bool,
    source: Option<&NSString>,
    ignored: &NSArray<NSString>,
    context: *mut c_void,
    emit: Emit,
) {
    if let Some(types) = board.types() {
        if types.iter().any(|t| match t.to_string().as_str() {
            "org.nspasteboard.ConcealedType" | "org.nspasteboard.TransientType" => true,
            "com.apple.is-remote-clipboard" => remote,
            _ => false,
        }) {
            return;
        }
    }
    if let Some(source) = source {
        let name = source.to_string().to_lowercase();
        if SENSITIVE.iter().any(|prefix| name.starts_with(prefix))
            || ignored.iter().any(|s| s.to_string() == name)
        {
            return;
        }
    }
    let classes = NSArray::from_slice(&[NSURL::class()]);
    let enabled = NSNumber::numberWithBool(true);
    let options = NSDictionary::<NSString, AnyObject>::from_slices(
        &[unsafe { NSPasteboardURLReadingFileURLsOnlyKey }],
        &[&enabled],
    );
    if let Some(urls) = unsafe { board.readObjectsForClasses_options(&classes, Some(&options)) } {
        let paths: Vec<String> = urls
            .iter()
            .filter_map(|v| v.downcast::<NSURL>().ok()?.path().map(|p| p.to_string()))
            .collect();
        if !paths.is_empty() {
            let text = NSString::from_str(&paths.join("\n"));
            emit(context, 1, &*text, std::ptr::null());
            return;
        }
    }
    if let Some(text) = board.stringForType(unsafe { NSPasteboardTypeString }) {
        if text
            .stringByTrimmingCharactersInSet(&NSCharacterSet::whitespaceAndNewlineCharacterSet())
            .length()
            != 0
        {
            let rtf = board.dataForType(unsafe { NSPasteboardTypeRTF });
            emit(
                context,
                0,
                &*text,
                rtf.as_deref().map_or(std::ptr::null(), std::ptr::from_ref),
            );
            return;
        }
    }
    if let Some(png) = board.dataForType(unsafe { NSPasteboardTypePNG }) {
        emit(context, 2, std::ptr::null(), &*png);
        return;
    }
    if let Some(raw) = board
        .dataForType(unsafe { NSPasteboardTypeTIFF })
        .or_else(|| NSImage::initWithPasteboard(NSImage::alloc(), board)?.TIFFRepresentation())
    {
        emit(context, 3, std::ptr::null(), &*raw);
    }
}

#[unsafe(no_mangle)]
extern "C" fn pasta_to_png(raw: &NSData) -> *mut NSData {
    let data = NSBitmapImageRep::imageRepWithData(raw).and_then(|rep| unsafe {
        rep.representationUsingType_properties(NSBitmapImageFileType::PNG, &NSDictionary::new())
    });
    data.map_or(std::ptr::null_mut(), Retained::into_raw)
}
