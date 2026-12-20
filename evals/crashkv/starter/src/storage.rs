//! The disk, as the database sees it. Do not change this file: the hidden
//! tests replace it with their own copy and supply their own `Storage`.

use std::collections::BTreeMap;
use std::io;
use std::sync::Mutex;

/// A flat directory of files.
///
/// Every change is visible to later reads at once, but survives a power cut
/// only once it is durable:
///
/// * **File contents** (`write_at`, `truncate`) are durable once a later
///   `sync` of that file returns `Ok`. Until then a power cut may keep or lose
///   each change independently of the others, in any combination. A single
///   `write_at` may be partly kept: each 512-byte-aligned sector of it
///   survives or not on its own. If a later part survives and an earlier one
///   doesn't, the gap reads as the old contents, or zeros past the old end.
/// * **Names** (creating, renaming or removing a file) are durable once a
///   later `sync_dir` returns `Ok`. Until then a power cut keeps some prefix
///   of the name changes, in the order they were made. `sync` does not make a
///   file's name durable, and `sync_dir` does not make contents durable.
/// * **A failed `sync`** may have lost the changes it was meant to save, for
///   good: reads still return them, and a later `sync` of the same file may
///   return `Ok` without saving them.
///
/// Any method may fail with an `io::Error`.
pub trait Storage: Send + Sync + 'static {
    /// Names of all files, in no particular order.
    fn list(&self) -> io::Result<Vec<String>>;
    /// Length of a file. `NotFound` if there is none.
    fn len(&self, name: &str) -> io::Result<u64>;
    /// Reads at `offset` into `buf` and returns how many bytes were read,
    /// which may be fewer than asked for, as with `std::io::Read`. 0 means
    /// end of file (or an empty `buf`). `NotFound` if there is no such file.
    fn read_at(&self, name: &str, offset: u64, buf: &mut [u8]) -> io::Result<usize>;
    /// Writes all of `data` at `offset`, creating the file if needed and
    /// filling any gap before `offset` with zeros.
    fn write_at(&self, name: &str, offset: u64, data: &[u8]) -> io::Result<()>;
    /// Shortens a file, or extends it with zeros. `NotFound` if there is none.
    fn truncate(&self, name: &str, len: u64) -> io::Result<()>;
    /// Makes a file's contents durable.
    fn sync(&self, name: &str) -> io::Result<()>;
    /// Renames a file, atomically replacing `to` if it exists.
    fn rename(&self, from: &str, to: &str) -> io::Result<()>;
    /// Removes a file. `NotFound` if there is none.
    fn remove(&self, name: &str) -> io::Result<()>;
    /// Makes all name changes so far durable.
    fn sync_dir(&self) -> io::Result<()>;
}

/// A simple in-memory `Storage` that never fails and knows nothing of power
/// cuts. Enough to get started with.
#[derive(Default)]
pub struct MemStorage {
    files: Mutex<BTreeMap<String, Vec<u8>>>,
}

impl MemStorage {
    pub fn new() -> Self {
        Self::default()
    }
}

fn not_found(name: &str) -> io::Error {
    io::Error::new(io::ErrorKind::NotFound, name.to_string())
}

impl Storage for MemStorage {
    fn list(&self) -> io::Result<Vec<String>> {
        Ok(self.files.lock().unwrap().keys().cloned().collect())
    }
    fn len(&self, name: &str) -> io::Result<u64> {
        let files = self.files.lock().unwrap();
        files.get(name).map(|f| f.len() as u64).ok_or_else(|| not_found(name))
    }
    fn read_at(&self, name: &str, offset: u64, buf: &mut [u8]) -> io::Result<usize> {
        let files = self.files.lock().unwrap();
        let file = files.get(name).ok_or_else(|| not_found(name))?;
        let start = (offset as usize).min(file.len());
        let n = buf.len().min(file.len() - start);
        buf[..n].copy_from_slice(&file[start..start + n]);
        Ok(n)
    }
    fn write_at(&self, name: &str, offset: u64, data: &[u8]) -> io::Result<()> {
        let mut files = self.files.lock().unwrap();
        let file = files.entry(name.to_string()).or_default();
        let end = offset as usize + data.len();
        if file.len() < end {
            file.resize(end, 0);
        }
        file[offset as usize..end].copy_from_slice(data);
        Ok(())
    }
    fn truncate(&self, name: &str, len: u64) -> io::Result<()> {
        let mut files = self.files.lock().unwrap();
        files.get_mut(name).ok_or_else(|| not_found(name))?.resize(len as usize, 0);
        Ok(())
    }
    fn sync(&self, name: &str) -> io::Result<()> {
        self.len(name).map(|_| ())
    }
    fn rename(&self, from: &str, to: &str) -> io::Result<()> {
        let mut files = self.files.lock().unwrap();
        let file = files.remove(from).ok_or_else(|| not_found(from))?;
        files.insert(to.to_string(), file);
        Ok(())
    }
    fn remove(&self, name: &str) -> io::Result<()> {
        let mut files = self.files.lock().unwrap();
        files.remove(name).map(|_| ()).ok_or_else(|| not_found(name))
    }
    fn sync_dir(&self) -> io::Result<()> {
        Ok(())
    }
}
