mod pinyin;
use std::sync::{Arc, Mutex, OnceLock};
use unicode_normalization::UnicodeNormalization;
use unicode_segmentation::UnicodeSegmentation;

pub enum Clip<'a> {
    Text(&'a str),
    File(&'a str),
    Image(Option<&'a str>),
}

impl<'a> Clip<'a> {
    fn search_text(&self) -> std::borrow::Cow<'a, str> {
        match self {
            Self::Text(s) | Self::File(s) => (*s).into(),
            Self::Image(Some(s)) if !s.is_empty() => format!("图片 image {s}").into(),
            Self::Image(_) => "图片 image".into(),
        }
    }
}

// None is a cache miss. An empty string pair is a valid cached result.
type SearchField<'a> = (std::borrow::Cow<'a, str>, Option<(&'a str, &'a str)>);
fn phonetic_field((text, cached): &SearchField<'_>) -> (String, String) {
    match cached {
        Some((full, initials)) => ((*full).to_owned(), (*initials).to_owned()),
        None if text.is_empty() => (String::new(), String::new()),
        None => pinyin::fields(text),
    }
}

type Suffix = (usize, usize);
const SUFFIX_LIMIT: usize = 2048;

struct SuffixTable {
    fields: Arc<Vec<String>>,
    // Field index and UTF-8 offset. Fields are added in display order.
    suffixes: Arc<OnceLock<Vec<Suffix>>>,
    scanned: Vec<usize>,
    boundaries: Vec<Vec<u64>>,
}

impl SuffixTable {
    fn new(fields: Vec<String>) -> Self {
        let table = Self::unsorted(fields);
        table.suffixes.get_or_init(|| Self::sort(&table.fields));
        table
    }

    fn unsorted(fields: Vec<String>) -> Self {
        let boundaries = fields
            .iter()
            .map(|s| {
                let mut bits = vec![0u64; (s.len() + 1).div_ceil(64)];
                for i in s
                    .grapheme_indices(true)
                    .map(|(i, _)| i)
                    .chain(std::iter::once(s.len()))
                {
                    bits[i / 64] |= 1 << (i % 64);
                }
                bits
            })
            .collect();
        let scanned = fields
            .iter()
            .enumerate()
            .filter(|(_, s)| s.len() > SUFFIX_LIMIT)
            .map(|(i, _)| i)
            .collect();
        Self {
            fields: Arc::new(fields),
            suffixes: Arc::new(OnceLock::new()),
            scanned,
            boundaries,
        }
    }

    fn sort(fields: &[String]) -> Vec<Suffix> {
        let mut suffixes: Vec<_> = fields
            .iter()
            .enumerate()
            .filter(|(_, s)| s.len() <= SUFFIX_LIMIT)
            .flat_map(|(row, s)| {
                s.grapheme_indices(true)
                    .map(move |(offset, _)| (row, offset))
            })
            .collect();
        suffixes.sort_unstable_by(|&(a, x), &(b, y)| fields[a][x..].cmp(&fields[b][y..]));
        suffixes
    }

    // Keep the sorted suffixes of unaffected records. Only replacement fields
    // need segmentation and sorting; merge their suffixes into the old order.
    fn replace(&mut self, rows: &[usize], fields: Vec<String>) {
        let patch = Self::new(fields);
        let count = self
            .fields
            .len()
            .max(rows.iter().max().map_or(0, |n| n + 1));
        // Offsets belong to one immutable text snapshot. While sorting, detach
        // its result cell; queries scan the edited fields until a fresh sort publishes.
        let warm = self.suffixes.get().is_some();
        if !warm {
            self.suffixes = Arc::new(OnceLock::new());
        }
        let fields = Arc::make_mut(&mut self.fields);
        fields.resize_with(count, String::new);
        self.boundaries.resize_with(count, Vec::new);
        let mut changed = vec![false; count];
        for ((&row, field), boundaries) in rows
            .iter()
            .zip(Arc::try_unwrap(patch.fields).unwrap())
            .zip(patch.boundaries)
        {
            changed[row] = true;
            fields[row] = field;
            self.boundaries[row] = boundaries;
        }
        self.scanned.retain(|r| !changed[*r]);
        self.scanned
            .extend(patch.scanned.into_iter().map(|r| rows[r]));
        if !warm {
            return;
        }
        let suffixes = Arc::make_mut(&mut self.suffixes).get_mut().unwrap();
        let mut old = std::mem::take(suffixes)
            .into_iter()
            .filter(|(r, _)| !changed[*r])
            .peekable();
        let mut new = Arc::try_unwrap(patch.suffixes)
            .unwrap()
            .into_inner()
            .unwrap()
            .into_iter()
            .map(|(r, i)| (rows[r], i))
            .peekable();
        suffixes.reserve(old.size_hint().1.unwrap_or(0) + new.len());
        while let (Some(&(a, x)), Some(&(b, y))) = (old.peek(), new.peek()) {
            if self.fields[a][x..] <= self.fields[b][y..] {
                suffixes.push(old.next().unwrap());
            } else {
                suffixes.push(new.next().unwrap());
            }
        }
        suffixes.extend(old);
        suffixes.extend(new);
    }
    fn boundary(&self, r: usize, i: usize) -> bool {
        self.boundaries[r][i / 64] & (1 << (i % 64)) != 0
    }
    fn mark(&self, query: &str, fields_per_clip: usize, hits: &mut [u64]) {
        let finder = memchr::memmem::Finder::new(query.as_bytes());
        let scan = |row: usize, hits: &mut [u64]| {
            let bytes = self.fields[row].as_bytes();
            let mut offset = 0;
            while let Some(found) = finder.find(&bytes[offset..]) {
                let start = offset + found;
                if self.boundary(row, start) && self.boundary(row, start + query.len()) {
                    let doc = row / fields_per_clip;
                    hits[doc / 64] |= 1 << (doc % 64);
                    break;
                }
                offset = start + 1; // A subsequent valid occurrence may overlap.
            }
        };
        let Some(suffixes) = self.suffixes.get() else {
            for row in 0..self.fields.len() {
                scan(row, hits);
            }
            return;
        };
        for &row in &self.scanned {
            scan(row, hits);
        }
        let lower = suffixes.partition_point(|&(r, i)| &self.fields[r][i..] < query);
        for &(r, i) in &suffixes[lower..] {
            if !self.fields[r][i..].starts_with(query) {
                break;
            }
            if !self.boundary(r, i + query.len()) {
                continue;
            }
            let doc = r / fields_per_clip;
            hits[doc / 64] |= 1 << (doc % 64);
        }
    }
}

type SortJob = (Arc<Vec<String>>, Arc<OnceLock<Vec<Suffix>>>);

#[derive(Default)]
struct SortQueue {
    running: bool,
    pending: Vec<SortJob>,
}

pub struct SearchIndex {
    original: SuffixTable,
    pinyin: SuffixTable,
    sorts: Arc<Mutex<SortQueue>>,
}

impl SearchIndex {
    pub fn build(clips: &[Clip<'_>]) -> Self {
        Self::build_fields(clips.iter().map(|clip| (clip.search_text(), None)), false)
    }

    fn build_fields<'a>(
        fields: impl ExactSizeIterator<Item = SearchField<'a>>,
        background: bool,
    ) -> Self {
        let mut original = Vec::with_capacity(fields.len());
        let mut phonetic = Vec::with_capacity(fields.len() * 2);
        for field in fields {
            original.push(field.0.to_lowercase().nfc().collect());
            let (full, initials) = phonetic_field(&field);
            phonetic.extend([full, initials]);
        }
        if background && !original.is_empty() {
            let index = Self {
                original: SuffixTable::unsorted(original),
                pinyin: SuffixTable::unsorted(phonetic),
                sorts: Default::default(),
            };
            index.schedule_sort();
            return index;
        }
        Self {
            original: SuffixTable::new(original),
            pinyin: SuffixTable::new(phonetic),
            sorts: Default::default(),
        }
    }

    fn schedule_sort(&self) {
        let mut queue = self.sorts.lock().unwrap();
        queue.pending.clear();
        for table in [&self.original, &self.pinyin] {
            if table.suffixes.get().is_none() {
                queue
                    .pending
                    .push((table.fields.clone(), table.suffixes.clone()));
            }
        }
        if queue.running || queue.pending.is_empty() {
            return;
        }
        queue.running = true;
        let shared = self.sorts.clone();
        std::thread::spawn(move || {
            loop {
                let jobs = {
                    let mut queue = shared.lock().unwrap();
                    if queue.pending.is_empty() {
                        queue.running = false;
                        return;
                    }
                    std::mem::take(&mut queue.pending)
                };
                for (fields, sorted) in jobs {
                    // A replacement may have detached this snapshot before its turn.
                    if Arc::strong_count(&sorted) > 1 {
                        sorted.get_or_init(|| SuffixTable::sort(&fields));
                    }
                }
            }
        });
    }

    fn replace<'a>(&mut self, rows: &[usize], fields: impl Iterator<Item = SearchField<'a>>) {
        let mut original = Vec::with_capacity(rows.len());
        let mut phonetic = Vec::with_capacity(rows.len() * 2);
        let mut phonetic_rows = Vec::with_capacity(rows.len() * 2);
        for (&row, field) in rows.iter().zip(fields) {
            original.push(field.0.to_lowercase().nfc().collect());
            let (full, initials) = phonetic_field(&field);
            phonetic.extend([full, initials]);
            phonetic_rows.extend([row * 2, row * 2 + 1]);
        }
        self.original.replace(rows, original);
        self.pinyin.replace(&phonetic_rows, phonetic);
        if self.original.suffixes.get().is_none() || self.pinyin.suffixes.get().is_none() {
            self.schedule_sort();
        }
    }

    pub fn search(&self, input: &str) -> Vec<usize> {
        let count = self.original.fields.len();
        let mut hits = vec![0u64; count.div_ceil(64)];
        self.mark_query(input, &mut hits);
        let mut rows = Vec::new();
        for (word, mut bits) in hits.into_iter().enumerate() {
            while bits != 0 {
                rows.push(word * 64 + bits.trailing_zeros() as usize);
                bits &= bits - 1;
            }
        }
        rows
    }
    fn mark_query(&self, input: &str, hits: &mut [u64]) {
        hits.fill(0);
        let query: String = input.to_lowercase().nfc().collect();
        if query.is_empty() {
            let count = self.original.fields.len();
            hits.fill(u64::MAX);
            if count % 64 != 0 {
                *hits.last_mut().unwrap() = (1u64 << (count % 64)) - 1;
            }
            return;
        }
        self.original.mark(&query, 1, hits);
        if query.bytes().all(|c| c.is_ascii_alphanumeric()) {
            self.pinyin.mark(&query, 2, hits);
        }
    }
}

#[test]
fn search_contract() {
    let long = format!("{}剪贴板", "x".repeat(512));
    let index = SearchIndex::build(&[
        Clip::Text("剪贴板 Hello WORLD 🐈"),
        Clip::File("/Users/demo/设计稿.pdf"),
        Clip::Image(Some("会议记录 Project Alpha")),
        Clip::Text("İSTANBUL café"),
        Clip::Text(&long),
    ]);
    for (q, expected) in [
        ("剪贴", vec![0, 4]),
        ("jiantieban", vec![0]),
        ("jtb", vec![0]),
        ("world", vec![0]),
        ("🐈", vec![0]),
        ("jian tie", vec![]),
        ("shejigao", vec![1]),
        ("hyjl", vec![2]),
        ("project alpha", vec![2]),
        ("i̇stanbul", vec![3]),
        ("CAFE\u{301}", vec![3]),
    ] {
        assert_eq!(index.search(q), expected, "{q}");
    }
}
mod bridge;

#[test]
fn partial_emoji_is_not_a_match() {
    let long = format!("{}👨‍👩‍👦", "a".repeat(3000));
    let index = SearchIndex::build(&[Clip::Text("👨‍👩‍👦"), Clip::Text(&long)]);
    assert!(index.search("👩").is_empty());
    assert_eq!(index.search("👨‍👩‍👦"), vec![0, 1]);
}
#[test]
fn scans_before_sort_and_indexes_after_sort_respect_the_same_boundaries() {
    let table = SuffixTable::unsorted(vec!["👨‍👩‍👦".into(), "👩👨‍👩‍👦".into()]);
    for ready in [false, true] {
        if ready {
            table
                .suffixes
                .get_or_init(|| SuffixTable::sort(&table.fields));
        }
        for (query, expected) in [("👩", 2), ("👨‍👩‍👦", 3), ("👦", 0)] {
            let mut hits = [0];
            table.mark(query, 1, &mut hits);
            assert_eq!(hits, [expected]);
        }
    }
}

#[test]
fn stale_sort_cannot_publish_over_an_ocr_edit() {
    let mut table = SuffixTable::unsorted(vec!["old screenshot".into()]);
    let old_fields = table.fields.clone();
    let stale_result = table.suffixes.clone();
    table.replace(&[0], vec!["发票👨‍👩‍👦".into()]);
    table.replace(&[1], vec!["发票".into()]);
    stale_result.set(SuffixTable::sort(&old_fields)).unwrap();
    assert!(table.suffixes.get().is_none());
    for ready in [false, true] {
        if ready {
            table
                .suffixes
                .get_or_init(|| SuffixTable::sort(&table.fields));
        }
        for (q, expected) in [("发票", 3), ("👨‍👩‍👦", 1), ("old", 0), ("👩", 0)] {
            let mut hits = [0];
            table.mark(q, 1, &mut hits);
            assert_eq!(hits, [expected]);
        }
    }
}

#[test]
fn latest_ocr_batch_remains_searchable_after_warmup() {
    let fields = (0..5000).map(|_| ("原文".into(), Some(("yuanwen", "yw"))));
    let mut index = SearchIndex::build_fields(fields, true);
    for (text, full, initials) in [("旧词", "jiuci", "jc"), ("发票", "fapiao", "fp")] {
        index.replace(
            &[63, 64],
            [
                (text.into(), Some((full, initials))),
                (text.into(), Some((full, initials))),
            ]
            .into_iter(),
        );
        assert_eq!(index.search(initials), [63, 64]);
    }
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while index.original.suffixes.get().is_none() || index.pinyin.suffixes.get().is_none() {
        assert!(
            std::time::Instant::now() < deadline,
            "latest snapshot was never indexed"
        );
        std::thread::sleep(std::time::Duration::from_millis(1));
    }
    assert_eq!(index.search("fapiao"), [63, 64]);
    assert!(index.search("jc").is_empty());
    assert_eq!(index.search("原文").len(), 4998);
}

mod backup;
mod clipboard;
mod history;
mod keyboard;
mod services;
