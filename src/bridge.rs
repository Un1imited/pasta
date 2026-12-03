use crate::{SearchField, SearchIndex};
use std::{slice, str};

unsafe fn view<'a, T>(ptr: *const T, len: usize) -> &'a [T] {
    if len == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(ptr, len) }
    }
}

// The caller keeps all buffers alive. Each row contributes three cumulative
// UTF-8 offsets (text, full pinyin, initials), even if a field is empty.
#[unsafe(no_mangle)]
unsafe extern "C" fn pasta_search_build(
    bytes: *const u8,
    ends: *const usize,
    cached: *const u8,
    count: usize,
    background: bool,
) -> *mut SearchIndex {
    let Some(fields) = (unsafe { read_fields(bytes, ends, cached, count) }) else {
        return std::ptr::null_mut();
    };
    Box::into_raw(Box::new(SearchIndex::build_fields(
        fields.into_iter(),
        background,
    )))
}

unsafe fn read_fields<'a>(
    bytes: *const u8,
    ends: *const usize,
    cached: *const u8,
    count: usize,
) -> Option<Vec<SearchField<'a>>> {
    let ends = unsafe { view(ends, count.checked_mul(3)?) };
    let cached = unsafe { view(cached, count) };
    let data = unsafe { view(bytes, ends.last().copied().unwrap_or(0)) };
    let mut start = 0;
    let mut fields = Vec::with_capacity(count);
    for (offsets, flag) in ends.chunks_exact(3).zip(cached) {
        let mut next = |end: usize| {
            let field = str::from_utf8(data.get(start..end)?).ok()?;
            start = end;
            Some(field)
        };
        let text = next(offsets[0])?;
        let full = next(offsets[1])?;
        let initials = next(offsets[2])?;
        fields.push((text.into(), (*flag != 0).then_some((full, initials))));
    }
    Some(fields)
}

#[unsafe(no_mangle)]
unsafe extern "C" fn pasta_search_replace(
    index: &mut SearchIndex,
    rows: *const usize,
    bytes: *const u8,
    ends: *const usize,
    cached: *const u8,
    count: usize,
) -> bool {
    let Some(texts) = (unsafe { read_fields(bytes, ends, cached, count) }) else {
        return false;
    };
    index.replace(unsafe { view(rows, count) }, texts.into_iter());
    true
}

#[unsafe(no_mangle)]
unsafe extern "C" fn pasta_search_rows(
    index: &SearchIndex,
    query: *const u8,
    len: usize,
    rows: *mut usize,
) -> usize {
    let Ok(query) = str::from_utf8(unsafe { view(query, len) }) else {
        return 0;
    };
    let result = index.search(query);
    if !result.is_empty() {
        // Caller allocates one slot per indexed record.
        unsafe {
            std::ptr::copy_nonoverlapping(result.as_ptr(), rows, result.len());
        }
    }
    result.len()
}

#[unsafe(no_mangle)]
unsafe extern "C" fn pasta_search_bits(
    index: &SearchIndex,
    query: *const u8,
    len: usize,
    words: *mut u64,
    count: usize,
) -> usize {
    if count != index.original.fields.len().div_ceil(64) || count == 0 {
        return 0;
    }
    let hits = unsafe { slice::from_raw_parts_mut(words, count) };
    hits.fill(0);
    if let Ok(query) = str::from_utf8(unsafe { view(query, len) }) {
        index.mark_query(query, hits);
    }
    hits.iter().map(|word| word.count_ones() as usize).sum()
}

#[unsafe(no_mangle)]
unsafe extern "C" fn pasta_search_free(index: *mut SearchIndex) {
    if !index.is_null() {
        drop(unsafe { Box::from_raw(index) });
    }
}

use crate::history::History;
use std::ffi::{CStr, c_char};
use std::path::Path;

#[unsafe(no_mangle)]
unsafe extern "C" fn pasta_db_open(path: *const c_char) -> *mut History {
    let Ok(path) = unsafe { CStr::from_ptr(path) }.to_str() else {
        return std::ptr::null_mut();
    };
    match History::open(Path::new(path)) {
        Ok(db) => Box::into_raw(Box::new(db)),
        Err(e) => {
            eprintln!("Pasta: history.db open failed: {e}");
            std::ptr::null_mut()
        }
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn pasta_db_close(db: *mut History) {
    if !db.is_null() {
        drop(unsafe { Box::from_raw(db) })
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn pasta_db_request(
    db: &mut History,
    req: *const u8,
    n: usize,
    blob: *const u8,
    m: usize,
    out_len: &mut usize,
) -> *mut u8 {
    let req = unsafe { view(req, n) };
    let blob = if blob.is_null() {
        None
    } else {
        Some(unsafe { view(blob, m) })
    };
    match db.request(req, blob) {
        Ok(v) => {
            *out_len = v.len();
            Box::into_raw(v.into_boxed_slice()).cast::<u8>()
        }
        Err(e) => {
            eprintln!("Pasta: database operation failed: {e}");
            *out_len = 0;
            std::ptr::null_mut()
        }
    }
}
#[unsafe(no_mangle)]
unsafe extern "C" fn pasta_db_release(bytes: *mut u8, n: usize) {
    drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(bytes, n)) })
}
