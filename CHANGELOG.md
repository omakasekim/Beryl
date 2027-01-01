# Changelog

All notable changes to this project will be documented in this file.

## 0.5.1 - 2027-01-02

### Fixed
- Saving through a symbolic link whose file did not exist yet put the database in the place of the link, and the file it names was never created. The link is now followed, and the lock file is next to the database.

## 0.5.0 - 2026-12-24

### Fixed
- `put` and `compact` replaced any file given as `--db`, a text file for example, with a new database. Files that are not Beryl logs are now refused and left unchanged.
- Damage in the middle of a log made every later commit vanish silently, and the next write removed them from disk. Such a log is now refused (`error.DamagedLog`); a torn last record is still dropped, with a warning.
- Processes writing at the same time lost each other's commits (20 parallel `put`s kept 14). Writing commands now take a lock (`WriteLock`).
- A failed `fsync` was ignored. It is now an error; on macOS the data is flushed out of the drive's cache, and the directory is flushed after the rename.
- Saving reset the file's permissions (0600 became 0644) and replaced a symbolic link by a file.
- A log with the largest transaction id overflowed a counter.
- JSON output turned every non-ASCII character into its Latin-1 bytes (`é` became `Ã©`).
- Unknown options were stored as keys or values, surplus arguments were ignored, and `verify` reported a missing file as intact.
- C functions accept a null pointer for an empty key or value.

### Changed
- Exit codes: 0 success, 1 key not found or damage found, 2 error. Every handled error used to exit with 0. "Not found" is written to standard error, where it cannot be taken for a value.
- Commands other than `put` no longer treat a missing file as an empty database.
- The command line tool frees memory as it goes; peak RSS of `bench 20000`: 138 MB -> 50 MB.

### Added
- C functions `beryl_open` and `beryl_save`; C programs could not store a database before.
- Tests for damage at every byte, truncation at every length, every allocation failure, permissions and links.

## 0.4.0 - 2026-12-22

### Changed
- WAL recovery no longer copies keys and values. `WalReader.next` copied each key and value into the recovery arena and `recoverFromWal` then duplicated both again for the pending-transaction list; recovery now reads records with the new `WalReader.nextBorrowed`, whose keys and values are slices of the WAL buffer, and the B-Tree copies them once into pages on commit. Recovery scratch memory drops by two copies of every key and value. Decoding a 4.7 MB WAL (20,000 puts with 192-byte values): 4.1-4.8 ms -> 2.4-2.9 ms. Whole recovery is dominated by the B-Tree replay and is unchanged within noise (370-440 ms both, ReleaseFast, Apple Silicon, heavily loaded machine).
- `WalReader.next(arena)` keeps its signature and copies each key and value once instead of allocating then copying.

### Added
- `WalReader.nextBorrowed()`: allocation-free record decoding.
- Tests: borrowed slices point into the input while `next` returns equal copies, torn-tail handling for both, and recovery that stays correct after the source buffer is overwritten and freed.

## 0.3.0 - 2026-12-22

### Changed
- Transaction-local page reuse: pages allocated by the open transaction were copied again on every later write in the same transaction; they are now rewritten in place (`CowBTree.beginMutableScope`/`endMutableScope`, opened by `beginTransaction` and WAL replay, closed by commit/rollback). Committed snapshots stay immutable. `bench 20000`: 139,698 -> 5,083 pages allocated, peak RSS 2.98 GB -> 142 MB.
- Every put/delete now reserves its worst-case page budget up front, so a structural mutation can no longer fail half way with OutOfMemory and leave the in-flight tree inconsistent.
- `get` searches a validated zero-copy `PageView` of each page instead of deserializing up to 17 fixed-size `KeyValue`s per level; `KeyValue.init` zeroes only the unused tail.
- CRC32 for pages and WAL frames switched from the byte-at-a-time `std.hash.Crc32` to a slicing-by-8 implementation with identical output (on-disk format unchanged). 1 KB: 1.85 us -> 0.36 us.
- Throughput (`bench 20000`, ReleaseFast): put 66k -> 246k ops/s, get 206k -> 1.25M ops/s, WAL recovery 308 -> 77 ms, delete 30k -> 138k ops/s.

### Added
- Tests: randomized multi-transaction test checking every committed snapshot stays byte-for-byte readable while pages are reused, a page-budget test for bulk transactions, and CRC32 equivalence against `std.hash.Crc32` for every length 0-1024 and split point.

## 0.2.0 - 2026-11-20

### Added
- Full Copy-on-Write B-Tree `delete` with in-order predecessor replacement, left/right sibling borrowing, node merging, and root height collapse while keeping historical snapshots immutable.
- Ordered `scanRange` and `scanPrefix` queries with optional limits and inclusive/exclusive upper bounds across live and historical snapshot roots.
- Structural and cryptographic B-Tree verifier (`CowBTree.verify`, `BerylEngine.verify`) checking CRC32 checksums, strict key ordering, ancestor bounds, occupancy, height uniformity, and page-ID consistency.
- Zero-allocation WAL stream inspector (`wal.inspectWal`) and explicit `RecordType.abort` journaling for transaction rollbacks.
- Live CoW page garbage collection and WAL compaction (`BerylEngine.compact` and `BerylEngine.compactWithPinnedSnapshots`) preserving deduplicated shared subtrees across pinned snapshots.
- Atomic file-backed WAL persistence (`BerylEngine.openFile`, `BerylEngine.saveFile`) using fsync and atomic rename.
- Expanded CLI with persistent `--db <path>`, `--json` output mode, and `delete`, `scan`, `stats`, `verify`, `compact`, and multi-phase `bench` subcommands.
- Expanded C-ABI exports: `beryl_begin`, `beryl_get`, `beryl_get_at`, `beryl_delete`, `beryl_checkpoint`, `beryl_compact`, `beryl_verify`, and `beryl_count`.
- Randomized differential model tests, page-budget stress tests, WAL bit-flip/truncation fault-injection tests, file-persistence round-trip tests, and C-ABI lifecycle tests.

### Fixed
- Fixed classic B-Tree leaf split promotion and internal-node in-place key update handling to eliminate duplicate promoted keys and stale reads on updated median keys.
- Aligned `PageHeader` to the documented 32-byte layout, extended page CRC32 to cover header fields plus payload, added `num_keys` bounds validation on deserialization, and added byte-budget-aware page splitting to prevent 4KB page overflows with maximal 64B keys and 192B values.
- Fixed WAL crash recovery to isolate pending operations by `tx_id`, replay deletes, honor aborts, preserve clean WAL prefixes across repeated crash-recovery cycles, avoid integer overflow on corrupted `payload_len` headers, and validate key/value sizes before journaling.

## 0.1.0 - 2026-11-08

### Added
- Initial release of Beryl crash-consistent append-only B-Tree and WAL engine.
- Copy-on-Write (CoW) B-Tree node mutation with historical snapshot persistence.
- Deterministic Write-Ahead Log (WAL) record journaling with CRC32 frame checksums.
- Crash recovery scanner with automatic uncommitted partial transaction rollback.
- Native command-line interface and C-ABI export symbols for external language embedding.
