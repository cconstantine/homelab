//! Reference solution, used only to check the hidden tests. `MUTANT=<name>` at
//! compile time breaks it in one deliberate way; the tests must notice.
//!
//! One file, `db`: a list of records, each one transaction. The first holds
//! everything that was live when the file was made. `open` and `compact` write
//! a fresh file and rename it into place, so nothing recovered depends on
//! writes that may never have reached the disk.

pub mod storage;

use std::collections::{BTreeMap, BTreeSet};
use std::io;
use std::ops::Bound;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, RwLock};

use storage::Storage;

fn mutant(name: &str) -> bool {
    option_env!("MUTANT") == Some(name)
}

pub type Result<T> = std::result::Result<T, Error>;

#[derive(Debug)]
pub enum Error {
    Io(io::Error),
    Corrupt(String),
    Conflict,
    Poisoned,
}

impl From<io::Error> for Error {
    fn from(e: io::Error) -> Self {
        Error::Io(e)
    }
}

const FILE: &str = "db";
const TMP: &str = "db.tmp";
const MAGIC: &[u8; 4] = b"CKV1";
/// magic, payload length, sequence number, payload crc, crc of the former
const HEADER: usize = 4 + 8 + 8 + 4 + 4;

type Writes = BTreeMap<Vec<u8>, Option<Arc<[u8]>>>;
type Versions = Vec<(u64, Option<Arc<[u8]>>)>;

struct State {
    seq: u64,
    keys: BTreeMap<Vec<u8>, Versions>,
    /// Snapshots in use, with how many transactions hold each.
    active: BTreeMap<u64, usize>,
    /// Keys with more than one version, or only a tombstone.
    stale: BTreeSet<Vec<u8>>,
}

struct Log {
    len: u64,
    poisoned: bool,
}

struct Inner {
    storage: Arc<dyn Storage>,
    /// Held for a whole commit or compaction, storage I/O included.
    log: Mutex<Log>,
    /// Never held during storage I/O.
    state: RwLock<State>,
}

#[derive(Clone)]
pub struct Db {
    inner: Arc<Inner>,
}

pub struct Txn {
    inner: Arc<Inner>,
    snapshot: u64,
    writes: Writes,
}

const fn crc_table() -> [u32; 256] {
    let mut table = [0; 256];
    let mut i = 0;
    while i < 256 {
        let mut c = i as u32;
        let mut k = 0;
        while k < 8 {
            c = if c & 1 == 1 { 0xEDB8_8320 ^ (c >> 1) } else { c >> 1 };
            k += 1;
        }
        table[i] = c;
        i += 1;
    }
    table
}
static CRC: [u32; 256] = crc_table();

fn crc32(data: &[u8]) -> u32 {
    !data.iter().fold(!0, |c, b| CRC[((c ^ u32::from(*b)) & 0xff) as usize] ^ (c >> 8))
}

fn encode<'a>(seq: u64, writes: impl Iterator<Item = (&'a [u8], Option<&'a [u8]>)>) -> Vec<u8> {
    let mut payload = Vec::new();
    for (key, value) in writes {
        payload.push(u8::from(value.is_some()));
        payload.extend((key.len() as u64).to_le_bytes());
        payload.extend(key);
        if let Some(value) = value {
            payload.extend((value.len() as u64).to_le_bytes());
            payload.extend(value);
        }
    }
    let mut record = Vec::with_capacity(HEADER + payload.len());
    record.extend(MAGIC);
    record.extend((payload.len() as u64).to_le_bytes());
    record.extend(seq.to_le_bytes());
    record.extend(crc32(&payload).to_le_bytes());
    record.extend(crc32(&record).to_le_bytes());
    record.extend(payload);
    record
}

fn take<'a>(data: &mut &'a [u8], n: usize) -> Option<&'a [u8]> {
    let (head, tail) = data.split_at_checked(n)?;
    *data = tail;
    Some(head)
}

fn take_u64(data: &mut &[u8]) -> Option<u64> {
    Some(u64::from_le_bytes(take(data, 8)?.try_into().ok()?))
}

fn take_bytes<'a>(data: &mut &'a [u8]) -> Option<&'a [u8]> {
    let n = usize::try_from(take_u64(data)?).ok()?;
    take(data, n)
}

/// The record at the start of `data`: its sequence number, payload and rest.
fn record(mut data: &[u8]) -> Option<(u64, &[u8], &[u8])> {
    let header = take(&mut data, HEADER)?;
    if !header.starts_with(MAGIC) {
        return None;
    }
    let crc = |at: usize| Some(u32::from_le_bytes(header.get(at..at + 4)?.try_into().ok()?));
    if crc32(&header[..24]) != crc(24)? {
        return None;
    }
    let mut fields = &header[4..];
    let len = usize::try_from(take_u64(&mut fields)?).ok()?;
    let seq = take_u64(&mut fields)?;
    let payload = take(&mut data, len)?;
    (crc32(payload) == crc(20)?).then_some((seq, payload, data))
}

fn decode(mut payload: &[u8]) -> Option<Writes> {
    let mut writes = Writes::new();
    while !payload.is_empty() {
        let tag = take(&mut payload, 1)?[0];
        let key = take_bytes(&mut payload)?.to_vec();
        let value = if tag == 1 { Some(Arc::from(take_bytes(&mut payload)?)) } else { None };
        writes.insert(key, value);
    }
    Some(writes)
}

fn read_all(storage: &dyn Storage, name: &str) -> io::Result<Vec<u8>> {
    let mut data = vec![0; storage.len(name)? as usize];
    let mut at = 0;
    while at < data.len() {
        let n = storage.read_at(name, at as u64, &mut data[at..])?;
        if n == 0 {
            if mutant("short_reads") { break; }
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
        at += n;
        if mutant("short_reads") { break; }
    }
    Ok(data)
}

/// Writes a new file holding just `live` and puts it in place of the old one.
fn rewrite(storage: &dyn Storage, seq: u64, live: &BTreeMap<Vec<u8>, Arc<[u8]>>) -> io::Result<u64> {
    let record = encode(seq, live.iter().map(|(k, v)| (&k[..], Some(&v[..]))));
    if storage.list()?.iter().any(|n| n == TMP) {
        storage.remove(TMP)?;
    }
    storage.write_at(TMP, 0, &record)?;
    if !mutant("no_tmp_sync") {
        storage.sync(TMP)?;
    }
    if mutant("remove_first") && storage.list()?.iter().any(|n| n == FILE) {
        storage.remove(FILE)?;
    }
    storage.rename(TMP, FILE)?;
    if !mutant("no_dir_sync") {
        storage.sync_dir()?;
    }
    Ok(record.len() as u64)
}

fn recover(data: &[u8]) -> Result<(u64, BTreeMap<Vec<u8>, Arc<[u8]>>, bool)> {
    let corrupt = |what: &str| Error::Corrupt(what.to_string());
    let (mut seq, mut live) = (0, BTreeMap::new());
    let (mut rest, mut first, mut torn) = (data, true, false);
    while !rest.is_empty() {
        let Some((s, payload, tail)) = record(rest) else {
            torn = true;
            // The file was synced before it was renamed into place, so its
            // first record can't be torn; nor can one with another after it.
            let later = (1..rest.len()).any(|at| record(&rest[at..]).is_some_and(|r| r.0 > seq));
            if !mutant("ignore_damage") && (first || later) {
                return Err(corrupt("damaged record"));
            }
            if mutant("torn_is_corrupt") {
                return Err(corrupt("torn"));
            }
            break;
        };
        for (key, value) in decode(payload).ok_or_else(|| corrupt("bad payload"))? {
            match value {
                Some(value) => live.insert(key, value),
                None => live.remove(&key),
            };
        }
        (seq, rest, first) = (s, tail, false);
    }
    if first && !mutant("ignore_damage") {
        return Err(corrupt("empty file"));
    }
    Ok((seq, live, torn))
}

fn relock<T>(guard: std::result::Result<T, PoisonError<T>>) -> T {
    guard.unwrap_or_else(PoisonError::into_inner)
}

impl Db {
    pub fn open(storage: Arc<dyn Storage>) -> Result<Db> {
        let exists = storage.list()?.iter().any(|n| n == FILE);
        let (seq, live, torn) =
            if exists { recover(&read_all(&*storage, FILE)?)? } else { (0, BTreeMap::new(), true) };
        let len = if mutant("reuse_file") && !torn {
            storage.len(FILE)?
        } else {
            rewrite(&*storage, seq, &live)?
        };
        let keys = live.into_iter().map(|(k, v)| (k, vec![(seq, Some(v))])).collect();
        Ok(Db {
            inner: Arc::new(Inner {
                storage,
                log: Mutex::new(Log { len, poisoned: false }),
                state: RwLock::new(State { seq, keys, active: BTreeMap::new(), stale: BTreeSet::new() }),
            }),
        })
    }

    pub fn begin(&self) -> Txn {
        let mut state = relock(self.inner.state.write());
        let snapshot = state.seq;
        *state.active.entry(snapshot).or_default() += 1;
        Txn { inner: self.inner.clone(), snapshot, writes: Writes::new() }
    }

    pub fn compact(&self) -> Result<()> {
        let mut log = relock(self.inner.log.lock());
        if log.poisoned {
            return Err(Error::Poisoned);
        }
        // The log lock keeps commits out, so this stays the latest state.
        let (seq, live) = {
            let state = relock(self.inner.state.read());
            let live = state.keys.iter().filter_map(|(k, v)| Some((k.clone(), v.last()?.1.clone()?)));
            (state.seq, live.collect())
        };
        let held = mutant("compact_blocks").then(|| relock(self.inner.state.write()));
        match rewrite(&*self.inner.storage, seq, &live) {
            Ok(len) => log.len = len,
            Err(e) => {
                log.poisoned = true;
                return Err(e.into());
            }
        }
        drop(held);
        if mutant("compact_drops_history") {
            let mut state = relock(self.inner.state.write());
            for versions in state.keys.values_mut() {
                versions.drain(..versions.len() - 1);
                versions[0].0 = 0;
            }
        }
        Ok(())
    }
}

impl State {
    fn get(&self, key: &[u8], snapshot: u64) -> Option<&Arc<[u8]>> {
        self.keys.get(key)?.iter().rev().find(|v| v.0 <= snapshot)?.1.as_ref()
    }

    /// Drops versions no transaction can see or conflict with.
    fn collect_garbage(&mut self) {
        let oldest = self.active.keys().next().copied().unwrap_or(self.seq);
        let keys = &mut self.keys;
        self.stale.retain(|key| {
            let Some(versions) = keys.get_mut(key) else { return false };
            let visible = versions.iter().rposition(|v| v.0 <= oldest).unwrap_or(0);
            versions.drain(..visible);
            if versions.len() == 1 && versions[0].0 <= oldest && versions[0].1.is_none() {
                keys.remove(key);
                return false;
            }
            versions.len() > 1 || versions[0].1.is_none()
        });
    }
}

impl Txn {
    pub fn get(&self, key: &[u8]) -> Result<Option<Vec<u8>>> {
        if let Some(value) = self.writes.get(key) {
            return Ok(value.as_ref().map(|v| v.to_vec()));
        }
        Ok(relock(self.inner.state.read()).get(key, self.snapshot).map(|v| v.to_vec()))
    }

    pub fn put(&mut self, key: &[u8], value: &[u8]) -> Result<()> {
        self.writes.insert(key.to_vec(), Some(Arc::from(value)));
        Ok(())
    }

    pub fn delete(&mut self, key: &[u8]) -> Result<()> {
        self.writes.insert(key.to_vec(), None);
        Ok(())
    }

    pub fn scan(&self, start: Bound<&[u8]>, end: Bound<&[u8]>) -> Result<Vec<(Vec<u8>, Vec<u8>)>> {
        use Bound::{Excluded, Included, Unbounded};
        // BTreeMap::range panics on these.
        match (start, end) {
            (Included(s), Included(e)) if s > e => return Ok(Vec::new()),
            (Included(s) | Excluded(s), Excluded(e)) | (Excluded(s), Included(e)) if s >= e => {
                return Ok(Vec::new());
            }
            (Included(_) | Excluded(_) | Unbounded, _) => {}
        }
        let mut found: BTreeMap<Vec<u8>, Arc<[u8]>> = BTreeMap::new();
        {
            let state = relock(self.inner.state.read());
            for (key, _) in state.keys.range::<[u8], _>((start, end)) {
                if let Some(value) = state.get(key, self.snapshot) {
                    found.insert(key.clone(), value.clone());
                }
            }
        }
        for (key, value) in self.writes.range::<[u8], _>((start, end)) {
            match value {
                Some(value) => found.insert(key.clone(), value.clone()),
                None => found.remove(key),
            };
        }
        Ok(found.into_iter().map(|(k, v)| (k, v.to_vec())).collect())
    }

    pub fn commit(mut self) -> Result<()> {
        if self.writes.is_empty() {
            return Ok(());
        }
        let inner = self.inner.clone();
        let mut log: MutexGuard<Log> = relock(inner.log.lock());
        if log.poisoned && !mutant("no_poison") {
            return Err(Error::Poisoned);
        }
        // Nothing else can commit while we hold the log lock.
        let seq = {
            let state = relock(inner.state.read());
            let newer = |key| state.keys.get(key).and_then(|v| v.last()).is_some_and(|v| v.0 > self.snapshot);
            if !mutant("no_conflicts") && self.writes.keys().any(newer) {
                return Err(Error::Conflict);
            }
            state.seq + 1
        };
        let record = encode(seq, self.writes.iter().map(|(k, v)| (&k[..], v.as_deref())));
        let held = mutant("commit_blocks").then(|| relock(inner.state.write()));
        let written = inner.storage.write_at(FILE, log.len, &record).and_then(|()| {
            if mutant("no_sync") { Ok(()) } else { inner.storage.sync(FILE) }
        });
        drop(held);
        if let Err(e) = written {
            log.poisoned = true;
            return Err(e.into());
        }
        log.len += record.len() as u64;
        let mut state = relock(inner.state.write());
        state.seq = seq;
        for (key, value) in std::mem::take(&mut self.writes) {
            state.stale.insert(key.clone());
            state.keys.entry(key).or_default().push((seq, value));
        }
        state.collect_garbage();
        Ok(())
    }

    pub fn rollback(self) {}
}

impl Drop for Txn {
    fn drop(&mut self) {
        let mut state = relock(self.inner.state.write());
        if let Some(count) = state.active.get_mut(&self.snapshot) {
            *count -= 1;
            if *count == 0 {
                state.active.remove(&self.snapshot);
            }
        }
    }
}
