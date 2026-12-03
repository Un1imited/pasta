//! macOS global hotkeys and paste keystrokes. These handles live on the app thread.
use std::{ffi::c_void, ptr};
type Handle = *mut c_void;
type Callback = extern "C" fn(Handle);
#[repr(C)]
struct EventSpec {
    class: u32,
    kind: u32,
}
#[repr(C)]
struct KeyId {
    signature: u32,
    id: u32,
}

#[link(name = "Carbon", kind = "framework")]
unsafe extern "C" {
    fn GetApplicationEventTarget() -> Handle;
    fn InstallEventHandler(
        target: Handle,
        handler: extern "C" fn(Handle, Handle, Handle) -> i32,
        n: u32,
        spec: *const EventSpec,
        user: Handle,
        out: *mut Handle,
    ) -> i32;
    fn RemoveEventHandler(handler: Handle) -> i32;
    fn RegisterEventHotKey(
        key: u32,
        mods: u32,
        id: KeyId,
        target: Handle,
        options: u32,
        out: *mut Handle,
    ) -> i32;
    fn UnregisterEventHotKey(key: Handle) -> i32;
}

struct HotKey {
    callback: Callback,
    context: Handle,
    handler: Handle,
    key: Handle,
}
extern "C" fn handle_press(_: Handle, _: Handle, context: Handle) -> i32 {
    let hotkey = unsafe { &*context.cast::<HotKey>() };
    (hotkey.callback)(hotkey.context);
    0
}
impl Drop for HotKey {
    fn drop(&mut self) {
        unsafe {
            if !self.key.is_null() {
                UnregisterEventHotKey(self.key);
            }
            if !self.handler.is_null() {
                RemoveEventHandler(self.handler);
            }
        }
    }
}
#[unsafe(no_mangle)]
extern "C" fn pasta_hotkey_new(callback: Callback, context: Handle) -> *mut HotKey {
    let mut state = Box::new(HotKey {
        callback,
        context,
        handler: ptr::null_mut(),
        key: ptr::null_mut(),
    });
    let spec = EventSpec {
        class: u32::from_be_bytes(*b"keyb"),
        kind: 5,
    };
    let user = ptr::from_mut(&mut *state).cast();
    let status = unsafe {
        InstallEventHandler(
            GetApplicationEventTarget(),
            handle_press,
            1,
            &spec,
            user,
            &mut state.handler,
        )
    };
    if status != 0 {
        return ptr::null_mut();
    }
    Box::into_raw(state)
}
#[unsafe(no_mangle)]
extern "C" fn pasta_hotkey_bind(state: &mut HotKey, key: u32, mods: u32) -> i32 {
    unsafe {
        if !state.key.is_null() {
            UnregisterEventHotKey(state.key);
            state.key = ptr::null_mut();
        }
        RegisterEventHotKey(
            key,
            mods,
            KeyId {
                signature: u32::from_be_bytes(*b"PAST"),
                id: 1,
            },
            GetApplicationEventTarget(),
            0,
            &mut state.key,
        )
    }
}
#[unsafe(no_mangle)]
unsafe extern "C" fn pasta_hotkey_drop(state: *mut HotKey) {
    if !state.is_null() {
        drop(unsafe { Box::from_raw(state) })
    }
}

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGEventSourceCreate(state: i32) -> Handle;
    fn CGEventCreateKeyboardEvent(source: Handle, key: u16, down: bool) -> Handle;
    fn CGEventSetFlags(event: Handle, flags: u64);
    fn CGEventPost(tap: u32, event: Handle);
}
#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFRelease(obj: *const c_void);
}
#[unsafe(no_mangle)]
extern "C" fn pasta_paste_shortcut() {
    unsafe {
        let source = CGEventSourceCreate(0);
        for down in [true, false] {
            let event = CGEventCreateKeyboardEvent(source, 9, down);
            if !event.is_null() {
                CGEventSetFlags(event, 1 << 20);
                CGEventPost(0, event);
                CFRelease(event);
            }
        }
        if !source.is_null() {
            CFRelease(source);
        }
    }
}
#[unsafe(no_mangle)]
extern "C" fn pasta_paste_target(target: isize, count: isize) -> isize {
    if (0..count).contains(&target) {
        target
    } else {
        -1
    }
}
