use rusqlite::{Connection, OptionalExtension, Row, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    error::Error,
    fs,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
};

pub(crate) type Result<T> = std::result::Result<T, Box<dyn Error>>;
#[derive(Serialize, Deserialize)]
struct Item {
    id: String,
    kind: String,
    text: Option<String>,
    pinned: bool,
    date: f64,
    source_bundle_id: Option<String>,
    ocr_text: Option<String>,
    pinned_at: Option<f64>,
    image_byte_count: Option<i64>,
    #[serde(skip_deserializing)]
    cached_pinyin: Option<(String, String)>,
}

#[repr(C)]
struct BorrowedString {
    data: *const u8,
    length: usize,
}

impl BorrowedString {
    fn new(value: Option<&str>) -> Self {
        value.map_or(
            Self {
                data: std::ptr::null(),
                length: 0,
            },
            |s| Self {
                data: s.as_ptr(),
                length: s.len(),
            },
        )
    }
}

#[repr(C)]
struct HistoryRow {
    id: BorrowedString,
    kind: BorrowedString,
    text: BorrowedString,
    source_bundle_id: BorrowedString,
    ocr_text: BorrowedString,
    pinyin_full: BorrowedString,
    pinyin_initials: BorrowedString,
    date: f64,
    pinned_at: f64,
    image_byte_count: i64,
    pinned: bool,
    has_pinned_at: bool,
    has_image_byte_count: bool,
}

impl From<&Item> for HistoryRow {
    fn from(item: &Item) -> Self {
        let pinyin = item.cached_pinyin.as_ref();
        Self {
            id: BorrowedString::new(Some(&item.id)),
            kind: BorrowedString::new(Some(&item.kind)),
            text: BorrowedString::new(item.text.as_deref()),
            source_bundle_id: BorrowedString::new(item.source_bundle_id.as_deref()),
            ocr_text: BorrowedString::new(item.ocr_text.as_deref()),
            pinyin_full: BorrowedString::new(pinyin.map(|p| p.0.as_str())),
            pinyin_initials: BorrowedString::new(pinyin.map(|p| p.1.as_str())),
            date: item.date,
            pinned_at: item.pinned_at.unwrap_or_default(),
            image_byte_count: item.image_byte_count.unwrap_or_default(),
            pinned: item.pinned,
            has_pinned_at: item.pinned_at.is_some_and(f64::is_finite),
            has_image_byte_count: item.image_byte_count.is_some(),
        }
    }
}

#[unsafe(no_mangle)]
extern "C" fn pasta_db_load(
    db: &mut History,
    context: *mut std::ffi::c_void,
    receive: extern "C" fn(*mut std::ffi::c_void, *const HistoryRow, usize),
) -> bool {
    match db.load_items() {
        Ok(items) => {
            if items.iter().any(|item| !item.date.is_finite()) {
                return false;
            }
            let rows: Vec<_> = items.iter().map(HistoryRow::from).collect();
            receive(context, rows.as_ptr(), rows.len());
            true
        }
        Err(e) => {
            eprintln!("Pasta: could not load history: {e}");
            false
        }
    }
}

#[derive(Deserialize)]
struct LegacyRow {
    item: Item,
    rtf_length: Option<usize>,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum Request {
    Insert {
        item: Item,
    },
    MigrateLegacy {
        rows: Vec<LegacyRow>,
    },
    LegacyCommitted,
    Ocr {
        id: String,
        text: String,
    },
    Pin {
        id: String,
        pinned: bool,
        date: Option<f64>,
    },
    Touch {
        id: String,
        date: f64,
    },
    Delete {
        ids: Vec<String>,
    },
    Clear,
    Load,
    Pending,
    Empty,
    Rtf {
        id: String,
    },
    Export {
        path: PathBuf,
    },
    Import {
        path: PathBuf,
    },
    Checkpoint,
    Merge {
        path: PathBuf,
    },
}

fn item(row: &Row<'_>) -> rusqlite::Result<Item> {
    Ok(Item {
        id: row.get(0)?,
        kind: row.get(1)?,
        text: row.get(2)?,
        pinned: row.get(3)?,
        date: row.get(4)?,
        source_bundle_id: row.get(5)?,
        ocr_text: row.get(6)?,
        pinned_at: row.get(7)?,
        image_byte_count: row.get(8)?,
        cached_pinyin: None,
    })
}

impl Item {
    fn pinyin(&self) -> (String, String) {
        let clip = match self.kind.as_str() {
            "image" => crate::Clip::Image(self.ocr_text.as_deref()),
            _ => crate::Clip::Text(self.text.as_deref().unwrap_or_default()),
        };
        crate::pinyin::fields(&clip.search_text())
    }
}

const COLUMNS: &str =
    "id,kind,text,pinned,date,source_bundle_id,ocr_text,pinned_at,image_byte_count";
fn write_row(
    stmt: &mut rusqlite::Statement<'_>,
    row: &Item,
    rtf: Option<&[u8]>,
) -> rusqlite::Result<usize> {
    let (full, initials) = row.pinyin();
    stmt.execute(params![
        row.id,
        row.kind,
        row.text,
        row.pinned,
        row.date,
        row.source_bundle_id,
        row.ocr_text,
        row.pinned_at,
        row.image_byte_count,
        full,
        initials,
        rtf
    ])
}

pub(crate) struct History {
    conn: Connection,
    pub(crate) path: PathBuf,
}

impl History {
    pub(crate) fn open(path: &Path) -> Result<Self> {
        match Self::connect(path) {
            Err(e)
                if e.downcast_ref::<rusqlite::Error>()
                    .and_then(|e| e.sqlite_error_code())
                    .is_some_and(|code| {
                        matches!(
                            code,
                            rusqlite::ErrorCode::DatabaseCorrupt
                                | rusqlite::ErrorCode::NotADatabase
                        )
                    }) =>
            {
                // Preserve all database files before creating a replacement.
                let ts = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)?
                    .as_nanos();
                let archive = path.with_extension(format!("db.corrupt-{ts}"));
                fs::create_dir(&archive)?;
                for suffix in ["-wal", "-shm", ""] {
                    let mut from = path.as_os_str().to_owned();
                    from.push(suffix);
                    let from = PathBuf::from(from);
                    if from.try_exists()? {
                        fs::copy(
                            &from,
                            archive.join(from.file_name().ok_or("invalid history path")?),
                        )?;
                    }
                }
                for suffix in ["-wal", "-shm", ""] {
                    let mut from = path.as_os_str().to_owned();
                    from.push(suffix);
                    if Path::new(&from).try_exists()? {
                        fs::remove_file(from)?;
                    }
                }
                Self::connect(path)
            }
            result => result,
        }
    }
    fn connect(path: &Path) -> Result<Self> {
        fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .mode(0o600)
            .open(path)?;
        let conn = Connection::open(path)?;
        conn.execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS items(id TEXT PRIMARY KEY, kind TEXT NOT NULL,text TEXT,rtf BLOB,pinned INTEGER NOT NULL DEFAULT 0,date REAL NOT NULL,source_bundle_id TEXT,ocr_text TEXT,pinned_at REAL,image_byte_count INTEGER);
            CREATE INDEX IF NOT EXISTS idx_items_date ON items(date DESC);")?;
        let columns = Self::columns(&conn)?;
        if !columns.iter().any(|c| c == "ocr_text") {
            conn.execute_batch("ALTER TABLE items ADD COLUMN ocr_text TEXT")?;
        }
        if !columns.iter().any(|c| c == "pinned_at") {
            conn.execute_batch("BEGIN; ALTER TABLE items ADD COLUMN pinned_at REAL; UPDATE items SET pinned_at=date WHERE pinned=1 AND pinned_at IS NULL; COMMIT;")?;
        }
        if !columns.iter().any(|c| c == "image_byte_count") {
            conn.execute_batch("ALTER TABLE items ADD COLUMN image_byte_count INTEGER")?;
        }
        // The Swift app recreates an empty external-content FTS table without
        // indexing old rows. Its DELETE trigger would then fail on those rows.
        // Reserve its trigger names with disabled triggers for downgrade safety.
        let old_fts: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='items_fts' OR (type='trigger' AND name IN ('items_ai','items_ad','items_au') AND instr(lower(sql),'items_fts')>0))",
            [], |row| row.get(0))?;
        let tx = conn.unchecked_transaction()?;
        if !columns.iter().any(|c| c == "pinyin_full") {
            tx.execute_batch("ALTER TABLE items ADD COLUMN pinyin_full TEXT;")?;
        }
        if !columns.iter().any(|c| c == "pinyin_initials") {
            tx.execute_batch("ALTER TABLE items ADD COLUMN pinyin_initials TEXT;")?;
        }
        // Old app versions can write this database. REPLACE defaults both fields
        // to NULL; direct updates of search inputs invalidate them atomically.
        tx.execute_batch("CREATE TRIGGER IF NOT EXISTS pasta_pinyin_invalidate
            AFTER UPDATE OF text,ocr_text,kind ON items
            WHEN OLD.text IS NOT NEW.text OR OLD.ocr_text IS NOT NEW.ocr_text OR OLD.kind IS NOT NEW.kind
            BEGIN UPDATE items SET pinyin_full=NULL,pinyin_initials=NULL WHERE id=NEW.id; END;
            CREATE TABLE IF NOT EXISTS pasta_pinyin_version(id INTEGER PRIMARY KEY CHECK(id=1), version TEXT NOT NULL);")?;
        let version = format!(
            "1/{}",
            objc2_foundation::NSProcessInfo::processInfo().operatingSystemVersionString()
        );
        let previous: Option<String> = tx
            .query_row(
                "SELECT version FROM pasta_pinyin_version WHERE id=1",
                [],
                |r| r.get(0),
            )
            .optional()?;
        if previous.as_ref() != Some(&version) {
            tx.execute("UPDATE items SET pinyin_full=NULL,pinyin_initials=NULL WHERE pinyin_full IS NOT NULL OR pinyin_initials IS NOT NULL",[])?;
            tx.execute(
                "INSERT OR REPLACE INTO pasta_pinyin_version(id,version) VALUES(1,?)",
                [version],
            )?;
        }
        if old_fts {
            tx.execute_batch(
                "DROP TRIGGER IF EXISTS items_ai; DROP TRIGGER IF EXISTS items_ad;
                DROP TRIGGER IF EXISTS items_au; DROP TABLE IF EXISTS items_fts;",
            )?;
        }
        tx.execute_batch("CREATE TRIGGER IF NOT EXISTS items_ai AFTER INSERT ON items WHEN 0 BEGIN SELECT 1; END;
            CREATE TRIGGER IF NOT EXISTS items_ad AFTER DELETE ON items WHEN 0 BEGIN SELECT 1; END;
            CREATE TRIGGER IF NOT EXISTS items_au AFTER UPDATE OF text ON items WHEN 0 BEGIN SELECT 1; END;")?;
        tx.commit()?;
        let db = Self {
            conn,
            path: path.to_owned(),
        };
        db.restrict()?;
        Ok(db)
    }
    fn restrict(&self) -> Result<()> {
        for ext in ["", "-wal", "-shm"] {
            let mut p = self.path.as_os_str().to_owned();
            p.push(ext);
            match fs::set_permissions(p, fs::Permissions::from_mode(0o600)) {
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
                r => r?,
            }
        }
        Ok(())
    }
    fn columns(conn: &Connection) -> rusqlite::Result<Vec<String>> {
        conn.prepare("PRAGMA table_info(items)")?
            .query_map([], |r| r.get(1))?
            .collect()
    }
    pub(crate) fn merge(&mut self, path: &Path) -> Result<usize> {
        let source = Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        self.merge_connection(source)
    }
    pub(crate) fn merge_connection(&mut self, source: Connection) -> Result<usize> {
        let columns = Self::columns(&source)?;
        let optional = |name: &str| {
            if columns.iter().any(|c| c == name) {
                name.to_owned()
            } else {
                "NULL".into()
            }
        };
        let sql = format!(
            "SELECT id,kind,text,pinned,date,source_bundle_id,{},{},NULL,rtf FROM items",
            optional("ocr_text"),
            optional("pinned_at")
        );
        let mut read = source.prepare(&sql)?;
        let mut rows = read.query([])?;
        let tx = self.conn.transaction()?;
        let mut count = 0;
        {
            let mut insert = tx.prepare(&format!(
                "INSERT OR IGNORE INTO items({COLUMNS},pinyin_full,pinyin_initials,rtf) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)"
            ))?;
            while let Some(r) = rows.next()? {
                count += write_row(
                    &mut insert,
                    &item(r)?,
                    r.get::<_, Option<Vec<u8>>>(9)?.as_deref(),
                )?;
            }
        }
        tx.commit()?;
        Ok(count)
    }
    pub(crate) fn checkpoint(&self) -> Result<()> {
        let busy: i64 = self
            .conn
            .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |r| r.get(0))?;
        if busy != 0 {
            return Err("WAL checkpoint busy".into());
        }
        Ok(())
    }
    fn backfill_image_sizes(&mut self) -> Result<()> {
        let missing = self
            .conn
            .prepare("SELECT id FROM items WHERE kind='image' AND image_byte_count IS NULL")?
            .query_map([], |r| r.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        if missing.is_empty() {
            return Ok(());
        }
        let images = self.path.with_file_name("images");
        let tx = self.conn.transaction()?;
        {
            let mut update = tx.prepare("UPDATE items SET image_byte_count=? WHERE id=?")?;
            for id in missing {
                // IDs in imported databases are external input. ClipItem uses the
                // uppercase UUID spelling as the filename.
                let valid = id.len() == 36
                    && id.bytes().enumerate().all(|(i, b)| {
                        if matches!(i, 8 | 13 | 18 | 23) {
                            b == b'-'
                        } else {
                            b.is_ascii_hexdigit()
                        }
                    });
                if !valid {
                    continue;
                }
                let path = images.join(format!("{}.png", id.to_ascii_uppercase()));
                if let Ok(info) = fs::metadata(path) {
                    if info.is_file() {
                        update.execute(params![i64::try_from(info.len())?, id])?;
                    }
                }
            }
        }
        tx.commit()?;
        Ok(())
    }
    fn load_items(&mut self) -> Result<Vec<Item>> {
        self.backfill_image_sizes()?;
        let mut rows = self
            .conn
            .prepare(&format!(
                "SELECT {COLUMNS},pinyin_full,pinyin_initials FROM items ORDER BY date DESC"
            ))?
            .query_map([], |r| {
                let mut record = item(r)?;
                let full: Option<String> = r.get(9)?;
                record.cached_pinyin = full.zip(r.get(10)?);
                Ok(record)
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        let mut missing = Vec::new();
        for (i, row) in rows.iter_mut().enumerate() {
            if row.cached_pinyin.is_none() {
                row.cached_pinyin = Some(row.pinyin());
                missing.push(i);
            }
        }
        if !missing.is_empty() {
            // A cache write failure must not hide readable history.
            let persist = || -> Result<()> {
                let tx = self.conn.transaction()?;
                {
                    let mut st = tx.prepare(
                        "UPDATE items SET pinyin_full=?,pinyin_initials=? WHERE id=?
                            AND kind IS ? AND text IS ? AND ocr_text IS ?
                            AND (pinyin_full IS NULL OR pinyin_initials IS NULL)",
                    )?;
                    for i in missing {
                        let row = &rows[i];
                        if let Some((full, initials)) = &row.cached_pinyin {
                            st.execute(params![
                                full,
                                initials,
                                row.id,
                                row.kind,
                                row.text,
                                row.ocr_text
                            ])?;
                        }
                    }
                }
                tx.commit()?;
                Ok(())
            };
            if let Err(e) = persist() {
                eprintln!("Pasta: could not persist pinyin cache: {e}");
            }
        }
        Ok(rows)
    }

    pub(crate) fn request(&mut self, input: &[u8], blob: Option<&[u8]>) -> Result<Vec<u8>> {
        let request: Request = serde_json::from_slice(input)?;
        let response = match request {
            Request::Insert { item } => {
                write_row(
                    &mut self.conn.prepare(&format!(
                        "INSERT OR REPLACE INTO items({COLUMNS},pinyin_full,pinyin_initials,rtf) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)"
                    ))?,
                    &item,
                    blob,
                )?;
                self.restrict()?;
                Value::Null
            }
            Request::LegacyCommitted => json!(self.conn.query_row(
                "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='pasta_legacy_imported')",
                [], |row|row.get::<_,bool>(0))?),
            Request::MigrateLegacy {rows} => {
                let tx=self.conn.transaction()?;
                let mut remaining=blob.unwrap_or_default();
                {
                    let mut statement=tx.prepare(&format!("INSERT INTO items({COLUMNS},pinyin_full,pinyin_initials,rtf) VALUES (?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO NOTHING"))?;
                    for row in rows {
                        let rich=if let Some(length)=row.rtf_length{
                            let (bytes,rest)=remaining.split_at_checked(length).ok_or("invalid legacy RTF length")?;
                            remaining=rest;
                            Some(bytes)
                        }else{None};
                        write_row(&mut statement,&row.item,rich)?;
                    }
                }
                if !remaining.is_empty(){return Err("unexpected trailing legacy RTF".into());}
                // Commit the marker with the rows. A crash before the JSON rename
                // must never reimport history the user subsequently deleted.
                tx.execute_batch("CREATE TABLE IF NOT EXISTS pasta_legacy_imported (version INTEGER)")?;
                tx.commit()?;
                Value::Null
            }
            Request::Ocr { id, text } => {
                let tx=self.conn.transaction()?;
                tx.execute("UPDATE items SET ocr_text=? WHERE id=?",params![text,id])?;
                if let Some(row)=tx.query_row(&format!("SELECT {COLUMNS} FROM items WHERE id=?"),[&id],item).optional()? {
                    let (full,initials)=row.pinyin();
                    tx.execute("UPDATE items SET pinyin_full=?,pinyin_initials=? WHERE id=?",params![full,initials,id])?;
                }
                tx.commit()?;
                Value::Null
            }
            Request::Pin { id, pinned, date } => {
                self.conn.execute(
                    "UPDATE items SET pinned=?,pinned_at=? WHERE id=?",
                    params![pinned, date, id],
                )?;
                Value::Null
            }
            Request::Touch { id, date } => {
                self.conn
                    .execute("UPDATE items SET date=? WHERE id=?", params![date, id])?;
                Value::Null
            }
            Request::Delete { ids } => {
                let tx = self.conn.transaction()?;
                {
                    let mut st = tx.prepare("DELETE FROM items WHERE id=?")?;
                    for id in ids {
                        st.execute([id])?;
                    }
                }
                tx.commit()?;
                Value::Null
            }
            Request::Clear => {
                self.conn.execute("DELETE FROM items WHERE pinned=0", [])?;
                Value::Null
            }
            Request::Load => return Ok(serde_json::to_vec(&self.load_items()?)?),
            Request::Pending => {
                let mut st = self.conn.prepare(
                    "SELECT id FROM items WHERE kind='image' AND (ocr_text IS NULL OR ocr_text='')",
                )?;
                json!(
                    st.query_map([], |r| r.get::<_, String>(0))?
                        .collect::<rusqlite::Result<Vec<_>>>()?
                )
            }
            Request::Empty => json!(self.conn.query_row(
                "SELECT NOT EXISTS(SELECT 1 FROM items)",
                [],
                |r| r.get::<_, bool>(0)
            )?),
            Request::Rtf { id } => {
                return Ok(self
                    .conn
                    .query_row("SELECT rtf FROM items WHERE id=?", [id], |r| {
                        r.get::<_, Option<Vec<u8>>>(0)
                    })
                    .optional()?
                    .flatten()
                    .unwrap_or_default());
            }
            Request::Export { path } => {
                self.export_zip(&path)?;
                Value::Null
            }
            Request::Import { path } => json!(self.import_zip(&path)?),
            Request::Checkpoint => {
                self.checkpoint()?;
                Value::Null
            }
            Request::Merge { path } => json!(self.merge(&path)?),
        };
        Ok(serde_json::to_vec(&response)?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn persisted_pinyin_tracks_source_and_version() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("history.db");
        let mut db = History::open(&path)?;
        let insert = json!({"op":"insert","item":{"id":"a","kind":"text","text":"剪贴板","date":1,"pinned":false}});
        db.request(&serde_json::to_vec(&insert)?, None)?;
        let cached = |db: &History| {
            db.conn.query_row(
                "SELECT pinyin_full,pinyin_initials FROM items WHERE id='a'",
                [],
                |r| {
                    Ok((
                        r.get::<_, Option<String>>(0)?,
                        r.get::<_, Option<String>>(1)?,
                    ))
                },
            )
        };
        assert_eq!(
            cached(&db)?,
            (Some("jiantieban".into()), Some("jtb".into()))
        );
        db.conn.execute("UPDATE items SET text='发票'", [])?;
        assert_eq!(cached(&db)?, (None, None));
        db.load_items()?;
        assert_eq!(cached(&db)?, (Some("fapiao".into()), Some("fp".into())));
        db.conn.execute("UPDATE items SET kind='image'", [])?;
        db.request(
            &serde_json::to_vec(&json!({"op":"ocr","id":"a","text":"剪贴板"}))?,
            None,
        )?;
        assert!(cached(&db)?.1.unwrap().ends_with("jtb"));
        db.conn
            .execute("UPDATE items SET kind='text',text='!!!'", [])?;
        db.conn.execute(
            "UPDATE items SET pinyin_full='stale',pinyin_initials='x'",
            [],
        )?;
        db.conn
            .execute("UPDATE pasta_pinyin_version SET version='old'", [])?;
        drop(db);
        let mut db = History::open(&path)?;
        assert_eq!(cached(&db)?, (None, None));
        db.load_items()?;
        assert_eq!(cached(&db)?, (Some(String::new()), Some(String::new())));
        Ok(())
    }
    #[test]
    fn old_fts_upgrade_and_downgrade_preserve_existing_rows() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("history.db");
        let id = "00000000-0000-4000-8000-000000000001";
        let legacy_fts = "CREATE VIRTUAL TABLE IF NOT EXISTS items_fts USING fts5(text,content='items',content_rowid='rowid',tokenize='trigram');
            CREATE TRIGGER IF NOT EXISTS items_ai AFTER INSERT ON items BEGIN INSERT INTO items_fts(rowid,text) VALUES(new.rowid,new.text); END;
            CREATE TRIGGER IF NOT EXISTS items_ad AFTER DELETE ON items BEGIN INSERT INTO items_fts(items_fts,rowid,text) VALUES('delete',old.rowid,old.text); END;
            CREATE TRIGGER IF NOT EXISTS items_au AFTER UPDATE OF text ON items BEGIN INSERT INTO items_fts(items_fts,rowid,text) VALUES('delete',old.rowid,old.text); INSERT INTO items_fts(rowid,text) VALUES(new.rowid,new.text); END;";
        let conn = Connection::open(&path)?;
        conn.execute_batch("CREATE TABLE items(id TEXT PRIMARY KEY,kind TEXT,text TEXT,rtf BLOB,pinned INTEGER,date REAL,source_bundle_id TEXT)")?;
        conn.execute_batch(legacy_fts)?;
        conn.execute(
            "INSERT INTO items VALUES(?,'image','legacy text',X'FF',1,42,NULL)",
            [id],
        )?;
        drop(conn);
        fs::create_dir(dir.path().join("images"))?;
        fs::write(dir.path().join(format!("images/{id}.png")), [1, 2, 3])?;
        let mut db = History::open(&path)?;
        let rows: Value = serde_json::from_slice(&db.request(br#"{"op":"load"}"#, None)?)?;
        assert_eq!(rows[0]["image_byte_count"], 3);
        assert_eq!(rows[0]["pinned_at"], 42.0);
        assert_eq!(
            db.conn.query_row(
                "SELECT count(*) FROM sqlite_master WHERE name GLOB 'items_fts*'",
                [],
                |r| r.get::<_, i64>(0)
            )?,
            0
        );
        assert_eq!(
            db.conn
                .query_row("SELECT rtf FROM items", [], |r| r.get::<_, Vec<u8>>(0))?,
            vec![255]
        );
        // The exact legacy trigger definitions cannot re-enable indexing.
        db.conn.execute_batch(legacy_fts)?;
        db.conn.execute("UPDATE items SET text='updated'", [])?;
        assert_eq!(db.conn.execute("DELETE FROM items", [])?, 1);
        drop(db);
        let db = History::open(&path)?;
        assert_eq!(
            db.conn.query_row(
                "SELECT count(*) FROM sqlite_master WHERE name GLOB 'items_fts*'",
                [],
                |r| r.get::<_, i64>(0)
            )?,
            0
        );
        Ok(())
    }
}
