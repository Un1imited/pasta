//! Pasta backup archives contain history.db and the external images directory.
use crate::history::{History, Result};
use std::{fs, io, path::Path, process::Command};
use tempfile::{NamedTempFile, tempdir};

fn ditto(args: &[&std::ffi::OsStr]) -> Result<()> {
    let status = Command::new("/usr/bin/ditto").args(args).status()?;
    if !status.success() {
        return Err(format!("ditto exited with {status}").into());
    }
    Ok(())
}
impl History {
    pub(crate) fn export_zip(&self, dest: &Path) -> Result<()> {
        self.checkpoint()?;
        let staging = tempdir()?;
        fs::copy(&self.path, staging.path().join("history.db"))?;
        let images = self.path.with_file_name("images");
        ditto(&[
            images.as_os_str(),
            staging.path().join("images").as_os_str(),
        ])?;
        let parent = dest.parent().ok_or("invalid backup destination")?;
        let zip = NamedTempFile::new_in(parent)?;
        ditto(&[
            "-c".as_ref(),
            "-k".as_ref(),
            staging.path().as_os_str(),
            zip.path().as_os_str(),
        ])?;
        zip.persist(dest)?;
        Ok(())
    }

    pub(crate) fn import_zip(&mut self, zip: &Path) -> Result<usize> {
        let staging = tempdir()?;
        ditto(&[
            "-x".as_ref(),
            "-k".as_ref(),
            zip.as_os_str(),
            staging.path().as_os_str(),
        ])?;
        let src = staging.path().join("history.db");
        if !fs::symlink_metadata(&src)?.file_type().is_file() {
            return Err("invalid backup database".into());
        }
        let incoming = staging.path().join("images");
        let dest = self.path.with_file_name("images");
        let mut installed = Vec::new();
        let result = (|| {
            if incoming.try_exists()? {
                if !fs::symlink_metadata(&incoming)?.is_dir() {
                    return Err("invalid backup images directory".into());
                }
                for ent in fs::read_dir(incoming)? {
                    let ent = ent?;
                    if !ent.file_type()?.is_file() || ent.path().extension() != Some("png".as_ref())
                    {
                        continue;
                    }
                    let target = dest.join(ent.file_name());
                    if target.try_exists()? {
                        continue;
                    }
                    let mut tmp = NamedTempFile::new_in(&dest)?;
                    io::copy(&mut fs::File::open(ent.path())?, tmp.as_file_mut())?;
                    match tmp.persist_noclobber(&target) {
                        Ok(_) => installed.push(target),
                        Err(e) if e.error.kind() == io::ErrorKind::AlreadyExists => (),
                        Err(e) => return Err(e.into()),
                    }
                }
            }
            // A checkpointed WAL archive has no sidecar files. SQLite may need
            // to create them while opening the extracted private copy.
            let source = rusqlite::Connection::open_with_flags(
                &src,
                rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE,
            )?;
            self.merge_connection(source)
        })();
        if result.is_err() {
            for f in installed {
                fs::remove_file(f)?;
            }
        }
        result
    }
}
