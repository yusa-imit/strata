> Inherited roadmap, frozen at the kingdom restructure (2026-09-05). New work is planned in
> docs/plans/NNN-*.md via plan PRs (citadel/protocol/GITHUB.md).

# strata — Milestones

> 마일스톤은 **이름(테마)** 으로 관리한다. 버전 번호는 릴리즈 시점에 `build.zig.zon` 현재 버전 + 1 로 결정한다.
> 상세 요구사항: `docs/PRD.md`. 진행 상황은 이 파일의 체크박스가 단일 진실이다.

## 현재 상태

- **Phase**: Phase 1 완료(1C mmap 제외, plan 003로 이월) → Phase 2 계획 전
- **버전**: 0.3.0
- **CI**: 초기 워크플로우 등록

## Phase 1 — Codec & File

- [x] 1A `codec/{varint,fixed,crc32c,xxhash}.zig`
- [x] 1B `file/file.zig` — sync/preallocate/lock
- [ ] 1C `file/mmap.zig`
- [x] 1D `testing/crash.zig` — torn-write generator

## Phase 2 — Page & Cache

- [x] 2A `page/{header,manager,freelist}.zig`
- [x] 2B `cache/buffer_pool.zig` (CLOCK), `cache/guard.zig`
- [x] 2C page-size matrix tests

## Phase 3 — WAL & Recovery

- [x] 3A `wal/frame.zig`, `wal/segment.zig`
- [x] 3B `wal/writer.zig` — group commit
- [x] 3C `wal/reader.zig`, `wal/recovery.zig`
- [x] 3D `wal/checkpoint.zig`
- [x] 3E crash-recovery property tests

## Phase 4 — B+Tree & KV

- [ ] 4A `btree/node.zig` — slotted page
- [ ] 4B `btree/tree.zig` — insert/get/delete, split/merge
- [ ] 4C `btree/cursor.zig`, `btree/overflow.zig`
- [ ] 4D `kv/{db,batch,iterator}.zig` (btree engine)
- [ ] 4E B+Tree fuzz campaign

## Phase 5 — LSM

- [ ] 5A `lsm/memtable.zig`, `lsm/sstable.zig`
- [ ] 5B `lsm/compaction.zig`, `lsm/manifest.zig`
- [ ] 5C `kv/db.zig` LSM engine option
- [ ] 5D block compression (optional)

## Phase 6 — Snapshot & Integration

- 6A `snapshot/{writer,reader}.zig`: dropped on 2026-12-31. `store.Snapshot.write_to` writes a commit into a
  stream, and a backup of a `kv.Db` is a scan.
- [ ] 6B synod LogStore adapter
- [ ] 6C zoltraak AOF on strata WAL (PoC)
- [ ] 6D silica page/cache/wal on strata (PoC)


## 성능 목표

`docs/PRD.md` §5 참조. 각 Phase 완료 시 `zig build bench` 결과를 아래에 기록한다.

| 날짜 | 지표 | 측정값 | 목표 | 비고 |
|---|---|---|---|---|
| 2026-10-04 | crc32c hardware (1 MiB buffer) | 5.342 GB/s | — | Apple aarch64, ReleaseFast |
| 2026-10-04 | crc32c software (1 MiB buffer) | 0.577 GB/s | — | Apple aarch64, ReleaseFast |
| 2026-10-04 | xxhash64 (1 MiB buffer) | 26.237 GB/s | — | Apple aarch64, ReleaseFast |
| 2026-10-04 | varint encode (mixed 1–10 B) | 198.4 M ops/s | — | Apple aarch64, ReleaseFast |
| 2026-10-04 | varint decode (mixed 1–10 B) | 151.1 M ops/s | — | Apple aarch64, ReleaseFast |
| 2026-10-12 | pool hit (fetch+release, 4 KiB) | 197.1 M ops/s | — | Apple aarch64, ReleaseFast; floor for PRD §5 B+Tree get 5M ops/s |
| 2026-10-12 | pool miss + clean evict (4 KiB) | 1.26 M ops/s | — | Apple aarch64, ReleaseFast; pread from OS page cache, 256 frames over 1024 pages |
| 2026-11-01 | B+Tree get (4 KiB, hot pool, 100k keys) | 5.01 M ops/s | 5 M | Apple aarch64, ReleaseFast; PRD §5 floor met with ~0.2% margin |
| 2026-11-01 | B+Tree sequential insert (4 KiB, unlogged) | 1.26 M ops/s | 1 M | Apple aarch64, ReleaseFast; 100k ascending keys into a fresh tree |
| 2026-11-01 | B+Tree logged insert (4 KiB, `page_images` frame per op) | 0.22 M ops/s | — | Apple aarch64, ReleaseFast; recorded, not gated (a whole page image per insert) |
| 2026-11-13 | WAL append (128 B payload, 145 B frame, group commit) | 0.905 M ops/s | 0.2 M | Apple aarch64, ReleaseFast; sync policy `.fdatasync`, one `commit` per 4096 appends (256 syncs for 1 Mi appends), one caller; floor met |
| 2026-11-13 | WAL replay (1 GiB log, 7.4 M frames, counting `Apply`) | 5.222 s | 5 s | Apple aarch64, ReleaseFast; log written with `.none` (setup), page cache warm; floor missed by 4% before the `wal.Reader` read-ahead window (#91) |
| 2026-11-18 | WAL replay (1 GiB log, 7.4 M frames, counting `Apply`) | 0.284 s | 5 s | Apple aarch64, ReleaseFast; after the read-ahead window (#91), page cache warm; floor met. Append re-measured 0.940 M ops/s, `.fdatasync` (macOS: not `F_FULLFSYNC`) |
