# Beryl

Crash-Consistent Append-Only B-Tree & WAL Engine

A high-performance embedded key-value storage engine built on an immutable Copy-on-Write (CoW) B-Tree and a deterministic Write-Ahead Log (WAL), written in Zig.

## Architecture

- Persistent CoW B-Tree: Every insert, update, and rebalancing delete copies the pages it touches into new versioned 4096-byte pages with binary-search lookup and byte-budget-aware splitting. Pages created inside the still-open transaction are not reachable from any snapshot, so later writes in the same transaction rewrite them in place instead of copying again. Committed snapshot roots stay immutable and readable while later transactions run. An engine is not thread-safe: use it from one thread at a time.
- Zero-Copy Point Lookups: `get` binary-searches a validated view of each serialized page (same bounds and CRC32 checks as full deserialization) instead of materializing the node; CRC32 uses a slicing-by-8 table, bit-identical to `std.hash.Crc32`.
- Ordered Range & Prefix Scans: Supports lexicographical range queries (`[start, end)` / `[start, end]`) with optional limits and prefix scans over live state or any historical snapshot root.
- Deterministic WAL Journal: Mutations (`put`, `delete`), transaction boundaries (`commit`, `abort`), and `checkpoint` markers are framed with length prefixes and CRC32 checksums covering header and payload.
- Crash-Consistent Recovery & Integrity Verification: `recoverFromWal` groups operations by transaction ID, replays committed writes and deletes, discards aborted or partial in-flight transactions, and strips torn tail records. Since 0.4.0 replay reads records with `WalReader.nextBorrowed`, so keys and values are taken straight from the WAL buffer and copied only once, into B-Tree pages. `verify` validates both WAL CRC32 framing and B-Tree ordering, balance, height, and page-header checksum invariants.
- Live Compaction & Snapshot GC: `compact` and `compactWithPinnedSnapshots` reclaim unreachable CoW pages while preserving shared subtrees across pinned snapshots, and rewrite the WAL to a minimal live checkpoint.
- Atomic File Persistence: `saveFile` writes a temporary file, flushes it to the device (`F_FULLFSYNC` on macOS, `fsync` elsewhere), renames it over the old one and flushes the directory. A failed flush is an error. Permissions and symbolic links are kept.
- C-ABI Library: `libberyl` can be embedded in C, Rust, Python, and Go.

## Limits and Damaged Files

- Keys have at most 64 bytes and values at most 192. The whole database lives in memory, and every save writes the whole log, so each `beryl put` costs time proportional to the file. For many writes use the library with one save per batch, and `compact` now and then.
- An incomplete or damaged last record is dropped, with a warning. If valid records follow the damage, or the file is not a Beryl log at all, commands refuse to open it (`error.DamagedLog`, `error.NotABerylLog`) and leave it unchanged. `beryl verify` prints how many bytes before the damage are valid; `head -c <bytes> old.wal > new.wal` keeps those.
- `put`, `delete` and `compact` hold a lock on `<database>.lock` so that processes running at once do not lose each other's writes. The empty lock file stays. The library offers it as `WriteLock`; the C functions do not lock.

## Performance

`beryl bench 20000` (ReleaseFast, Apple Silicon, median of 3 runs; 100 puts per transaction). The times were measured for 0.3.0 on an idle machine and have not changed measurably since; the peak RSS of the bench command is now 50 MB.

| Phase | 0.2.0 | 0.3.0 |
|---|---|---|
| Put | 66k ops/s | 246k ops/s |
| Get | 206k ops/s | 1.25M ops/s |
| WAL recovery (1.35 MB) | 308 ms | 77 ms |
| Delete | 30k ops/s | 138k ops/s |
| Pages allocated before compaction | 139,698 | 5,083 |
| Peak RSS | 2.98 GB | 142 MB |

## Data Model & Page Layout

```
+-------------------------------------------------------------+
| Page Header (32 bytes, CRC32 covers header + payload)       |
| Magic (4B) | PageId (4B) | Generation (8B) | NumKeys (2B)   |
| IsLeaf (1B)| Reserved (9B)| CRC32 Checksum (4B)             |
+-------------------------------------------------------------+
| Ordered Key-Value Slots (up to 16 keys per 4KB node)        |
+-------------------------------------------------------------+
| Child Page Pointers (Internal nodes only: num_keys + 1)     |
+-------------------------------------------------------------+
```

## CLI Usage

All stateful commands persist to `beryl.wal` by default (override with `--db <path>`) and support `--json` for structured output. Text in JSON is UTF-8; a key or value that is not valid UTF-8 has one `\u00XX` per byte and also appears as `key_hex` or `value_hex`. `--` ends the options, for keys and values that start with `--`.

Exit codes: `0` success, `1` key not found or `verify` found damage, `2` error. Only `put` creates a missing database.

```bash
# Put key-value pairs and commit
beryl put --db store.wal config:cluster_id eu-west-01
beryl put --db store.wal config:replicas 3

# Retrieve value
beryl get --db store.wal config:cluster_id

# Ordered prefix or range scans
beryl scan --db store.wal --prefix config:
beryl scan --db store.wal --start config:a --end config:z --limit 10 --json

# Delete key
beryl delete --db store.wal config:replicas

# Inspect stats, verify integrity, and compact dead pages / WAL history
beryl stats --db store.wal --json
beryl verify --db store.wal
beryl compact --db store.wal

# Run CoW B-Tree + WAL benchmark (put, get, scan, recovery, delete, compact)
beryl bench 1000
beryl bench 1000 --json
```

## C-ABI Interface

```c
void*    beryl_create(void);
void*    beryl_open(const uint8_t* path, size_t path_len);               /* NULL on failure */
int32_t  beryl_save(void* handle, const uint8_t* path, size_t path_len); /* no open transaction */
void     beryl_destroy(void* handle);
uint64_t beryl_begin(void* handle);
int32_t  beryl_put(void* handle, const uint8_t* key, size_t key_len, const uint8_t* val, size_t val_len);
int32_t  beryl_get(void* handle, const uint8_t* key, size_t key_len, uint8_t* out_buf, size_t out_cap, size_t* out_len);
int32_t  beryl_get_at(void* handle, uint32_t root_id, const uint8_t* key, size_t key_len, uint8_t* out_buf, size_t out_cap, size_t* out_len);
int32_t  beryl_delete(void* handle, const uint8_t* key, size_t key_len);
uint32_t beryl_commit(void* handle);
void     beryl_rollback(void* handle);
int32_t  beryl_checkpoint(void* handle);
int32_t  beryl_compact(void* handle);
int32_t  beryl_verify(void* handle);
size_t   beryl_count(void* handle);
```

Functions returning `int32_t` give `0` for success, `1` for a missing key, and a negative number for an error: `-1` null handle, `-2` failed operation, `-3` output buffer too small (`*out_len` holds the size needed) or, from `beryl_verify`, a damaged log.

## Building and Testing

```bash
# Run unit and differential property tests
zig build test

# Build native binary and shared library
zig build -Doptimize=ReleaseFast
```

## License

MIT License - Copyright (c) 2026 Jeong Hoon Kim
