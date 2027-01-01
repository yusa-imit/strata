# ADR-0006: store, pages that change in transactions

- **Status**: Proposed (accepted on merge)
- **Date**: 2026-12-26
- **Issue**: KOZ-128
- **Applies to**: `docs/PRD.md` §4.10 (`store`), §4.3 (one new field in the file header, one new
  page type)
- **Depends on**: ADR-0001 (`io` per call), ADR-0002 (page and file header, checksums, free list),
  ADR-0003 (segments, `page_images` and `commit` frames, §8 and §9 `synced_frames`, §10 reclaim)

## Context

`kv.Db` is one B+Tree with bytes as keys and values. An SQL database such as silica has data
structures of its own: B+Trees with other cell formats, hash, GiST and GIN indexes, overflow
chains, a free space map. It cannot live on `kv`; it needs what is under it. These forces shape
that layer:

1. **The consumer knows pages, not logs.** silica has its own pager, buffer pool and log, and
   every bug of the last months that lost data was in how these three were used together. The
   consumer should be able to change pages without knowing that there is a log.
2. **Readers must not wait for a writer.** silica runs one statement at a time for the whole
   database, because a statement that reads while another changes pages would meet half a split.
3. **A transaction may be larger than memory**, and may be rolled back, wholly or to a savepoint,
   at any size.
4. **One sync per commit.** ADR-0003 §9 has a tail rule that allows it: `synced_frames`.
5. **A database is one file.** Users copy, move and mail databases. Beside a closed database there
   must be nothing that somebody could forget.
6. **Losing a file must not look like a new database.** A page file whose log is missing has lost
   commits, and must say so.
7. **A failed sync loses data silently.** Linux reports it once and then forgets the pages.

## Decision

`store.Store` keeps pages in versions. A commit writes new versions of the pages it changed into the
log; readers go on with the versions of the commit they began at; the page file gets the newest
versions later, in one go. There is one writer at a time, and any number of readers.

### 1. Files

```
<dir>/NAME                   page file, ADR-0002 format v1
<dir>/NAME-wal/              log directory, only while the page file is not complete
    wal-00000001.log         segments, ADR-0003, tail rule `synced_frames`
```

- **Lock.** The exclusive lock that `PageManager` takes on the page file, from `open` to `close`.
  One process and one `Store` at a time (`WouldBlock`).
- **`close` writes everything back and deletes the log**, so what is left is one file. When the
  disk refuses, the log stays, and the next `open` takes it from there.
- A database that is only read never gets a log directory.

### 2. Page 0, page 1 and the caller's pages

Page 0 is the file header of ADR-0002 §4, with one new field:

| Offset | Size | Field | Meaning |
|---:|---:|---|---|
| 40 | 8 | `wal_lsn` | `0`: the page file is complete. Otherwise a log is there and is needed from this LSN on, which is the start of a frame or the end of the log |
| 48 | 8 | `log_start_lsn` | where the next log begins; past every LSN that was ever used |

`log_start_lsn` is 0 in every page file that is not a store, which keeps their bytes as they were.
A store is known by it: `open` finishes the creation of a page file with one page and no
`log_start_lsn`, and refuses any other without it (`Corrupted`).

`freelist_head` in page 0 stays 0. The free list of a store changes in transactions, so its head is
in page 1, the **meta page**, page type 3 (`store_meta`):

| Offset | Size | Field | Meaning |
|---:|---:|---|---|
| 24 | 4 | `page_count` | pages of the store, page 0 and this one included |
| 28 | 4 | `free_head` | first trunk of the free list, or 0 |
| 32 | 4 | `free_count` | pages on the free list, its trunks included |
| 36 | … | zeros | must be `0` |

The caller gets ids from 2 on, gives its pages a type of 128 or higher, and owns every byte after the
24-byte page header. The trunks are those of ADR-0002 §7. A page that is allocated gets the
content the caller writes, whatever was there before, so a free page needs no valid content.

**Creation:** page 0 and a sync; page 1 and a sync; page 0 with `log_start_lsn` and a sync. This
happens in a file `NAME-new`, which is then renamed to `NAME`, and the directory is synced. So a
store is there as a whole or not at all: after a power cut a file system may show a file with its new
length and with whatever its sectors held before, which nobody could tell from a damaged store. The
next `open` begins what is left of a `NAME-new` anew. Its lock keeps two processes from creating
the same store.

An empty file, or one that has only zeros and is no longer than a page, counts as not created yet. It
is filled in its place, so that it keeps its owner and permissions, and so is a file that does not
exist but that a symbolic link `NAME` points to. A crash there leaves a file that the next `open`
finishes, unless the file system shows old sectors; then somebody has to empty it.

### 3. The log and its life

A log is created by the first transaction that writes to it. The order is: directory and first
segment, durable; then page 0 with `wal_lsn = log_start_lsn`, durable; only then a frame. So page 0
names a log before there is anything in it to lose, and a log that is missing afterwards is
`LogMissing`, never an empty database.

`log_start_lsn` of a new store is random, between `2^32` and `2^62`. LSNs are positions in the frame
stream and go on from one log to the next, so the LSNs of two stores almost never overlap. That
settles two questions without any other mark:

- **Is this log the one that page 0 means?** Its first segment must begin at or before `wal_lsn`, and
  a frame must begin just there, or the log must end there. If not: `LogMissing`.
- **May a log directory go that page 0 does not name?** Yes, if every segment with a frame in it
  begins less than `2^44` bytes before `log_start_lsn`: it is what a crash left of our own. Otherwise
  it belongs to another page file, whose place this one has taken, and may hold commits that
  are nowhere else. It is renamed to `NAME-wal-set-aside-N` and stays. So does a *file* of that name.

### 4. Versions and snapshots

A version of a page is `(LSN of its commit, LSN of its image)`. A snapshot is the LSN of the last
durable commit when it began, and sees for each page the newest version that is not newer than
itself, or the page file's when the log has none.

A version goes when no snapshot can see it: when no reader is at a commit from its own up to that of
the next newer version, and none can begin there. A new snapshot is at the last commit that everybody
may see (section 6) or at a later one, and that commit only moves forward, so this can only become
true, never false again. In memory a version is 24 bytes; the bytes of its page need not be in memory.

### 5. Cache and locks

The cache holds page versions by `(page id, LSN of the commit)`, LSN 0 standing for the page file's
version. Everything in it is committed and never changes, so readers share frames without any
latch on the bytes, and an evicted frame is simply forgotten. The pages a transaction is
changing are in the transaction, not in the cache; at the commit their buffers move into it.

Versions and frames are split into 16 shards by page id, each with a lock of its own. With one lock,
four threads reading cached pages got 1.1 million pages per second together, less than one thread
alone (4.0). With shards they get 4.8. No lock is held while a file is read or written.

An image is read back from the log by its LSN. `LogFiles` keeps handles to the 64 segments that were
read last, since the log of one transaction can have more segments than a process may have open
files. A segment that is deleted stays open until its last reader is done.

### 6. Transactions

- **Change.** The first change of a page copies it. Nobody else ever sees the copy, so there is no
  latch and no half-changed page. `rollback` frees the copies.
- **Spill.** With more than `transaction_pages_max` copies in memory, those that nobody holds are
  written to the log as `page_images` frames and dropped. An image counts for nothing until a
  `commit` frame names it (its payload is the LSN of the transaction's first frame), so a rollback
  has nothing to undo, and a crash neither.
- **Commit.** The images that the log does not have yet, then the `commit` frame. The versions are
  added, and the commit becomes the one that the next transaction builds on, which gets the turn.
  Then the commit waits for a sync. Once it is durable, everybody may see it. While one sync is under
  way others write their commits, and the next sync is for all of them together (ADR-0003 §9), so
  many threads get far more commits than the disk has syncs. `commit_start` and `commit_finish` are
  the two halves.
- **What is not durable yet.** Readers do not see it. The next transaction does, and if the sync
  fails it cannot be committed either, since its frames come after the lost ones in the same log.
  But its caller may have told somebody what it has read. So `commit` waits for the commit that the
  transaction builds on also when it has changed nothing, and `await_base` is for whoever wants to
  tell earlier. A reader that will write later on top of just what it has read cannot begin at an
  older commit: `begin_read_last` begins at the last one and waits until that is durable.
- **Savepoints.** While there is one, the first change of a page after it keeps what the page was:
  its bytes, or the LSN of its image, or that the transaction had not changed it. Going back puts
  that in place. If the log has a newer image of the page, the older content is logged again,
  because recovery takes the last image before the `commit` frame. What a savepoint has kept can be
  read as well (`read_at`), so one part of a program can go on reading what it began with while
  another part changes it. A released savepoint gives what it has kept to the one before, unless
  that has the page already.
- **Free pages** change like all others, so allocating and freeing roll back too. A page that is freed
  can be used again at once: whoever reads an older commit has the older version.
- **The turn.** One transaction writes at a time. Who waits gets the turn when it is given back, so
  a thread that commits in a loop does not starve the rest. Waiting has a timeout.

**Write-back.** When a commit finds the log longer than `write_back_bytes`, the versions as of commit
`T` go into the page file, `T` being the last commit that everybody may see or that of the oldest
snapshot. No reader looks for an older version than those, and one that needs a page while it is
being written finds its version in the log, so readers go on. The order:

1. a snapshot at `T`, so that its versions stay and nobody begins to read an older one;
2. a sync of the log, if commit `T` is not durable yet;
3. the images of commit `T`, into the page file, and a sync;
4. page 0 with `wal_lsn` = the LSN after commit `T`, and a sync;
5. the segments that end before that LSN are deleted.

After 3 the page file is a mixture until 4, but the log from the old `wal_lsn` on has an image of
every page that was written, so recovery makes the state of the last commit out of any mixture.

None of this needs the turn: a transaction appends to the log and adds versions that are newer than
`T`, and the page file is no business of its own. So the commit that found the log long writes back
when it is through, and only whoever made it waits, or somebody else does it who has nothing to do
with commits (`Options.write_back_by`, `write_back_log`). A lock, `moving`, keeps it to one at a time, and
apart from those who make a new log or an end of one. `checkpoint` has the turn as well: it makes
every commit durable first and goes on in a new segment, so that all the old ones can go.

### 7. Failures and recovery

**After a crash** `open` finds `wal_lsn != 0` and reads the log from there. Each `commit` frame makes the
images since its first LSN the last word on their pages. Then the end of the log is made durable
(ADR-0003 §9), because a process that was killed, or whose sync failed, leaves frames that the
kernel has and the disk does not. Then the last images go into the page file, page 0 says that no log is needed, and the log is deleted: just what `close`
does. A crash on the way starts the same again. A torn tail is what `synced_frames` allows;
damage before it is `Corrupted`.

**After a failed sync of the log** nobody knows what the disk has. Every commit that waited for it
reports the error, and the store will not write to that log again. The commits that readers see are
safe, though: a sync was for them that did not fail. So the next `begin_write` waits until all know,
takes the versions of the lost commits away, writes the images of the others back into the page file
and makes an end of the log. If that works, the failed commits have
not happened, and nothing can bring them back. Until then a crash may still do so, because its frames
may have reached the disk after all. Whoever gets an error from `commit` other than `NoSpaceLeft` or
`OutOfMemory` must therefore treat it as open until the next `begin_write` succeeds. While somebody
reads an older commit the repair cannot be done, and `begin_write` says `Failed`.

**After a failed sync of the page file** nothing is lost: `wal_lsn` has not moved, and the next
write-back writes the same pages again.

**What a process reads is no proof of what the disk has.** After a failed sync the kernel keeps
showing what it could not write. So the first transaction after an `open` writes page 0 once more
and syncs it, before an old log directory goes: the one on the disk may still name that log. Once
the process has seen a sync of page 0 succeed, there is no need to.

**A full disk** fails the transaction, not the store. The commit is not there and never will be.

### 8. Cancelation

A cancel request waits until a commit, a write-back, an open or a close is over. Stopped half-way,
each of them would look like a disk that has failed. Waiting for the turn can be canceled.

### 9. Errors

`errors.map` is the one place where errors of the layers below become `store.Error`. An id that no
page of the snapshot has is `Corrupted` and not an assertion: a consumer gets there by following a
link in a damaged page.

### 10. Copies

`Snapshot.copy_to` writes one commit into a new file, for a backup while others read and write. The
copy is what `close` leaves: a page file without a log. Pages on the free list have zeros in it,
because nobody may ever have written them. Page 0 of the copy names a log from the start, one that
does not exist, until every page is durable, so a copy that was cut short is `Corrupted` and does
not pass for a new store. (Before its first sync the file may be empty. Then it is what any empty
file is, and only `Options.create` makes a store of it.) The next log of the copy begins between
`2^50` and `2^51` after the snapshot, at a random place, so the two stores cannot take each other's
logs for their own.

## How it is tested

- `store_power_test.zig` runs random transactions, savepoints and readers beside a model, with failing
  syncs, full disks, kills and power cuts, on a model of the disk that loses any part of what was not
  synced, names of files and directories included, and everything a failed sync has not written, while
  the next process still sees it. Each cut is opened in 17 of the states it may have left. In
  36,000 such states no commit was missing and nothing was there that was not committed. Breaking
  one rule of sections 3, 6 and 7 in the code, thirteen in turn, made a test fail each time.
- `store_group_power_test.zig` does the same with up to five commits that wait for the disk at a time and
  end in any order, and transactions on top of them, some of them in the middle of a write-back, with
  a number in each commit that says which one a reader or an image has.
- `store_group_threads_test.zig` has six threads commit while one in twelve syncs fails. Whoever has an
  acknowledgement must find at least that commit ever after. `zig build test-races` runs it, and
  `store_threads_test.zig`, with the thread sanitizer.
- `copy_power_test.zig` cuts the power at every change that a copy makes to the disk.
- `store_threads_test.zig` has five readers check that all pages of a group carry one number while
  three writers change them, with a cache that is far too small.

## Consequences

- **A commit writes whole pages.** A row that changes 100 bytes logs 4 KiB per page it touches. For
  many small commits the sync dominates. A log of changes would need rules for each kind of page of
  the consumer, which is just what this layer keeps away from it.
- **One writer.** Two transactions that change different tables run one after the other. SQLite
  lives with that; whoever needs more has to split pages between writers, which is another
  design.
- **A reader that stays open for long keeps the log from being cut**, for as long as it reads, and
  the log grows. `Stats` shows the write-backs.
- A page file with `log_start_lsn` or a page of type 3 is refused by an older strata (`Corrupted`),
  which could not have read the store anyway. Files of `kv` are the same as before. So the format
  version stays 1.

## Alternatives

- **Undo in place, as silica does now:** the pages of the page file change during the transaction, and
  a log has what they were. Then readers must wait or reconstruct, and a rollback is as risky as
  recovery.
- **Row versions (MVCC in the heap), as PostgreSQL:** several writers at once, but every index and
  every page format of the consumer has to know of it, and dead rows need a vacuum. silica has begun
  this, and its indexes do not follow it.
- **Copy-on-write trees (LMDB):** no log at all, but a page changes its id with every commit, so every
  link to it changes too, which only works for structures that are trees from one root.
- **Checkpoint frames in the log** (ADR-0003 §10) in place of `wal_lsn` in page 0: the page file could not
  say then that its log is missing.
