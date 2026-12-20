//! A crash-safe, transactional key-value store. See SPEC.md.

pub mod storage;

use std::io;
use std::ops::Bound;
use std::sync::Arc;

use storage::Storage;

pub type Result<T> = std::result::Result<T, Error>;

#[derive(Debug)]
pub enum Error {
    /// The storage failed.
    Io(io::Error),
    /// Stored data is damaged.
    Corrupt(String),
    /// Another transaction committed a write to the same key first.
    Conflict,
    /// An earlier storage failure stopped this `Db` from accepting writes.
    Poisoned,
}

/// A handle to an open database. Clones share the same database.
#[derive(Clone)]
pub struct Db {
    // Yours to design.
}

/// A transaction. Dropping it without committing rolls it back.
pub struct Txn {
    // Yours to design.
}

impl Db {
    pub fn open(storage: Arc<dyn Storage>) -> Result<Db> {
        let _ = storage;
        todo!()
    }

    pub fn begin(&self) -> Txn {
        todo!()
    }

    pub fn compact(&self) -> Result<()> {
        todo!()
    }
}

impl Txn {
    pub fn get(&self, key: &[u8]) -> Result<Option<Vec<u8>>> {
        let _ = key;
        todo!()
    }

    pub fn put(&mut self, key: &[u8], value: &[u8]) -> Result<()> {
        let _ = (key, value);
        todo!()
    }

    pub fn delete(&mut self, key: &[u8]) -> Result<()> {
        let _ = key;
        todo!()
    }

    pub fn scan(&self, start: Bound<&[u8]>, end: Bound<&[u8]>) -> Result<Vec<(Vec<u8>, Vec<u8>)>> {
        let _ = (start, end);
        todo!()
    }

    pub fn commit(self) -> Result<()> {
        todo!()
    }

    pub fn rollback(self) {
        todo!()
    }
}
