//! A few examples of the API. The hidden tests go much further; see SPEC.md.

use std::ops::Bound::Unbounded;
use std::sync::Arc;

use crashkv::storage::MemStorage;
use crashkv::{Db, Error};

#[test]
fn put_get_and_reopen() {
    let disk = Arc::new(MemStorage::new());
    let db = Db::open(disk.clone()).unwrap();
    let mut t = db.begin();
    t.put(b"b", b"2").unwrap();
    t.put(b"a", b"1").unwrap();
    assert_eq!(t.get(b"a").unwrap(), Some(b"1".to_vec()));
    t.commit().unwrap();
    drop(db);

    let db = Db::open(disk).unwrap();
    let all = db.begin().scan(Unbounded, Unbounded).unwrap();
    assert_eq!(all, vec![(b"a".to_vec(), b"1".to_vec()), (b"b".to_vec(), b"2".to_vec())]);
}

#[test]
fn first_committer_wins() {
    let db = Db::open(Arc::new(MemStorage::new())).unwrap();
    let (mut a, mut b) = (db.begin(), db.begin());
    a.put(b"k", b"a").unwrap();
    b.put(b"k", b"b").unwrap();
    b.commit().unwrap();
    assert!(matches!(a.commit(), Err(Error::Conflict)));
    assert_eq!(db.begin().get(b"k").unwrap(), Some(b"b".to_vec()));
}

#[test]
fn compaction_keeps_the_data() {
    let db = Db::open(Arc::new(MemStorage::new())).unwrap();
    for i in 0..100u32 {
        let mut t = db.begin();
        t.put(b"k", &i.to_le_bytes()).unwrap();
        t.commit().unwrap();
    }
    db.compact().unwrap();
    assert_eq!(db.begin().get(b"k").unwrap(), Some(99u32.to_le_bytes().to_vec()));
}
