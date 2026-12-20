//! The hidden tests. points.json gives each test's worth; score.py runs each
//! in a process of its own, so a hang or an abort costs only that test.

use std::collections::BTreeMap;
use std::io;
use std::ops::Bound::{self, Excluded, Included, Unbounded};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::channel;
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::Duration;

use crashkv::storage::Storage;
use crashkv::{Db, Error};

// ---------------------------------------------------------------- the disk

#[derive(Clone)]
enum Change {
    Write(usize, Vec<u8>),
    Truncate(usize),
}

#[derive(Clone)]
enum Name {
    Set(String, usize),
    Remove(String),
    Rename(String, String, usize),
}

#[derive(Clone, Default)]
struct Inode {
    current: Vec<u8>,
    durable: Vec<u8>,
    pending: Vec<Change>,
}

#[derive(Clone, Default)]
struct Disk {
    inodes: Vec<Inode>,
    names: BTreeMap<String, usize>,
    durable_names: BTreeMap<String, usize>,
    pending_names: Vec<Name>,
    ops: u64,
    syncs: u64,
    cut_at: Option<u64>,
    fail_write: bool,
    fail_sync: bool,
    fail_reads: bool,
    off: bool,
}

/// What a power cut keeps of the changes that weren't durable.
#[derive(Clone, Copy, Debug)]
enum Keep {
    Nothing,
    Everything,
    NamesOnly,
    ContentsOnly,
    Random(u64),
}

struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
    fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }
}

fn apply(data: &mut Vec<u8>, at: usize, bytes: &[u8]) {
    if data.len() < at + bytes.len() {
        data.resize(at + bytes.len(), 0);
    }
    data[at..at + bytes.len()].copy_from_slice(bytes);
}

fn apply_name(names: &mut BTreeMap<String, usize>, change: &Name) {
    match change {
        Name::Set(n, i) => drop(names.insert(n.clone(), *i)),
        Name::Remove(n) => drop(names.remove(n)),
        Name::Rename(from, to, i) => {
            names.remove(from);
            names.insert(to.clone(), *i);
        }
    }
}

fn power_off() -> io::Error {
    io::Error::other("power is off")
}

impl Disk {
    /// Counts a change; true if the power goes out during it.
    fn op(&mut self) -> io::Result<bool> {
        if self.off {
            return Err(power_off());
        }
        self.ops += 1;
        self.off = self.cut_at == Some(self.ops);
        Ok(self.off)
    }
    fn inode(&self, name: &str) -> io::Result<usize> {
        if self.off {
            return Err(power_off());
        }
        self.names.get(name).copied().ok_or_else(|| io::ErrorKind::NotFound.into())
    }
    fn name(&mut self, change: Name) {
        apply_name(&mut self.names, &change);
        self.pending_names.push(change);
    }
    fn after_cut(&self, keep: Keep) -> Disk {
        let mut rng = Rng(match keep {
            Keep::Random(seed) => seed,
            _ => 0,
        });
        let mut disk = Disk { durable_names: self.durable_names.clone(), ..Disk::default() };
        let names = match keep {
            Keep::Nothing | Keep::ContentsOnly => 0,
            Keep::Everything | Keep::NamesOnly => self.pending_names.len(),
            Keep::Random(_) => rng.below(self.pending_names.len() as u64 + 1) as usize,
        };
        for change in &self.pending_names[..names] {
            apply_name(&mut disk.durable_names, change);
        }
        let mut kept = || match keep {
            Keep::Nothing | Keep::NamesOnly => false,
            Keep::Everything | Keep::ContentsOnly => true,
            Keep::Random(_) => rng.below(2) == 0,
        };
        for inode in &self.inodes {
            let mut data = inode.durable.clone();
            for change in &inode.pending {
                match change {
                    Change::Truncate(len) => {
                        if kept() {
                            data.resize(*len, 0);
                        }
                    }
                    Change::Write(at, bytes) => {
                        let mut done = 0;
                        while done < bytes.len() {
                            let end = bytes.len().min((at + done) / 512 * 512 + 512 - at);
                            if kept() {
                                apply(&mut data, at + done, &bytes[done..end]);
                            }
                            done = end;
                        }
                    }
                }
            }
            disk.inodes.push(Inode { current: data.clone(), durable: data, pending: vec![] });
        }
        disk.names = disk.durable_names.clone();
        disk
    }
}

#[derive(Clone, Default)]
struct Sim(Arc<SimInner>);

#[derive(Default)]
struct SimInner {
    disk: Mutex<Disk>,
    /// Reads return at most this many bytes, if not 0.
    max_read: AtomicU64,
    /// While set, syncs wait.
    gate: Mutex<bool>,
    gate_changed: Condvar,
    waiting: AtomicBool,
}

impl Sim {
    fn with<T>(&self, f: impl FnOnce(&mut Disk) -> T) -> T {
        f(&mut self.0.disk.lock().unwrap_or_else(|e| e.into_inner()))
    }
    fn cut(&self, keep: Keep) -> Sim {
        let disk = self.with(|d| d.after_cut(keep));
        Sim::from(disk)
    }
    fn from(disk: Disk) -> Sim {
        Sim(Arc::new(SimInner { disk: Mutex::new(disk), ..SimInner::default() }))
    }
    fn copy(&self) -> Sim {
        Sim::from(self.with(|d| d.clone()))
    }
    fn set_gate(&self, closed: bool) {
        *self.0.gate.lock().unwrap() = closed;
        self.0.gate_changed.notify_all();
    }
    fn wait_for_sync(&self) {
        for _ in 0..1000 {
            if self.0.waiting.load(Ordering::SeqCst) {
                return;
            }
            thread::sleep(Duration::from_millis(5));
        }
        panic!("nothing was synced");
    }
    fn pass_gate(&self) {
        let mut closed = self.0.gate.lock().unwrap();
        while *closed {
            self.0.waiting.store(true, Ordering::SeqCst);
            closed = self.0.gate_changed.wait(closed).unwrap();
        }
    }
    fn total_len(&self) -> usize {
        self.with(|d| d.names.values().map(|i| d.inodes[*i].current.len()).sum())
    }
}

impl Storage for Sim {
    fn list(&self) -> io::Result<Vec<String>> {
        self.with(|d| if d.off { Err(power_off()) } else { Ok(d.names.keys().cloned().collect()) })
    }
    fn len(&self, name: &str) -> io::Result<u64> {
        self.with(|d| Ok(d.inodes[d.inode(name)?].current.len() as u64))
    }
    fn read_at(&self, name: &str, offset: u64, buf: &mut [u8]) -> io::Result<usize> {
        let max = match self.0.max_read.load(Ordering::SeqCst) {
            0 => usize::MAX,
            n => n as usize,
        };
        self.with(|d| {
            let data = &d.inodes[d.inode(name)?].current;
            if d.fail_reads {
                return Err(io::Error::other("read failed"));
            }
            let start = usize::try_from(offset).unwrap_or(usize::MAX).min(data.len());
            let n = buf.len().min(data.len() - start).min(max);
            buf[..n].copy_from_slice(&data[start..start + n]);
            Ok(n)
        })
    }
    fn write_at(&self, name: &str, offset: u64, data: &[u8]) -> io::Result<()> {
        self.with(|d| {
            let cut = d.op()?;
            if std::mem::take(&mut d.fail_write) {
                return Err(io::Error::other("write failed"));
            }
            if !d.names.contains_key(name) {
                d.inodes.push(Inode::default());
                let inode = d.inodes.len() - 1;
                d.name(Name::Set(name.to_string(), inode));
            }
            let i = d.names[name];
            apply(&mut d.inodes[i].current, offset as usize, data);
            d.inodes[i].pending.push(Change::Write(offset as usize, data.to_vec()));
            if cut { Err(power_off()) } else { Ok(()) }
        })
    }
    fn truncate(&self, name: &str, len: u64) -> io::Result<()> {
        self.with(|d| {
            let i = d.inode(name)?;
            let cut = d.op()?;
            d.inodes[i].current.resize(len as usize, 0);
            d.inodes[i].pending.push(Change::Truncate(len as usize));
            if cut { Err(power_off()) } else { Ok(()) }
        })
    }
    fn sync(&self, name: &str) -> io::Result<()> {
        self.pass_gate();
        self.with(|d| {
            let i = d.inode(name)?;
            if d.op()? {
                return Err(power_off());
            }
            d.syncs += 1;
            if std::mem::take(&mut d.fail_sync) {
                // As Linux does: the changes are marked clean, never saved.
                d.inodes[i].pending.clear();
                return Err(io::Error::other("sync failed"));
            }
            for change in std::mem::take(&mut d.inodes[i].pending) {
                let durable = &mut d.inodes[i].durable;
                match change {
                    Change::Write(at, bytes) => apply(durable, at, &bytes),
                    Change::Truncate(len) => durable.resize(len, 0),
                }
            }
            Ok(())
        })
    }
    fn rename(&self, from: &str, to: &str) -> io::Result<()> {
        self.with(|d| {
            let i = d.inode(from)?;
            let cut = d.op()?;
            if from != to {
                d.name(Name::Rename(from.to_string(), to.to_string(), i));
            }
            if cut { Err(power_off()) } else { Ok(()) }
        })
    }
    fn remove(&self, name: &str) -> io::Result<()> {
        self.with(|d| {
            d.inode(name)?;
            let cut = d.op()?;
            d.name(Name::Remove(name.to_string()));
            if cut { Err(power_off()) } else { Ok(()) }
        })
    }
    fn sync_dir(&self) -> io::Result<()> {
        self.pass_gate();
        self.with(|d| {
            if d.op()? {
                return Err(power_off());
            }
            for change in std::mem::take(&mut d.pending_names) {
                apply_name(&mut d.durable_names, &change);
            }
            Ok(())
        })
    }
}

// ----------------------------------------------------------------- helpers

type Map = BTreeMap<Vec<u8>, Vec<u8>>;

fn open(sim: &Sim) -> Db {
    Db::open(Arc::new(sim.clone())).expect("open")
}

fn dump(db: &Db) -> Result<Map, Error> {
    Ok(db.begin().scan(Unbounded, Unbounded)?.into_iter().collect())
}

fn put(db: &Db, key: &[u8], value: &[u8]) -> Result<(), Error> {
    let mut t = db.begin();
    t.put(key, value)?;
    t.commit()
}

fn get(db: &Db, key: &[u8]) -> Option<Vec<u8>> {
    db.begin().get(key).expect("get")
}

/// The workload's `i`th transaction: several keys at once, some deletes,
/// values from nothing to several sectors.
fn step(i: usize) -> Vec<(Vec<u8>, Option<Vec<u8>>)> {
    let mut rng = Rng(i as u64 * 7919);
    let mut writes = vec![(b"last".to_vec(), Some(i.to_string().into_bytes()))];
    for _ in 0..1 + rng.below(4) {
        let key = format!("key{}", rng.below(12)).into_bytes();
        let len = [0, 5, 100, 700, 2500][rng.below(5) as usize];
        let value = (0..len).map(|_| rng.next() as u8).collect();
        writes.push((key, (rng.below(4) != 0).then_some(value)));
    }
    writes
}

/// What the database holds after each of the workload's first `n` steps.
fn states(n: usize) -> Vec<Map> {
    let mut all = vec![Map::new()];
    for i in 0..n {
        let mut map = all[i].clone();
        for (key, value) in step(i) {
            match value {
                Some(value) => drop(map.insert(key, value)),
                None => drop(map.remove(&key)),
            }
        }
        all.push(map);
    }
    all
}

fn run_step(db: &Db, i: usize) -> Result<(), Error> {
    let mut t = db.begin();
    for (key, value) in step(i) {
        match value {
            Some(value) => t.put(&key, &value)?,
            None => t.delete(&key)?,
        }
    }
    t.commit()
}

fn keeps(seed: u64) -> impl Iterator<Item = Keep> {
    [Keep::Nothing, Keep::Everything, Keep::NamesOnly, Keep::ContentsOnly]
        .into_iter()
        .chain((0..6).map(move |i| Keep::Random(seed * 100 + i)))
}

/// Opens after a cut and checks that just the acknowledged steps are there,
/// perhaps with the one that was under way. Returns how many.
fn check(sim: &Sim, states: &[Map], acked: usize, what: &str) -> (Db, usize) {
    let db = Db::open(Arc::new(sim.clone())).unwrap_or_else(|e| panic!("{what}: open: {e:?}"));
    let found = dump(&db).unwrap_or_else(|e| panic!("{what}: scan: {e:?}"));
    let n = (acked..=(acked + 1).min(states.len() - 1))
        .find(|n| states[*n] == found)
        .unwrap_or_else(|| panic!("{what}: wrong contents after {acked} commits"));
    (db, n)
}

/// Runs `n` steps (compacting before those in `compact`) until the power goes
/// out at change number `cut_at`. Returns the disk and the commits that
/// returned Ok, or None if the workload finished first.
fn run_until_cut(n: usize, compact: &[usize], cut_at: u64) -> Option<(Sim, usize)> {
    let sim = Sim::default();
    sim.with(|d| d.cut_at = Some(cut_at));
    let Ok(db) = Db::open(Arc::new(sim.clone())) else { return Some((sim, 0)) };
    for i in 0..n {
        if compact.contains(&i) && db.compact().is_err() {
            return Some((sim, i));
        }
        if run_step(&db, i).is_err() {
            return Some((sim, i));
        }
    }
    sim.with(|d| d.off).then_some((sim, n))
}

// ------------------------------------------------------------------- basic

#[test]
fn basic_operations_and_reopen() {
    let sim = Sim::default();
    let db = open(&sim);
    assert_eq!(get(&db, b"a"), None);
    let mut t = db.begin();
    t.put(b"a", b"1").unwrap();
    t.put(b"b", b"2").unwrap();
    t.put(b"a", b"3").unwrap();
    t.delete(b"b").unwrap();
    t.delete(b"never there").unwrap();
    assert_eq!(t.get(b"a").unwrap().as_deref(), Some(&b"3"[..]));
    assert_eq!(t.get(b"b").unwrap(), None);
    t.commit().unwrap();
    drop(db);
    let db = open(&sim);
    assert_eq!(dump(&db).unwrap(), Map::from([(b"a".to_vec(), b"3".to_vec())]));
    let states = states(40);
    let sim = Sim::default();
    for i in 0..40 {
        let db = open(&sim);
        assert_eq!(dump(&db).unwrap(), states[i], "after {i} reopenings");
        run_step(&db, i).unwrap();
    }
}

#[test]
fn basic_odd_keys_and_values() {
    let sim = Sim::default();
    let db = open(&sim);
    let big: Vec<u8> = (0..3_000_000u32).map(|i| (i * 31 >> 3) as u8).collect();
    let pairs: Vec<(&[u8], &[u8])> =
        vec![(b"", b"empty key"), (b"empty value", b""), (b"\0", b"\0\0"), (b"\xff\xff", b"\xff"), (b"big", &big)];
    let mut t = db.begin();
    for (k, v) in &pairs {
        t.put(k, v).unwrap();
    }
    t.commit().unwrap();
    for db in [db, open(&sim)] {
        for (k, v) in &pairs {
            assert!(get(&db, k).as_deref() == Some(*v), "key {k:?}");
        }
        assert_eq!(db.begin().scan(Unbounded, Unbounded).unwrap().len(), pairs.len());
    }
}

#[test]
fn basic_scan_ranges() {
    let db = open(&Sim::default());
    let keys: [&[u8]; 6] = [b"", b"a", b"a\0", b"ab", b"b", b"\xff"];
    let mut t = db.begin();
    for k in keys.iter().rev() {
        t.put(k, k).unwrap();
    }
    t.commit().unwrap();
    let t = db.begin();
    let bounds = || {
        let ends = keys.iter().copied().chain([&b"aa"[..], b"zz"]);
        ends.flat_map(|k| [Included(k), Excluded(k)]).chain([Unbounded])
    };
    let above = |k: &[u8], b: Bound<&[u8]>| match b {
        Included(s) => k >= s,
        Excluded(s) => k > s,
        Unbounded => true,
    };
    let below = |k: &[u8], b: Bound<&[u8]>| match b {
        Included(e) => k <= e,
        Excluded(e) => k < e,
        Unbounded => true,
    };
    for start in bounds() {
        for end in bounds() {
            let want: Vec<_> =
                keys.iter().filter(|k| above(k, start) && below(k, end)).map(|k| (k.to_vec(), k.to_vec())).collect();
            assert_eq!(t.scan(start, end).unwrap(), want, "{start:?}..{end:?}");
        }
    }
}

#[test]
fn basic_scan_sees_own_writes() {
    let db = open(&Sim::default());
    let mut t = db.begin();
    for k in [b"a", b"b", b"c"] {
        t.put(k, b"old").unwrap();
    }
    t.commit().unwrap();
    let mut t = db.begin();
    t.delete(b"a").unwrap();
    t.put(b"b", b"new").unwrap();
    t.put(b"d", b"new").unwrap();
    t.put(b"e", b"x").unwrap();
    t.delete(b"e").unwrap();
    let found: Vec<_> = t.scan(Unbounded, Unbounded).unwrap();
    let want: Vec<(Vec<u8>, Vec<u8>)> =
        [("b", "new"), ("c", "old"), ("d", "new")].map(|(k, v)| (k.into(), v.into())).to_vec();
    assert_eq!(found, want);
    assert!(t.scan(Included(b"z"), Included(b"a")).unwrap().is_empty());
}

#[test]
fn basic_rollback() {
    let sim = Sim::default();
    let db = open(&sim);
    put(&db, b"k", b"1").unwrap();
    let mut t = db.begin();
    t.put(b"k", b"2").unwrap();
    t.rollback();
    let mut t = db.begin();
    t.put(b"k", b"3").unwrap();
    drop(t);
    put(&db, b"j", b"1").unwrap();
    for db in [db, open(&sim)] {
        assert_eq!(get(&db, b"k").as_deref(), Some(&b"1"[..]));
    }
}

// --------------------------------------------------------------- isolation

#[test]
fn isolation_snapshots_are_stable() {
    let db = open(&Sim::default());
    let states = states(30);
    let mut open_txns = vec![];
    for i in 0..30 {
        open_txns.push((i, db.begin()));
        run_step(&db, i).unwrap();
        if i % 3 == 2 {
            open_txns.remove(open_txns.len() / 2);
        }
        for (n, t) in &open_txns {
            let found: Map = t.scan(Unbounded, Unbounded).unwrap().into_iter().collect();
            assert_eq!(found, states[*n]);
            assert_eq!(t.get(b"last").unwrap(), states[*n].get(&b"last"[..]).cloned());
        }
    }
    assert_eq!(dump(&db).unwrap(), states[30]);
}

#[test]
fn isolation_conflicts() {
    let sim = Sim::default();
    let db = open(&sim);
    put(&db, b"k", b"0").unwrap();
    put(&db, b"gone", b"0").unwrap();
    type Write = fn(&mut crashkv::Txn);
    let writes: [(&str, Write); 4] = [
        ("put", |t| t.put(b"k", b"1").unwrap()),
        ("delete", |t| t.delete(b"k").unwrap()),
        ("put absent", |t| t.put(b"absent", b"1").unwrap()),
        ("delete absent", |t| t.delete(b"absent").unwrap()),
    ];
    for (a_name, a) in writes {
        for (b_name, b) in writes {
            let (mut first, mut second) = (db.begin(), db.begin());
            a(&mut first);
            b(&mut second);
            second.put(b"trace", b"x").unwrap();
            first.commit().unwrap();
            let clash = a_name.ends_with("absent") == b_name.ends_with("absent");
            match second.commit() {
                Err(Error::Conflict) if clash => assert_eq!(get(&db, b"trace"), None),
                Ok(()) if !clash => {}
                other => panic!("{a_name} then {b_name}: {other:?}"),
            }
            let mut t = db.begin();
            t.put(b"k", b"0").unwrap();
            t.delete(b"absent").unwrap();
            t.delete(b"trace").unwrap();
            t.commit().unwrap();
        }
    }
    drop(db);
    assert_eq!(get(&open(&sim), b"trace"), None);
}

#[test]
fn isolation_conflict_when_value_is_restored() {
    let db = open(&Sim::default());
    put(&db, b"k", b"0").unwrap();
    let mut same = db.begin();
    same.put(b"k", b"mine").unwrap();
    put(&db, b"k", b"0").unwrap();
    assert!(matches!(same.commit(), Err(Error::Conflict)), "same value written again");
    let mut t = db.begin();
    t.put(b"new", b"mine").unwrap();
    put(&db, b"new", b"1").unwrap();
    let mut d = db.begin();
    d.delete(b"new").unwrap();
    d.commit().unwrap();
    put(&db, b"other", b"1").unwrap();
    assert!(matches!(t.commit(), Err(Error::Conflict)), "key came and went");
}

#[test]
fn isolation_no_false_conflicts() {
    let db = open(&Sim::default());
    let mut t = db.begin();
    t.put(b"x", b"0").unwrap();
    t.put(b"y", b"0").unwrap();
    t.commit().unwrap();
    // Write skew: each reads what the other writes. Allowed.
    let (mut a, mut b) = (db.begin(), db.begin());
    a.get(b"y").unwrap();
    b.scan(Unbounded, Unbounded).unwrap();
    a.put(b"x", b"1").unwrap();
    b.put(b"y", b"1").unwrap();
    a.commit().unwrap();
    b.commit().unwrap();
    // Neither a rollback nor a conflicting commit counts as a write.
    let mut late = db.begin();
    late.put(b"z", b"late").unwrap();
    let mut rolled_back = db.begin();
    rolled_back.put(b"z", b"no").unwrap();
    rolled_back.rollback();
    let mut loser = db.begin();
    loser.put(b"z", b"no").unwrap();
    loser.put(b"x", b"no").unwrap();
    put(&db, b"x", b"2").unwrap();
    assert!(matches!(loser.commit(), Err(Error::Conflict)));
    late.commit().unwrap();
    // A reader commits whatever has happened since.
    let reader = db.begin();
    reader.get(b"x").unwrap();
    put(&db, b"x", b"3").unwrap();
    reader.commit().unwrap();
    // A new transaction may overwrite what it can see.
    put(&db, b"x", b"4").unwrap();
}

/// Runs `work` while a sync it needs is held up, and checks that another
/// thread can read, write and begin meanwhile.
fn others_go_on_during(work: impl FnOnce(&Db) -> Result<(), Error> + Send + 'static) {
    let sim = Sim::default();
    let db = open(&sim);
    // Enough garbage that compact can't find nothing to do.
    (0..300).for_each(|_| put(&db, b"k", &[7; 1000]).unwrap());
    put(&db, b"k", b"0").unwrap();
    let earlier = db.begin();
    sim.set_gate(true);
    let worker = thread::spawn({
        let db = db.clone();
        move || work(&db)
    });
    sim.wait_for_sync();
    let (done, wait) = channel();
    thread::spawn({
        let db = db.clone();
        move || {
            assert_eq!(earlier.get(b"k").unwrap().as_deref(), Some(&b"0"[..]));
            assert_eq!(earlier.scan(Unbounded, Unbounded).unwrap().len(), 1);
            earlier.commit().unwrap();
            let mut t = db.begin();
            assert_eq!(t.get(b"k").unwrap().as_deref(), Some(&b"0"[..]), "uncommitted data seen");
            assert_eq!(t.scan(Unbounded, Unbounded).unwrap().len(), 1);
            t.put(b"z", b"1").unwrap();
            t.delete(b"z").unwrap();
            done.send(()).unwrap();
            drop(t);
        }
    });
    let result = wait.recv_timeout(Duration::from_secs(5));
    sim.set_gate(false);
    worker.join().unwrap().unwrap();
    result.expect("blocked by storage I/O in another thread");
}

#[test]
fn isolation_readers_do_not_wait_for_commit() {
    others_go_on_during(|db| put(db, b"k", b"1"));
}

// ----------------------------------------------------------- crash recovery

#[test]
fn crash_at_every_point() {
    const N: usize = 14;
    let states = states(N);
    for cut_at in 1.. {
        let Some((sim, acked)) = run_until_cut(N, &[], cut_at) else {
            assert!(cut_at > N as u64, "commits did no storage I/O");
            break;
        };
        for keep in keeps(cut_at) {
            let what = format!("power cut at change {cut_at}, keeping {keep:?}");
            let disk = sim.cut(keep);
            let (db, n) = check(&disk, &states, acked, &what);
            // It must also be fit for use, and later commits durable.
            put(&db, b"after", b"1").unwrap();
            let (found, mut want) = (dump(&open(&disk.cut(Keep::Nothing))).unwrap(), states[n].clone());
            want.insert(b"after".to_vec(), b"1".to_vec());
            assert_eq!(found, want, "{what}, then a commit and another cut");
        }
    }
}

#[test]
fn crash_during_recovery() {
    const N: usize = 6;
    let states = states(N);
    for cut_at in 1.. {
        let Some((sim, acked)) = run_until_cut(N, &[], cut_at) else { break };
        for keep in keeps(cut_at) {
            let first = sim.cut(keep);
            for again in 1..40 {
                let disk = first.copy();
                disk.with(|d| d.cut_at = Some(again));
                if Db::open(Arc::new(disk.clone())).is_ok() && !disk.with(|d| d.off) {
                    break;
                }
                for keep2 in keeps(again) {
                    let what = format!("cut at {cut_at} keeping {keep:?}, then at {again} of open keeping {keep2:?}");
                    check(&disk.cut(keep2), &states, acked, &what);
                }
            }
        }
    }
}

#[test]
fn crash_right_after_open() {
    const N: usize = 14;
    let states = states(N);
    for cut_at in 1.. {
        let Some((sim, acked)) = run_until_cut(N, &[], cut_at) else { break };
        for keep in keeps(cut_at) {
            let what = format!("power cut at change {cut_at}, keeping {keep:?}");
            let disk = sim.cut(keep);
            let (db, n) = check(&disk, &states, acked, &what);
            for keep2 in keeps(cut_at + 1) {
                let found = dump(&open(&disk.cut(keep2))).unwrap();
                assert!(found == states[n], "{what}: what open showed was then lost ({keep2:?})");
            }
            drop(db);
        }
    }
}

#[test]
fn crash_after_failed_io_and_reopen() {
    const N: usize = 8;
    let states = states(N);
    for fail_at in 0..N {
        for fail_sync in [false, true] {
            let what = format!("commit {fail_at}, {} failed", if fail_sync { "sync" } else { "write" });
            let sim = Sim::default();
            let db = open(&sim);
            (0..fail_at).for_each(|i| run_step(&db, i).unwrap());
            sim.with(|d| if fail_sync { d.fail_sync = true } else { d.fail_write = true });
            assert!(run_step(&db, fail_at).is_err(), "{what}: commit returned Ok");
            drop(db);
            // No power cut yet: the same running disk, reopened.
            let (db, n) = check(&sim, &states, fail_at, &what);
            for keep in keeps(fail_at as u64) {
                let found = dump(&open(&sim.cut(keep))).unwrap();
                assert!(found == states[n], "{what}: what the reopened db showed was lost ({keep:?})");
            }
            put(&db, b"after", b"1").unwrap();
            let mut want = states[n].clone();
            want.insert(b"after".to_vec(), b"1".to_vec());
            for keep in keeps(fail_at as u64) {
                assert!(dump(&open(&sim.cut(keep))).unwrap() == want, "{what}: later commit lost ({keep:?})");
            }
        }
    }
}

// --------------------------------------------------- damage and I/O errors

/// Flips a bit at many places in every file, and checks that the damage is
/// reported or harmless.
fn flip_bits(sim: &Sim, states: &[Map]) {
    let (last, before) = (&states[states.len() - 1], &states[states.len() - 2]);
    let files: Vec<(String, usize, usize)> =
        sim.with(|d| d.names.iter().map(|(n, i)| (n.clone(), *i, d.inodes[*i].current.len())).collect());
    for (name, inode, len) in files {
        let stride = (len / 1200).max(1);
        for at in (0..len.min(200)).chain((200..len).step_by(stride)).chain(len.saturating_sub(100)..len) {
            let disk = sim.copy();
            let bit = 1 << (at % 8);
            disk.with(|d| {
                d.inodes[inode].current[at] ^= bit;
                d.inodes[inode].durable[at] ^= bit;
            });
            match Db::open(Arc::new(disk)).and_then(|db| dump(&db)) {
                Err(Error::Corrupt(_)) => {}
                Ok(found) if found == *last || found == *before => {}
                Ok(_) => panic!("byte {at} of {len} in {name:?} damaged: wrong data returned"),
                Err(e) => panic!("byte {at} of {len} in {name:?} damaged: {e:?}, not Corrupt"),
            }
        }
    }
}

#[test]
fn damage_is_detected() {
    let states = states(25);
    let sim = Sim::default();
    let db = open(&sim);
    (0..25).for_each(|i| run_step(&db, i).unwrap());
    drop(db);
    flip_bits(&sim, &states);
}

#[test]
fn damage_after_compaction_is_detected() {
    let states = states(25);
    let sim = Sim::default();
    let db = open(&sim);
    for i in 0..25 {
        if i == 20 {
            db.compact().unwrap();
        }
        run_step(&db, i).unwrap();
    }
    drop(db);
    flip_bits(&sim, &states);
}

#[test]
fn errors_poison_commits() {
    for fail_sync in [false, true] {
        let sim = Sim::default();
        let db = open(&sim);
        put(&db, b"k", b"0").unwrap();
        let mut earlier = db.begin();
        earlier.put(b"j", b"1").unwrap();
        sim.with(|d| if fail_sync { d.fail_sync = true } else { d.fail_write = true });
        assert!(matches!(put(&db, b"k", b"1"), Err(Error::Io(_) | Error::Poisoned)));
        assert_eq!(get(&db, b"k").as_deref(), Some(&b"0"[..]), "failed commit became visible");
        assert!(matches!(earlier.commit(), Err(Error::Poisoned)));
        assert!(matches!(put(&db.clone(), b"i", b"1"), Err(Error::Poisoned)));
        assert_eq!(dump(&db).unwrap().len(), 1);
        db.begin().commit().expect("a commit with no writes");
    }
}

#[test]
fn errors_while_opening() {
    let sim = Sim::default();
    put(&open(&sim), b"k", b"0").unwrap();
    sim.with(|d| d.fail_reads = true);
    // A design that reads values only when asked for them may open first.
    let result = Db::open(Arc::new(sim.clone())).and_then(|db| dump(&db));
    assert!(matches!(result, Err(Error::Io(_))), "{result:?}");
    sim.with(|d| d.fail_reads = false);
    assert_eq!(get(&open(&sim), b"k").as_deref(), Some(&b"0"[..]));
}

#[test]
fn errors_short_reads() {
    let states = states(20);
    let sim = Sim::default();
    let db = open(&sim);
    (0..20).for_each(|i| run_step(&db, i).unwrap());
    drop(db);
    for max in [1, 7, 513] {
        let disk = sim.copy();
        disk.0.max_read.store(max, Ordering::SeqCst);
        assert!(dump(&open(&disk)).unwrap() == states[20], "reads of at most {max} bytes");
    }
}

// -------------------------------------------------------------- compaction

#[test]
fn compaction_reclaims_space() {
    let sim = Sim::default();
    let db = open(&sim);
    let limit = |db: &Db| 2 * dump(db).unwrap().iter().map(|(k, v)| k.len() + v.len()).sum::<usize>() + 65536;
    for round in 0..3 {
        for i in 0..1500u32 {
            put(&db, format!("k{}", i % 40).as_bytes(), &vec![i as u8; 1000]).unwrap();
        }
        let mut t = db.begin();
        for i in 10..40 {
            t.delete(format!("k{i}").as_bytes()).unwrap();
        }
        t.commit().unwrap();
        let before = dump(&db).unwrap();
        db.compact().unwrap();
        assert!(sim.total_len() <= limit(&db), "round {round}: {} bytes left", sim.total_len());
        assert_eq!(dump(&db).unwrap(), before);
        assert_eq!(dump(&open(&sim.cut(Keep::Nothing))).unwrap(), before);
    }
    db.compact().unwrap();
    db.compact().unwrap();
    assert!(sim.total_len() <= limit(&db));
}

#[test]
fn compaction_keeps_snapshots_and_conflicts() {
    let sim = Sim::default();
    let db = open(&sim);
    let states = states(12);
    (0..6).for_each(|i| run_step(&db, i).unwrap());
    let snapshot = db.begin();
    let (mut a, mut b) = (db.begin(), db.begin());
    a.put(b"last", b"mine").unwrap();
    b.put(b"gone", b"mine").unwrap();
    put(&db, b"gone", b"1").unwrap();
    let mut t = db.begin();
    t.delete(b"gone").unwrap();
    t.commit().unwrap();
    (6..12).for_each(|i| run_step(&db, i).unwrap());
    db.compact().unwrap();
    let found: Map = snapshot.scan(Unbounded, Unbounded).unwrap().into_iter().collect();
    assert_eq!(found, states[6], "snapshot changed");
    assert!(matches!(a.commit(), Err(Error::Conflict)), "conflict forgotten");
    assert!(matches!(b.commit(), Err(Error::Conflict)), "conflict on a deleted key forgotten");
    assert_eq!(dump(&db).unwrap(), states[12]);
}

#[test]
fn compaction_crash_at_every_point() {
    const N: usize = 10;
    let states = states(N);
    for cut_at in 1.. {
        let Some((sim, acked)) = run_until_cut(N, &[4, 5, 8], cut_at) else { break };
        for keep in keeps(cut_at) {
            let what = format!("power cut at change {cut_at}, keeping {keep:?}");
            let disk = sim.cut(keep);
            let (db, n) = check(&disk, &states, acked, &what);
            db.compact().unwrap();
            put(&db, b"after", b"1").unwrap();
            let (found, mut want) = (dump(&open(&disk.cut(Keep::Nothing))).unwrap(), states[n].clone());
            want.insert(b"after".to_vec(), b"1".to_vec());
            assert!(found == want, "{what}, then compaction, a commit and another cut");
        }
    }
}

#[test]
fn compaction_does_not_block_readers() {
    others_go_on_during(|db| db.compact());
}

// ----------------------------------------------------------------- threads

#[test]
fn threads_counter() {
    let sim = Sim::default();
    let db = open(&sim);
    put(&db, b"n", b"0").unwrap();
    let workers: Vec<_> = (0..8)
        .map(|_| {
            let db = db.clone();
            thread::spawn(move || {
                for _ in 0..50 {
                    loop {
                        let mut t = db.begin();
                        let n: u32 = String::from_utf8(t.get(b"n").unwrap().unwrap()).unwrap().parse().unwrap();
                        t.put(b"n", (n + 1).to_string().as_bytes()).unwrap();
                        match t.commit() {
                            Ok(()) => break,
                            Err(Error::Conflict) => thread::yield_now(),
                            Err(e) => panic!("{e:?}"),
                        }
                    }
                }
            })
        })
        .collect();
    workers.into_iter().for_each(|w| w.join().unwrap());
    assert_eq!(get(&db, b"n").as_deref(), Some(&b"400"[..]));
    assert_eq!(get(&open(&sim.cut(Keep::Nothing)), b"n").as_deref(), Some(&b"400"[..]));
}

#[test]
fn threads_transfers_with_compaction() {
    let sim = Sim::default();
    let db = open(&sim);
    let mut t = db.begin();
    for i in 0..10u8 {
        t.put(&[i], &100i64.to_le_bytes()).unwrap();
    }
    t.commit().unwrap();
    let total = |db: &Db| -> i64 {
        let all = db.begin().scan(Unbounded, Unbounded).unwrap();
        assert_eq!(all.len(), 10);
        all.iter().map(|(_, v)| i64::from_le_bytes(v[..].try_into().unwrap())).sum()
    };
    let stop = Arc::new(AtomicBool::new(false));
    let workers: Vec<_> = (0..4u64)
        .map(|w| {
            let db = db.clone();
            thread::spawn(move || {
                let mut rng = Rng(w);
                let mut done = 0;
                while done < 150 {
                    let (a, b) = (rng.below(10) as u8, rng.below(10) as u8);
                    if a == b {
                        continue;
                    }
                    let mut t = db.begin();
                    let read = |t: &crashkv::Txn, k: u8| {
                        i64::from_le_bytes(t.get(&[k]).unwrap().unwrap()[..].try_into().unwrap())
                    };
                    let (x, y) = (read(&t, a), read(&t, b));
                    t.put(&[a], &(x - 1).to_le_bytes()).unwrap();
                    t.put(&[b], &(y + 1).to_le_bytes()).unwrap();
                    match t.commit() {
                        Ok(()) => done += 1,
                        Err(Error::Conflict) => {}
                        Err(e) => panic!("{e:?}"),
                    }
                }
            })
        })
        .collect();
    let watchers: Vec<_> = (0..3)
        .map(|w| {
            let (db, stop, sim) = (db.clone(), stop.clone(), sim.clone());
            thread::spawn(move || {
                while !stop.load(Ordering::SeqCst) {
                    match w {
                        0 => db.compact().unwrap(),
                        1 => assert_eq!(total(&db), 1000, "torn read"),
                        _ => assert_eq!(total(&open(&sim.cut(Keep::Random(7)))), 1000, "torn after a cut"),
                    }
                    thread::sleep(Duration::from_millis(1));
                }
            })
        })
        .collect();
    let results: Vec<_> = workers.into_iter().map(|w| w.join()).collect();
    stop.store(true, Ordering::SeqCst);
    watchers.into_iter().for_each(|w| w.join().unwrap());
    results.into_iter().for_each(|r| r.unwrap());
    assert_eq!(total(&db), 1000);
    assert_eq!(total(&open(&sim.cut(Keep::Nothing))), 1000);
}
