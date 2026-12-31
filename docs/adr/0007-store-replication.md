# ADR-0007: the same store on several machines

- **Status**: Proposed (accepted on merge)
- **Date**: 2026-12-27
- **Issue**: KOZ-229
- **Applies to**: `docs/PRD.md` §4.10 (`store`), §4.3 (one new field in the meta page)
- **Depends on**: ADR-0003 §9 (`synced_frames`), ADR-0006 (`store`)

## Context

silica runs on three machines that agree on a log through synod. What one of them commits, the others
have to have as well, and a machine that has been away has to catch up. These forces shape what
`store` does for that:

1. **Nothing may depend on where it runs.** An SQL statement that is run again on another machine
   can lead to something else: `now()`, `random()`, the order of rows without `ORDER BY`. All that
   a statement does ends up in pages.
2. **The log is what is durable.** A majority has a change in a log on the disk before anybody is
   told that it is there. A second sync for the pages would only cost time.
3. **After a crash a machine must know how far it had come**, and that must be as true as the pages
   are.
4. **A log ends somewhere.** Who has missed more than it holds needs everything.
5. **Two copies that have drifted apart must not go on.** Nobody would notice for months.

## Decision

### 1. A note goes with each commit

The meta page has 32 bytes for the caller at offset 36, `Transaction.note_set` and `Snapshot.note`.
They change in the same commit as the pages. silica writes down there how much of the log it has
taken in. A page file from before has zeros there, and one with a note is `Corrupted` for an older
strata, which could not keep it in step. The format version stays 1, as with ADR-0006: no released
version has a store.

### 2. Changes

`Transaction.write_changes` appends what the transaction has changed, and `Transaction.apply_changes`
does the same in another store. It is physical: the number of pages, the head of the free list and,
for each changed page, the runs of bytes in which it differs from the last commit (`delta.zig`). An
`UPDATE` of one row is some hundred bytes instead of a page or two.

- **Pages that were allocated are told in whole**, as runs that are not zero. A page on the free list
  may have other bytes on each machine: `copy_to` and section 3 leave them out. A transaction may
  allocate such a page, and then its old content says nothing.
- **Each page has a CRC32C of what it is in the end.** If a store had anything else before, the
  result does not fit, and `apply_changes` is `Corrupted` before anything is committed. That is how
  copies that have drifted apart are found, at the first page where they meet.
- **Large transactions come in parts.** `Transaction.changes_in_parts` gives one after the other, as
  long as the caller likes, and `apply_changes` takes them in the same order in one transaction. So
  neither side needs all of it in memory at once.
- **LSNs and page checksums are not in it.** They belong to the log of each store. Two stores with
  the same content have different files.

### 3. All of it

`Snapshot.write_to` writes one commit into a stream: the meta page with the note, and all pages but
the free ones. `Transaction.replace_all` makes a store that, whatever it was before, in one
transaction: who reads goes on reading the old commit, and a crash leaves either the one or the
other. The new pages wait in the log as those of any large transaction do, so for a while the disk
has them twice.

### 4. Commits that do not wait

With `Options.is_commit_synced` off, a commit is in the log and visible, and not synced.
`Store.sync` makes everything durable that was committed before it was called. It runs beside
readers and the writer and does not wait for the turn: a caller that holds its transaction open
until its log has room, which takes a sync here, must not wait for itself.

After a power cut the store is as some commit made it, the last synced one or a later one. The tail
rule `synced_frames` is what allows that: frames that no sync covered may be gone or torn, in any
part, and the log ends before the first that is not whole.

- **The page file changes only after the log is durable.** While pages are written back it is a
  mixture, and only the log can make one commit of it. With a sync for each commit that is so
  anyway; without, `write_pages` syncs first.
- **After a failed sync nothing is written any more**, and `begin_write` is `Failed` until the store is
  opened again. ADR-0006 §7 writes everything back in that case, which it can because the log has
  every commit but the last. Here it may lack several, and a crash on the way would leave the
  mixture. The caller has the changes in its own log.

### 5. Commits that somebody else has to agree to

On three machines a commit counts once two of them have it, which takes a round trip. If the next
transaction could begin only then, there would be no more commits than round trips, however many
clients there are. But most of the time the others do agree. So the next one may build on a commit
that is only proposed:

- **`Transaction.propose`** ends a transaction as `commit_start` does: it has an LSN, the turn is
  free, and the next transaction builds on it. Readers do not see it.
- **`Store.settle`** says that the proposed commits up to an LSN count. Readers see them, and
  `commit_finish` of whoever has made them returns.
- **`Store.take_back`** says that all others do not. `commit_finish` is `Failed`, and so is every
  transaction that is built on them, whether it is through or not. The next `begin_write` starts
  from the last commit that counts, once all who have proposed something know.

**What is proposed is not in the log.** Its frames wait in memory, behind the end of the log
(`held.zig`), with the LSNs that they will have there, and `settle` appends them. So the log has
only commits that count, and neither recovery nor the format knows of the others: after a crash
there is nothing to take back. This follows from it:

- Whoever puts frames right into the log has to wait until nothing is held: `commit_start`, and a
  transaction that has more changed pages than it keeps in memory.
- A page that the cache has lost is read from the held frame, or from the log if it has got there.
- If the log does not take what counts, the store is as after a failed sync: `begin_write` is
  `Failed` until it is opened again. The others have a commit then that this one has not.
- Memory holds what is proposed. The caller decides how much that may be, by how many it lets wait.
  A large transaction can put its pages into the log ahead (`Transaction.log_ahead`), which waits
  until it is the only one. Then only its commit is held.

This is for a store with `Options.is_commit_synced` off. With it, a commit that the others have
could still be lost here because the disk fails.

### 6. What has changed since an older commit

`Snapshot.changes_since` tells the changes between two commits that are both being read, in the form
of section 2 and in parts, as if one transaction had made them. This is for somebody who follows a
store at a distance: an archive from which a database can be brought back to any moment, or a copy
that may be some seconds old. It looks now and then, and a page that a hundred commits have changed
since is told once.

- **The pages are found in the versions that are in memory** (ADR-0006 section 4). As long as
  somebody reads the older commit, nothing newer moves to the page file, so each page that has
  changed since still has its version there. Whoever stops reading it has to begin with a copy again.
- **What is free in the later commit is left out.** What was free in the older one is told in whole,
  for a copy has zeros there.
- **`Store.close_lsn`** closes the store and says at which LSN the next `open` finds it. If that is
  not what the follower has written down, somebody has made commits that it does not know. After a
  crash the store comes back at the LSN of its last commit, which is the last one that the follower
  has seen, or not.
- The older commit keeps the log from being cut, as any long reader does. The follower decides how
  far it may fall behind.

## How it is tested

- `changes_test.zig` makes random transactions with savepoints, spilled pages, and pages that go and come
  back, and compares two stores after each of them; and it damages the bytes.
- `changes_since_test.zig` has a copy follow a store through random commits, some steps with none and
  some with several, while the store writes back, is closed and is opened again; and beside a thread
  that commits.
- `stream_test.zig` replaces stores that have gone their own way by larger and smaller ones, goes on with
  changes, and cuts streams off.
- `store_sync_power_test.zig` has the power go off at any change of the disk. What is left must be a commit
  that is not older than the last sync, with all of its pages. Leaving out the sync before a
  write-back, or writing back after a failed one, makes it fail.
- `store_threads_test.zig` syncs in a thread of its own while three others commit.
- `store_propose_power_test.zig` has random lives with up to six commits that wait. The word on them
  comes for some or for none, whenever somebody would have to wait and in between, processes are
  killed, and in the end the power goes off. Nobody ever sees one that does not count, and what is
  left on the disk is a commit that counts.
- `store_propose_threads_test.zig` does it with threads. The number of commits that were
  acknowledged must be the number of changes that are there.

## Consequences

- A page that moves its cells about, as a B+Tree does when it makes room, is almost told in whole. In
  the end the size follows the number of changed pages, not of changed rows.
- `write_changes` has all changes in memory as bytes. It takes the most that the caller allows, and says
  `ChangesTooLong`. For more there is `changes_in_parts`.
- All machines have to have the same page size.

## Alternatives

- **The frames of the log as they are.** They have whole pages with LSNs in them, so a follower would
  have to have the same log, and could not cut it when it likes.
- **Rows instead of pages.** Smaller, and a follower could have other indexes. But then every kind of
  index, the catalog and each statement that changes them needs a form of its own, and a mistake in
  one makes the copies drift apart.
- **What is proposed goes into the log at once**, and a frame that says so takes it back. It would
  need less memory. But then a crash leaves commits in the log of which nobody knows yet whether
  they count, so recovery could not finish before the machine has asked the others.
- **The caller keeps the changed pages of what is proposed**, and gives them to the next transaction.
  It would do again what the store does already for commits that are not durable yet.
- **The caller keeps the note in a page of its own.** It works, and costs a page in the log for each
  commit, just as the meta page does. But then `replace_all` and `write_changes` would have to be
  told to leave that page alone.
