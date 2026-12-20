# crashkv

Implement the crash-safe, transactional key-value store declared in
`src/lib.rs`, on top of the `Storage` trait in `src/storage.rs`.

Your code is graded by hidden tests that use only the public API and their own
`Storage`, which simulates power cuts and I/O errors exactly as the trait's
documentation describes. Read that documentation closely.

## Rules

- Standard library only; no dependencies. Don't change `Cargo.toml`,
  `src/storage.rs` or any public name or signature in `src/lib.rs`. You may add
  modules, private items and derives, and write your own tests.
- The file names and formats are yours to choose. All data may be kept in
  memory as well as on disk.
- Only one `Db` (and its clones and transactions) uses a storage at a time.
- No public function may panic, whatever the storage returns or contains.

## Data

- Keys and values are arbitrary bytes, either may be empty, and an empty value
  is different from an absent key. Values of several MiB must work.
- `scan` returns the pairs in the range, in ascending byte order of key. An
  empty or inverted range gives an empty result.

## Transactions

- A transaction sees the database as it was when `begin` was called, plus its
  own writes, and nothing committed since.
- `commit` applies all of its writes or none. If a transaction that committed
  after this one began wrote (put or deleted) any key this one writes, it
  returns `Conflict` and changes nothing. A write counts even if it leaves the
  value as it was. Reads never cause a conflict.
- A transaction with no writes always commits successfully.
- `Db` and `Txn` are used from many threads. `begin`, `get`, `scan`, `put`,
  `delete` and the commit of a transaction with no writes must not wait for
  another thread's `commit` or `compact` to finish its storage I/O.

## Durability

- Once `commit` returns `Ok`, its writes survive a power cut at any later
  moment. A transaction whose `commit` was interrupted by a power cut is, after
  reopening, either wholly present or wholly absent.
- Power can also be cut during `open` and `compact`. Neither may lose or change
  committed data, and the next `open` must succeed.
- Whatever transactions see after `open` returns must itself be durable: a
  power cut right after `open` must not change it. This also holds when a
  storage is reopened after I/O errors, without a power cut.

## Errors

- If the storage fails during `commit`, return an error. That transaction must
  not become visible through this `Db`, though it may be there after reopening.
  Later commits with writes must return `Poisoned`, while reads go on working.
- If the storage fails during `compact`, return an error. No data may be lost.
  Whether later commits work or return `Poisoned` is up to you.
- A storage error during `open` is returned as `Io`.

## Damage

- A power cut can leave the last, interrupted commit half-written. That is
  normal: `open` discards it and succeeds.
- Any byte of any file may also have been damaged since it was written. `open`
  (or the read that meets the damage) then returns `Corrupt`; wrong data must
  never be returned as if it were right. The one exception: damage to the most
  recent commit may be taken for an interrupted commit, and that commit
  discarded whole.

## Compaction

- After `compact` returns `Ok` with no transactions open, the files' total
  length is at most twice the live data (keys plus values) plus 64 KiB.
- Transactions open during `compact` go on seeing their snapshot, and still get
  `Conflict` where they would have without it.
