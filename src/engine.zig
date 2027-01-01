const std = @import("std");
const builtin = @import("builtin");
pub const wal = @import("wal.zig");
pub const btree = @import("btree.zig");

pub const SnapshotInfo = struct {
    tx_id: u64,
    root_page_id: btree.PageId,
    generation: u64,
};

pub const EngineStats = struct {
    tree: btree.TreeStats,
    wal: wal.WalInspection,
    committed_root: btree.PageId,
    active_tx_id: u64,
    tx_in_progress: bool,
    snapshot_count: usize,
};

pub const VerificationReport = struct {
    wal: wal.WalInspection,
    committed_tree: btree.TreeStats,
    active_tree: ?btree.TreeStats,
    ok: bool,
};

pub const CompactionReport = struct {
    pages_before: usize,
    pages_after: usize,
    pages_reclaimed: usize,
    wal_bytes_before: usize,
    wal_bytes_after: usize,
    live_keys: usize,
    new_root_page_id: btree.PageId,
};

/// A buffered write of an uncommitted transaction during recovery. Keys and
/// values point into the WAL buffer being replayed; nothing is copied until
/// the B-Tree stores them on commit.
const PendingOp = union(enum) {
    put: struct { key: []const u8, val: []const u8 },
    delete: struct { key: []const u8 },
};

pub const BerylEngine = struct {
    allocator: std.mem.Allocator,
    store: *btree.PageStore,
    tree: btree.CowBTree,
    wal_writer: wal.WalWriter,
    committed_root: btree.PageId,
    active_tx_id: u64,
    tx_in_progress: bool,
    tx_dirty: bool = false,
    snapshots: std.ArrayList(SnapshotInfo) = .empty,
    /// Bytes at the end of the recovered log that were not a valid record and
    /// were left out.
    dropped_tail_bytes: usize = 0,

    pub fn init(allocator: std.mem.Allocator) !BerylEngine {
        const store_ptr = try allocator.create(btree.PageStore);
        errdefer allocator.destroy(store_ptr);
        store_ptr.* = btree.PageStore.init(allocator);
        errdefer store_ptr.deinit();

        const tree = try btree.CowBTree.init(store_ptr);
        const root_id = tree.root_id;

        return BerylEngine{
            .allocator = allocator,
            .store = store_ptr,
            .tree = tree,
            .wal_writer = wal.WalWriter.init(allocator),
            .committed_root = root_id,
            .active_tx_id = 1,
            .tx_in_progress = false,
            .tx_dirty = false,
            .snapshots = .empty,
        };
    }

    pub fn deinit(self: *BerylEngine) void {
        self.snapshots.deinit(self.allocator);
        self.wal_writer.deinit();
        self.store.deinit();
        self.allocator.destroy(self.store);
    }

    pub fn beginTransaction(self: *BerylEngine) !u64 {
        if (self.tx_in_progress) return error.TransactionAlreadyActive;
        if (self.active_tx_id == std.math.maxInt(u64)) return error.TransactionIdExhausted;
        self.tx_in_progress = true;
        self.tx_dirty = false;
        // Pages allocated by this transaction are invisible to every snapshot
        // until commit, so repeated writes may reuse them in place.
        self.tree.beginMutableScope();
        return self.active_tx_id;
    }

    pub fn put(self: *BerylEngine, key: []const u8, value: []const u8) !void {
        if (key.len > btree.MAX_KEY_LEN or value.len > btree.MAX_VAL_LEN) {
            return error.KeyValueTooLarge;
        }

        const started_implicitly = !self.tx_in_progress;
        if (started_implicitly) {
            _ = try self.beginTransaction();
        }
        errdefer if (started_implicitly) {
            self.tx_in_progress = false;
            self.tx_dirty = false;
            self.tree.endMutableScope();
        };

        const wal_mark = self.wal_writer.buffer.items.len;
        errdefer self.wal_writer.truncate(wal_mark);

        try self.wal_writer.appendRecord(.{
            .put = .{
                .tx_id = self.active_tx_id,
                .key = key,
                .value = value,
            },
        });

        _ = try self.tree.put(key, value);
        self.tx_dirty = true;
    }

    pub fn delete(self: *BerylEngine, key: []const u8) !bool {
        if (key.len > btree.MAX_KEY_LEN) {
            return error.KeyValueTooLarge;
        }

        const current_root = if (self.tx_in_progress) self.tree.root_id else self.committed_root;
        if ((try self.tree.get(current_root, key)) == null) {
            return false;
        }

        const started_implicitly = !self.tx_in_progress;
        if (started_implicitly) {
            _ = try self.beginTransaction();
        }
        errdefer if (started_implicitly) {
            self.tx_in_progress = false;
            self.tx_dirty = false;
            self.tree.endMutableScope();
        };

        const wal_mark = self.wal_writer.buffer.items.len;
        errdefer self.wal_writer.truncate(wal_mark);

        try self.wal_writer.appendRecord(.{
            .delete = .{
                .tx_id = self.active_tx_id,
                .key = key,
            },
        });

        const outcome = try self.tree.delete(key);
        self.tx_dirty = true;
        return outcome.deleted;
    }

    pub fn get(self: *const BerylEngine, key: []const u8) !?btree.KeyValue {
        const root = if (self.tx_in_progress) self.tree.root_id else self.committed_root;
        return try self.tree.get(root, key);
    }

    pub fn getAtSnapshot(self: *const BerylEngine, root_id: btree.PageId, key: []const u8) !?btree.KeyValue {
        return try self.tree.get(root_id, key);
    }

    pub fn scanRange(
        self: *const BerylEngine,
        allocator: std.mem.Allocator,
        opts: btree.RangeOptions,
    ) ![]btree.KeyValue {
        const root = if (self.tx_in_progress) self.tree.root_id else self.committed_root;
        return try self.tree.scanRange(allocator, root, opts);
    }

    pub fn scanRangeAtSnapshot(
        self: *const BerylEngine,
        allocator: std.mem.Allocator,
        root_id: btree.PageId,
        opts: btree.RangeOptions,
    ) ![]btree.KeyValue {
        return try self.tree.scanRange(allocator, root_id, opts);
    }

    pub fn scanPrefix(
        self: *const BerylEngine,
        allocator: std.mem.Allocator,
        prefix: []const u8,
        limit: ?usize,
    ) ![]btree.KeyValue {
        const root = if (self.tx_in_progress) self.tree.root_id else self.committed_root;
        return try self.tree.scanPrefix(allocator, root, prefix, limit);
    }

    pub fn scanPrefixAtSnapshot(
        self: *const BerylEngine,
        allocator: std.mem.Allocator,
        root_id: btree.PageId,
        prefix: []const u8,
        limit: ?usize,
    ) ![]btree.KeyValue {
        return try self.tree.scanPrefix(allocator, root_id, prefix, limit);
    }

    pub fn count(self: *const BerylEngine) !usize {
        const root = if (self.tx_in_progress) self.tree.root_id else self.committed_root;
        return try self.tree.count(root);
    }

    pub fn commit(self: *BerylEngine) !btree.PageId {
        if (!self.tx_in_progress) return self.committed_root;

        const new_root = self.tree.root_id;
        const tx_id = self.active_tx_id;
        const gen = self.tree.generation;

        const wal_mark = self.wal_writer.buffer.items.len;
        errdefer self.wal_writer.truncate(wal_mark);

        try self.wal_writer.appendRecord(.{
            .commit = .{
                .tx_id = tx_id,
                .root_page_id = new_root,
                .generation = gen,
            },
        });

        try self.snapshots.append(self.allocator, .{
            .tx_id = tx_id,
            .root_page_id = new_root,
            .generation = gen,
        });

        self.tree.endMutableScope();
        self.committed_root = new_root;
        self.active_tx_id += 1;
        self.tx_in_progress = false;
        self.tx_dirty = false;
        return self.committed_root;
    }

    pub fn rollback(self: *BerylEngine) void {
        if (!self.tx_in_progress) return;
        self.tree.endMutableScope();
        self.tree.root_id = self.committed_root;
        if (self.tx_dirty) {
            // Record explicit abort and advance tx_id so aborted ops can never
            // be conflated with a subsequent transaction during WAL replay.
            self.wal_writer.appendRecord(.{
                .abort = .{ .tx_id = self.active_tx_id },
            }) catch {};
            self.active_tx_id += 1;
        }
        self.tx_dirty = false;
        self.tx_in_progress = false;
    }

    pub fn checkpoint(self: *BerylEngine) !void {
        if (self.tx_in_progress) return error.CannotCheckpointActiveTx;
        try self.wal_writer.appendRecord(.{
            .checkpoint = .{
                .checkpoint_seq = self.active_tx_id,
                .root_page_id = self.committed_root,
            },
        });
    }

    pub fn getWalBytes(self: *const BerylEngine) []const u8 {
        return self.wal_writer.buffer.items;
    }

    pub fn getSnapshots(self: *const BerylEngine) []const SnapshotInfo {
        return self.snapshots.items;
    }

    pub fn stats(self: *const BerylEngine) !EngineStats {
        const root = if (self.tx_in_progress) self.tree.root_id else self.committed_root;
        const tree_stats = try self.tree.stats(root);
        const wal_insp = wal.inspectWal(self.getWalBytes());
        return .{
            .tree = tree_stats,
            .wal = wal_insp,
            .committed_root = self.committed_root,
            .active_tx_id = self.active_tx_id,
            .tx_in_progress = self.tx_in_progress,
            .snapshot_count = self.snapshots.items.len,
        };
    }

    pub fn verify(self: *const BerylEngine) !VerificationReport {
        const wal_insp = wal.inspectWal(self.getWalBytes());
        const committed_stats = try self.tree.verify(self.committed_root);
        const active_stats: ?btree.TreeStats = if (self.tx_in_progress and self.tree.root_id != self.committed_root)
            try self.tree.verify(self.tree.root_id)
        else
            null;

        return .{
            .wal = wal_insp,
            .committed_tree = committed_stats,
            .active_tree = active_stats,
            .ok = wal_insp.clean,
        };
    }

    /// Reclaims unreachable CoW pages and compacts the WAL down to the live committed state.
    pub fn compact(self: *BerylEngine) !CompactionReport {
        var empty_in: [0]btree.PageId = .{};
        var empty_out: [0]btree.PageId = .{};
        return try self.compactWithPinnedSnapshots(&empty_in, &empty_out);
    }

    /// Reclaims unreachable CoW pages while preserving `committed_root` plus all
    /// `pinned_roots`, deduplicating shared CoW subtrees and writing remapped
    /// root page IDs to `out_remapped`. Also rewrites the WAL to a minimal
    /// compacted checkpoint of the live committed state.
    pub fn compactWithPinnedSnapshots(
        self: *BerylEngine,
        pinned_roots: []const btree.PageId,
        out_remapped: []btree.PageId,
    ) !CompactionReport {
        if (self.tx_in_progress) return error.CannotCompactActiveTx;
        if (pinned_roots.len != out_remapped.len) return error.InvalidPinnedBuffer;
        if (self.active_tx_id == std.math.maxInt(u64)) return error.TransactionIdExhausted;

        const pages_before = self.store.allocatedPageCount();
        const wal_bytes_before = self.wal_writer.buffer.items.len;

        const new_store_ptr = try self.allocator.create(btree.PageStore);
        errdefer self.allocator.destroy(new_store_ptr);
        new_store_ptr.* = btree.PageStore.init(self.allocator);
        errdefer new_store_ptr.deinit();

        var remap = std.AutoHashMap(btree.PageId, btree.PageId).init(self.allocator);
        defer remap.deinit();

        const new_committed_root = try self.store.cloneReachableSubtree(
            new_store_ptr,
            self.committed_root,
            &remap,
        );

        const temp_remapped = try self.allocator.alloc(btree.PageId, pinned_roots.len);
        defer self.allocator.free(temp_remapped);
        for (pinned_roots, 0..) |old_root, i| {
            temp_remapped[i] = try self.store.cloneReachableSubtree(
                new_store_ptr,
                old_root,
                &remap,
            );
        }

        // Build minimal WAL from the live committed key-value set
        const live_items = try self.tree.scanRange(self.allocator, self.committed_root, .{});
        defer self.allocator.free(live_items);

        var new_wal = wal.WalWriter.init(self.allocator);
        errdefer new_wal.deinit();

        const compact_tx_id = self.active_tx_id;
        if (live_items.len > 0) {
            for (live_items) |*kv| {
                try new_wal.appendRecord(.{
                    .put = .{
                        .tx_id = compact_tx_id,
                        .key = kv.getKey(),
                        .value = kv.getValue(),
                    },
                });
            }
            try new_wal.appendRecord(.{
                .commit = .{
                    .tx_id = compact_tx_id,
                    .root_page_id = new_committed_root,
                    .generation = self.tree.generation,
                },
            });
        }
        try new_wal.appendRecord(.{
            .checkpoint = .{
                .checkpoint_seq = compact_tx_id,
                .root_page_id = new_committed_root,
            },
        });

        // Build remapped snapshots list containing any retained snapshots
        var new_snapshots: std.ArrayList(SnapshotInfo) = .empty;
        errdefer new_snapshots.deinit(self.allocator);

        var saw_committed = false;
        for (self.snapshots.items) |snap| {
            if (remap.get(snap.root_page_id)) |mapped_root| {
                if (mapped_root == new_committed_root) saw_committed = true;
                try new_snapshots.append(self.allocator, .{
                    .tx_id = snap.tx_id,
                    .root_page_id = mapped_root,
                    .generation = snap.generation,
                });
            }
        }
        if (!saw_committed and live_items.len > 0) {
            try new_snapshots.append(self.allocator, .{
                .tx_id = compact_tx_id,
                .root_page_id = new_committed_root,
                .generation = self.tree.generation,
            });
        }

        // Commit swap (infallible from here on)
        @memcpy(out_remapped, temp_remapped);

        const old_store = self.store;
        self.store = new_store_ptr;
        old_store.deinit();
        self.allocator.destroy(old_store);

        self.tree = btree.CowBTree.initWithRoot(self.store, new_committed_root, self.tree.generation);
        self.committed_root = new_committed_root;

        self.wal_writer.deinit();
        self.wal_writer = new_wal;

        self.snapshots.deinit(self.allocator);
        self.snapshots = new_snapshots;

        self.active_tx_id = compact_tx_id + 1;

        const pages_after = self.store.allocatedPageCount();
        const pages_reclaimed = if (pages_before >= pages_after) pages_before - pages_after else 0;

        return .{
            .pages_before = pages_before,
            .pages_after = pages_after,
            .pages_reclaimed = pages_reclaimed,
            .wal_bytes_before = wal_bytes_before,
            .wal_bytes_after = self.wal_writer.buffer.items.len,
            .live_keys = live_items.len,
            .new_root_page_id = new_committed_root,
        };
    }

    pub fn recoverFromWal(allocator: std.mem.Allocator, wal_data: []const u8) !BerylEngine {
        var engine = try BerylEngine.init(allocator);
        errdefer engine.deinit();

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const arena_alloc = arena.allocator();

        var reader = wal.WalReader.init(wal_data);

        var pending_by_tx = std.AutoHashMap(u64, std.ArrayList(PendingOp)).init(arena_alloc);
        var max_seen_tx_id: u64 = 0;
        var last_valid_offset: usize = 0;

        while (true) {
            // Stop replay at the exact offset of any torn/corrupted tail
            // record. Borrowed decoding allocates nothing, so every error
            // means a damaged frame.
            const maybe_rec = reader.nextBorrowed() catch |err| switch (err) {
                error.ChecksumMismatch,
                error.TruncatedRecord,
                error.InvalidMagic,
                error.UnknownRecordType,
                error.InvalidPayload,
                => break,
            };

            if (maybe_rec) |rec| {
                last_valid_offset = reader.cursor;
                switch (rec) {
                    .put => |p| {
                        max_seen_tx_id = @max(max_seen_tx_id, p.tx_id);
                        const gop = try pending_by_tx.getOrPut(p.tx_id);
                        if (!gop.found_existing) gop.value_ptr.* = .empty;
                        try gop.value_ptr.append(arena_alloc, .{ .put = .{ .key = p.key, .val = p.value } });
                    },
                    .delete => |d| {
                        max_seen_tx_id = @max(max_seen_tx_id, d.tx_id);
                        const gop = try pending_by_tx.getOrPut(d.tx_id);
                        if (!gop.found_existing) gop.value_ptr.* = .empty;
                        try gop.value_ptr.append(arena_alloc, .{ .delete = .{ .key = d.key } });
                    },
                    .abort => |a| {
                        max_seen_tx_id = @max(max_seen_tx_id, a.tx_id);
                        _ = pending_by_tx.remove(a.tx_id);
                    },
                    .commit => |c| {
                        max_seen_tx_id = @max(max_seen_tx_id, c.tx_id);
                        if (pending_by_tx.fetchRemove(c.tx_id)) |entry| {
                            engine.tree.beginMutableScope();
                            defer engine.tree.endMutableScope();
                            for (entry.value.items) |op| {
                                switch (op) {
                                    .put => |p| _ = try engine.tree.put(p.key, p.val),
                                    .delete => |d| _ = try engine.tree.delete(d.key),
                                }
                            }
                        }
                        engine.committed_root = engine.tree.root_id;
                        try engine.snapshots.append(allocator, .{
                            .tx_id = c.tx_id,
                            .root_page_id = engine.committed_root,
                            .generation = engine.tree.generation,
                        });
                    },
                    .checkpoint => |cp| {
                        max_seen_tx_id = @max(max_seen_tx_id, cp.checkpoint_seq);
                    },
                }
            } else {
                break;
            }
        }

        // Retain the clean validated WAL prefix so subsequent commits remain
        // durable across repeated crash-recovery cycles.
        if (last_valid_offset > 0) {
            try engine.wal_writer.buffer.appendSlice(allocator, wal_data[0..last_valid_offset]);
        }

        engine.tree.root_id = engine.committed_root;
        if (max_seen_tx_id == std.math.maxInt(u64)) return error.TransactionIdExhausted;
        engine.active_tx_id = @max(engine.active_tx_id, max_seen_tx_id + 1);
        engine.dropped_tail_bytes = wal_data.len - last_valid_offset;
        engine.tx_in_progress = false;
        engine.tx_dirty = false;

        return engine;
    }

    /// Loads an engine from a WAL file on disk (creating an empty engine if the
    /// file does not exist yet).
    ///
    /// A damaged or incomplete last record is dropped (`dropped_tail_bytes`).
    /// Saving replaces the whole file, so contents that would be lost that way
    /// are refused: `error.NotABerylLog` for a file that does not begin like a
    /// log, `error.DamagedLog` when valid records follow the damage.
    pub fn openFile(
        allocator: std.mem.Allocator,
        io: std.Io,
        dir: std.Io.Dir,
        sub_path: []const u8,
    ) !BerylEngine {
        const wal_bytes = dir.readFileAlloc(io, sub_path, allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return try BerylEngine.init(allocator),
            else => return err,
        };
        defer allocator.free(wal_bytes);

        if (!wal.beginsLikeWal(wal_bytes)) return error.NotABerylLog;
        var engine = try BerylEngine.recoverFromWal(allocator, wal_bytes);
        errdefer engine.deinit();
        if (engine.dropped_tail_bytes > 0 and
            wal.hasRecordAfter(wal_bytes, wal_bytes.len - engine.dropped_tail_bytes))
        {
            return error.DamagedLog;
        }
        return engine;
    }

    /// Atomically persists the engine's WAL buffer to disk: write to a
    /// temporary file, flush it to the device, rename. An existing file keeps
    /// its permissions, and a symbolic link keeps pointing to it.
    pub fn saveFile(
        self: *const BerylEngine,
        io: std.Io,
        dir: std.Io.Dir,
        sub_path: []const u8,
    ) !void {
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const target = try resolveLinks(io, dir, sub_path, &path_buffer);
        const permissions: ?std.Io.File.Permissions = if (dir.statFile(io, target, .{})) |st|
            st.permissions
        else |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };

        var atomic_file = try dir.createFileAtomic(io, target, .{
            .replace = true,
            .make_path = true,
            .permissions = permissions orelse .default_file,
        });
        defer atomic_file.deinit(io);
        if (permissions) |p| try atomic_file.file.setPermissions(io, p);

        try atomic_file.file.writeStreamingAll(io, self.getWalBytes());
        try syncToDevice(io, atomic_file.file);
        try atomic_file.replace(io);
        syncDirectory(io, dir, target);
    }
};

/// The file behind `sub_path` when it is a symbolic link, so that a rename
/// replaces that file and not the link. The file need not exist yet.
fn resolveLinks(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, buffer: *[std.Io.Dir.max_path_bytes]u8) ![]const u8 {
    var path = sub_path;
    for (0..40) |_| {
        const st = dir.statFile(io, path, .{ .follow_symlinks = false }) catch return path;
        if (st.kind != .sym_link) return path;
        var link_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const link = link_buffer[0..try dir.readLink(io, path, &link_buffer)];
        // A relative link starts at the directory that holds it.
        const parent = if (std.fs.path.isAbsolute(link)) "" else std.fs.path.dirname(path) orelse "";
        const separator = if (parent.len > 0) "/" else "";
        if (parent.len + separator.len + link.len > buffer.len) return error.NameTooLong;
        @memmove(buffer[0..parent.len], parent);
        @memcpy(buffer[parent.len..][0..separator.len], separator);
        @memcpy(buffer[parent.len + separator.len ..][0..link.len], link);
        path = buffer[0 .. parent.len + separator.len + link.len];
    }
    return error.SymLinkLoop;
}

fn syncToDevice(io: std.Io, file: std.Io.File) !void {
    if (builtin.os.tag.isDarwin()) {
        // fsync on macOS leaves the data in the drive's cache. File systems
        // without F_FULLFSYNC fall through to fsync.
        if (std.c.fcntl(file.handle, std.c.F.FULLFSYNC) != -1) return;
    }
    try file.sync(io);
}

/// Makes the rename itself durable. The new contents are in place already, so
/// a file system that cannot flush a directory is not an error.
fn syncDirectory(io: std.Io, dir: std.Io.Dir, path: []const u8) void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    var parent = dir.openDir(io, std.fs.path.dirname(path) orelse ".", .{ .iterate = true }) catch return;
    defer parent.close(io);
    _ = std.posix.system.fsync(parent.handle);
}

/// Keeps other Beryl processes from changing a database between reading and
/// saving it. The lock is held on `<database>.lock`, because saving replaces
/// the database file itself; that empty file stays behind. It is released by
/// the operating system if the process dies.
pub const WriteLock = struct {
    file: std.Io.File,

    /// Waits until no other process holds the lock.
    pub fn acquire(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, db_path: []const u8) !WriteLock {
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const target = try resolveLinks(io, dir, db_path, &path_buffer);
        const lock_path = try std.mem.concat(allocator, u8, &.{ target, ".lock" });
        defer allocator.free(lock_path);
        if (std.fs.path.dirname(lock_path)) |parent| try dir.createDirPath(io, parent);
        return .{ .file = try dir.createFile(io, lock_path, .{ .truncate = false, .lock = .exclusive }) };
    }

    pub fn release(self: *WriteLock, io: std.Io) void {
        self.file.close(io);
        self.* = undefined;
    }
};

test "BerylEngine commit, delete, and rollback" {
    var engine = try BerylEngine.init(std.testing.allocator);
    defer engine.deinit();

    _ = try engine.beginTransaction();
    try engine.put("user:100", "Alice");
    try engine.put("user:101", "Charlie");
    const snap1 = try engine.commit();

    const kv1 = (try engine.get("user:100")).?;
    try std.testing.expectEqualStrings("Alice", kv1.getValue());

    // Start uncommitted tx with put + delete and rollback
    _ = try engine.beginTransaction();
    try engine.put("user:200", "Bob");
    try std.testing.expect(try engine.delete("user:100"));
    try std.testing.expect((try engine.get("user:100")) == null);
    engine.rollback();

    try std.testing.expect((try engine.get("user:200")) == null);
    const kv_recheck = (try engine.get("user:100")).?;
    try std.testing.expectEqualStrings("Alice", kv_recheck.getValue());

    // Commit a real deletion and verify historical snapshot still has old key
    _ = try engine.beginTransaction();
    try std.testing.expect(try engine.delete("user:101"));
    try std.testing.expect(!(try engine.delete("user:999")));
    _ = try engine.commit();

    try std.testing.expect((try engine.get("user:101")) == null);
    try std.testing.expectEqualStrings("Charlie", (try engine.getAtSnapshot(snap1, "user:101")).?.getValue());
}

test "BerylEngine crash recovery with partial transaction, rollbacks, deletes, and torn tail" {
    var eng1 = try BerylEngine.init(std.testing.allocator);
    defer eng1.deinit();

    // Tx 1: committed
    _ = try eng1.beginTransaction();
    try eng1.put("k1", "committed_v1");
    try eng1.put("k_del", "to_be_deleted");
    _ = try eng1.commit();

    // Tx 2: explicitly rolled back (must NEVER resurrect after WAL recovery!)
    _ = try eng1.beginTransaction();
    try eng1.put("k_rolled_back", "ghost_val");
    engine_rollback_check: {
        eng1.rollback();
        break :engine_rollback_check;
    }

    // Tx 3: committed delete + update
    _ = try eng1.beginTransaction();
    try std.testing.expect(try eng1.delete("k_del"));
    try eng1.put("k1", "updated_v1");
    _ = try eng1.commit();
    try eng1.checkpoint();

    // Tx 4: uncommitted (simulated crash before commit) + corrupted tail bytes
    _ = try eng1.beginTransaction();
    try eng1.put("k2", "uncommitted_v2");

    var corrupted_wal = std.ArrayList(u8).empty;
    defer corrupted_wal.deinit(std.testing.allocator);
    try corrupted_wal.appendSlice(std.testing.allocator, eng1.getWalBytes());
    try corrupted_wal.appendSlice(std.testing.allocator, &[_]u8{ 0x59, 0x52, 0x45, 0x42, 0x01, 0xFF, 0xAA });

    // Recover from WAL with torn tail
    var eng_recovered = try BerylEngine.recoverFromWal(std.testing.allocator, corrupted_wal.items);
    defer eng_recovered.deinit();

    try std.testing.expectEqualStrings("updated_v1", (try eng_recovered.get("k1")).?.getValue());
    try std.testing.expect((try eng_recovered.get("k_del")) == null);
    try std.testing.expect((try eng_recovered.get("k_rolled_back")) == null);
    try std.testing.expect((try eng_recovered.get("k2")) == null);

    // Recovered engine must remain durable across a SECOND write + recovery cycle
    try eng_recovered.put("k3", "post_recovery_v3");
    _ = try eng_recovered.commit();

    const report = try eng_recovered.verify();
    try std.testing.expect(report.ok);
    try std.testing.expectEqual(@as(usize, 2), report.committed_tree.key_count);

    var eng_recovered_2 = try BerylEngine.recoverFromWal(std.testing.allocator, eng_recovered.getWalBytes());
    defer eng_recovered_2.deinit();

    try std.testing.expectEqualStrings("updated_v1", (try eng_recovered_2.get("k1")).?.getValue());
    try std.testing.expectEqualStrings("post_recovery_v3", (try eng_recovered_2.get("k3")).?.getValue());
    try std.testing.expect((try eng_recovered_2.get("k2")) == null);
    try std.testing.expect((try eng_recovered_2.get("k_rolled_back")) == null);
}

test "BerylEngine compaction reclaims dead pages, shrinks WAL, and preserves pinned snapshots" {
    var eng = try BerylEngine.init(std.testing.allocator);
    defer eng.deinit();

    var kbuf: [24]u8 = undefined;
    var vbuf: [32]u8 = undefined;

    // Populate initial state and pin snapshot 1
    _ = try eng.beginTransaction();
    for (0..30) |i| {
        const k = std.fmt.bufPrint(&kbuf, "item:{d:0>3}", .{i}) catch unreachable;
        const v = std.fmt.bufPrint(&vbuf, "gen1:{d:0>3}", .{i}) catch unreachable;
        try eng.put(k, v);
    }
    const pinned_snap = try eng.commit();

    // Churn overwrites and deletions to accumulate dead CoW pages and WAL history
    for (0..4) |round| {
        _ = try eng.beginTransaction();
        for (0..30) |i| {
            const k = std.fmt.bufPrint(&kbuf, "item:{d:0>3}", .{i}) catch unreachable;
            const v = std.fmt.bufPrint(&vbuf, "round{d}:{d:0>3}", .{ round, i }) catch unreachable;
            try eng.put(k, v);
        }
        _ = try eng.commit();
    }

    _ = try eng.beginTransaction();
    for (15..30) |i| {
        const k = std.fmt.bufPrint(&kbuf, "item:{d:0>3}", .{i}) catch unreachable;
        _ = try eng.delete(k);
    }
    _ = try eng.commit();

    // Compact while pinning `pinned_snap`
    var remapped: [1]btree.PageId = undefined;
    const comp = try eng.compactWithPinnedSnapshots(&[_]btree.PageId{pinned_snap}, &remapped);

    try std.testing.expect(comp.pages_reclaimed > 0);
    try std.testing.expect(comp.pages_after < comp.pages_before);
    try std.testing.expect(comp.wal_bytes_after < comp.wal_bytes_before);
    try std.testing.expectEqual(@as(usize, 15), comp.live_keys);

    // Verify compacted live state
    const ver = try eng.verify();
    try std.testing.expect(ver.ok);
    try std.testing.expectEqual(@as(usize, 15), ver.committed_tree.key_count);
    try std.testing.expectEqualStrings("round3:000", (try eng.get("item:000")).?.getValue());
    try std.testing.expect((try eng.get("item:020")) == null);

    // Pinned historical snapshot survived compaction with remapped root page ID!
    try std.testing.expectEqualStrings("gen1:000", (try eng.getAtSnapshot(remapped[0], "item:000")).?.getValue());
    try std.testing.expectEqualStrings("gen1:020", (try eng.getAtSnapshot(remapped[0], "item:020")).?.getValue());

    // Recovering from the compacted WAL reproduces the exact live state
    var recovered = try BerylEngine.recoverFromWal(std.testing.allocator, eng.getWalBytes());
    defer recovered.deinit();
    try std.testing.expectEqual(@as(usize, 15), try recovered.count());
    try std.testing.expectEqualStrings("round3:014", (try recovered.get("item:014")).?.getValue());
    try std.testing.expect((try recovered.get("item:015")) == null);
}

test "BerylEngine file-backed persistence round-trip and compaction" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const io = std.testing.io;

    {
        var eng = try BerylEngine.openFile(std.testing.allocator, io, tmp.dir, "store.wal");
        defer eng.deinit();

        try eng.put("cfg:region", "ap-northeast-2");
        try eng.put("cfg:replicas", "3");
        _ = try eng.commit();
        try eng.saveFile(io, tmp.dir, "store.wal");
    }

    {
        var eng = try BerylEngine.openFile(std.testing.allocator, io, tmp.dir, "store.wal");
        defer eng.deinit();

        try std.testing.expectEqualStrings("ap-northeast-2", (try eng.get("cfg:region")).?.getValue());
        try std.testing.expectEqualStrings("3", (try eng.get("cfg:replicas")).?.getValue());

        try std.testing.expect(try eng.delete("cfg:replicas"));
        try eng.put("cfg:tier", "nvme");
        _ = try eng.commit();
        _ = try eng.compact();
        try eng.saveFile(io, tmp.dir, "store.wal");
    }

    {
        var eng = try BerylEngine.openFile(std.testing.allocator, io, tmp.dir, "store.wal");
        defer eng.deinit();

        try std.testing.expectEqual(@as(usize, 2), try eng.count());
        try std.testing.expectEqualStrings("ap-northeast-2", (try eng.get("cfg:region")).?.getValue());
        try std.testing.expectEqualStrings("nvme", (try eng.get("cfg:tier")).?.getValue());
        try std.testing.expect((try eng.get("cfg:replicas")) == null);
    }
}

test "BerylEngine input validation does not pollute WAL or active transaction" {
    var eng = try BerylEngine.init(std.testing.allocator);
    defer eng.deinit();

    const oversized_key: [btree.MAX_KEY_LEN + 1]u8 = @splat('k');
    const oversized_val: [btree.MAX_VAL_LEN + 1]u8 = @splat('v');

    try std.testing.expectError(error.KeyValueTooLarge, eng.put(&oversized_key, "ok"));
    try std.testing.expect(!eng.tx_in_progress);
    try std.testing.expectEqual(@as(usize, 0), eng.getWalBytes().len);

    try std.testing.expectError(error.KeyValueTooLarge, eng.put("ok", &oversized_val));
    try std.testing.expect(!eng.tx_in_progress);
    try std.testing.expectEqual(@as(usize, 0), eng.getWalBytes().len);

    try std.testing.expectError(error.KeyValueTooLarge, eng.delete(&oversized_key));
    try std.testing.expect(!eng.tx_in_progress);
    try std.testing.expectEqual(@as(usize, 0), eng.getWalBytes().len);
}

test "BerylEngine in-place transaction pages never leak into committed snapshots" {
    const gpa = std.testing.allocator;
    var engine = try BerylEngine.init(gpa);
    defer engine.deinit();

    // Model of the live committed state plus a frozen copy per snapshot.
    var model = std.AutoHashMap(u16, u32).init(gpa);
    defer model.deinit();
    var frozen: std.ArrayList(struct { root: btree.PageId, state: std.AutoHashMap(u16, u32) }) = .empty;
    defer {
        for (frozen.items) |*f| f.state.deinit();
        frozen.deinit(gpa);
    }

    var prng = std.Random.DefaultPrng.init(0x5EED_2026_1222);
    const rng = prng.random();
    var kbuf: [16]u8 = undefined;
    var vbuf: [32]u8 = undefined;

    for (0..60) |tx| {
        var working = try model.clone();
        defer working.deinit();

        _ = try engine.beginTransaction();
        const ops = 1 + rng.uintLessThan(usize, 80);
        for (0..ops) |_| {
            const k: u16 = rng.uintLessThan(u16, 300);
            const key = std.fmt.bufPrint(&kbuf, "k{d:0>5}", .{k}) catch unreachable;
            if (rng.uintLessThan(u8, 100) < 65) {
                const v: u32 = rng.int(u32);
                const val = std.fmt.bufPrint(&vbuf, "v{d}", .{v}) catch unreachable;
                try engine.put(key, val);
                try working.put(k, v);
            } else {
                const deleted = try engine.delete(key);
                try std.testing.expectEqual(working.remove(k), deleted);
            }
        }
        // The in-flight tree must stay structurally valid while pages are reused.
        _ = try engine.tree.verify(engine.tree.root_id);

        if (tx % 5 == 4) {
            engine.rollback();
        } else {
            const root = try engine.commit();
            model.deinit();
            model = try working.clone();
            try frozen.append(gpa, .{ .root = root, .state = try working.clone() });
        }

        // Every earlier snapshot must still read back exactly as frozen.
        for (frozen.items) |f| {
            const st = try engine.tree.verify(f.root);
            try std.testing.expectEqual(@as(usize, f.state.count()), st.key_count);
            var it = f.state.iterator();
            while (it.next()) |e| {
                const key = std.fmt.bufPrint(&kbuf, "k{d:0>5}", .{e.key_ptr.*}) catch unreachable;
                const want = std.fmt.bufPrint(&vbuf, "v{d}", .{e.value_ptr.*}) catch unreachable;
                const got = (try engine.getAtSnapshot(f.root, key)).?;
                try std.testing.expectEqualStrings(want, got.getValue());
            }
        }
    }

    // Recovery replays the same history and lands on the same live state.
    var recovered = try BerylEngine.recoverFromWal(gpa, engine.getWalBytes());
    defer recovered.deinit();
    try std.testing.expectEqual(try engine.count(), try recovered.count());
    var it = model.iterator();
    while (it.next()) |e| {
        const key = std.fmt.bufPrint(&kbuf, "k{d:0>5}", .{e.key_ptr.*}) catch unreachable;
        const want = std.fmt.bufPrint(&vbuf, "v{d}", .{e.value_ptr.*}) catch unreachable;
        try std.testing.expectEqualStrings(want, (try recovered.get(key)).?.getValue());
    }
}

test "BerylEngine bulk transaction reuses its own pages instead of copying per write" {
    var engine = try BerylEngine.init(std.testing.allocator);
    defer engine.deinit();

    var kbuf: [32]u8 = undefined;
    _ = try engine.beginTransaction();
    for (0..2000) |i| {
        const k = std.fmt.bufPrint(&kbuf, "key_{d:0>6}", .{i}) catch unreachable;
        try engine.put(k, "value");
    }
    _ = try engine.commit();

    const st = try engine.stats();
    // Pure copy-on-write would allocate a full root-to-leaf path per put
    // (over 6000 pages here); in-place reuse only leaves split remnants.
    try std.testing.expect(st.tree.total_allocated_pages <= 2 * st.tree.reachable_pages + 1);
    _ = try engine.verify();
}

test "openFile refuses files it would destroy and reports a dropped tail" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "my notes\n" });
    try std.testing.expectError(error.NotABerylLog, BerylEngine.openFile(gpa, io, tmp.dir, "notes.txt"));

    var eng = try BerylEngine.init(gpa);
    defer eng.deinit();
    var last_start: usize = 0;
    for ([_][]const u8{ "a", "b", "c" }) |k| {
        last_start = eng.getWalBytes().len;
        try eng.put(k, "value");
        _ = try eng.commit();
    }
    const good = eng.getWalBytes();
    const bad = try gpa.dupe(u8, good);
    defer gpa.free(bad);

    // One changed byte anywhere before the last record must not cost the
    // commits behind it.
    for (0..last_start) |i| {
        bad[i] ^= 0x10;
        defer bad[i] ^= 0x10;
        try tmp.dir.writeFile(io, .{ .sub_path = "bad.wal", .data = bad });
        const want: anyerror = if (i < 4) error.NotABerylLog else error.DamagedLog;
        try std.testing.expectError(want, BerylEngine.openFile(gpa, io, tmp.dir, "bad.wal"));
    }

    // Every truncation opens and keeps the commits that are complete.
    for (1..good.len) |cut| {
        try tmp.dir.writeFile(io, .{ .sub_path = "cut.wal", .data = good[0..cut] });
        var e = try BerylEngine.openFile(gpa, io, tmp.dir, "cut.wal");
        defer e.deinit();
        try std.testing.expectEqual(cut, e.getWalBytes().len + e.dropped_tail_bytes);
        try std.testing.expectEqual(cut * 3 / good.len, try e.count());
    }
}

test "saveFile keeps permissions and symbolic links" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var eng = try BerylEngine.init(gpa);
    defer eng.deinit();
    try eng.put("k", "v");
    _ = try eng.commit();
    try eng.saveFile(io, tmp.dir, "real.wal");
    try tmp.dir.setFilePermissions(io, "real.wal", .fromMode(0o600), .{});
    try tmp.dir.symLink(io, "real.wal", "link.wal", .{});

    try eng.put("k2", "v");
    _ = try eng.commit();
    try eng.saveFile(io, tmp.dir, "link.wal");

    try std.testing.expectEqual(.sym_link, (try tmp.dir.statFile(io, "link.wal", .{ .follow_symlinks = false })).kind);
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try tmp.dir.statFile(io, "real.wal", .{})).permissions.toMode() & 0o777)));
    var again = try BerylEngine.openFile(gpa, io, tmp.dir, "real.wal");
    defer again.deinit();
    try std.testing.expectEqual(@as(usize, 2), try again.count());
}

test "saving through a link to a file that does not exist yet creates that file" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "links", .default_dir);
    try tmp.dir.symLink(io, "links/second.wal", "first.wal", .{});
    try tmp.dir.symLink(io, "../data/real.wal", "links/second.wal", .{});

    var eng = try BerylEngine.openFile(gpa, io, tmp.dir, "first.wal");
    defer eng.deinit();
    try eng.put("k", "v");
    _ = try eng.commit();
    var lock = try WriteLock.acquire(gpa, io, tmp.dir, "first.wal");
    defer lock.release(io);
    try eng.saveFile(io, tmp.dir, "first.wal");

    for ([_][]const u8{ "first.wal", "links/second.wal" }) |link| {
        try std.testing.expectEqual(.sym_link, (try tmp.dir.statFile(io, link, .{ .follow_symlinks = false })).kind);
    }
    try std.testing.expectEqual(.file, (try tmp.dir.statFile(io, "data/real.wal.lock", .{})).kind);
    var again = try BerylEngine.openFile(gpa, io, tmp.dir, "data/real.wal");
    defer again.deinit();
    try std.testing.expectEqual(@as(usize, 1), try again.count());

    try tmp.dir.symLink(io, "b.wal", "a.wal", .{});
    try tmp.dir.symLink(io, "a.wal", "b.wal", .{});
    try std.testing.expectError(error.SymLinkLoop, eng.saveFile(io, tmp.dir, "a.wal"));
    try std.testing.expectEqual(.sym_link, (try tmp.dir.statFile(io, "a.wal", .{ .follow_symlinks = false })).kind);
}

test "the largest transaction id is an error, not an overflow" {
    const gpa = std.testing.allocator;
    var w = wal.WalWriter.init(gpa);
    defer w.deinit();
    try w.appendRecord(.{ .commit = .{ .tx_id = std.math.maxInt(u64) - 1, .root_page_id = 1, .generation = 1 } });
    var eng = try BerylEngine.recoverFromWal(gpa, w.writtenBytes());
    defer eng.deinit();
    try std.testing.expectError(error.TransactionIdExhausted, eng.put("k", "v"));
    try std.testing.expectError(error.TransactionIdExhausted, eng.compact());

    w.reset();
    try w.appendRecord(.{ .abort = .{ .tx_id = std.math.maxInt(u64) } });
    try std.testing.expectError(error.TransactionIdExhausted, BerylEngine.recoverFromWal(gpa, w.writtenBytes()));
}

fn exerciseAllocations(gpa: std.mem.Allocator) !void {
    var eng = try BerylEngine.init(gpa);
    defer eng.deinit();
    var kbuf: [8]u8 = undefined;
    for (0..40) |i| {
        const key = std.fmt.bufPrint(&kbuf, "k{d}", .{i % 30}) catch unreachable;
        const before = try eng.count();
        eng.put(key, "value") catch |err| {
            // A failed write must leave the engine usable and unchanged.
            try std.testing.expectEqual(before, try eng.count());
            _ = try eng.verify();
            return err;
        };
        if (i % 7 == 6) _ = try eng.commit();
    }
    _ = try eng.commit();
    _ = try eng.delete("k3");
    eng.rollback();
    const root = eng.committed_root;
    var remapped: [1]btree.PageId = undefined;
    _ = try eng.compactWithPinnedSnapshots(&.{root}, &remapped);
    var recovered = try BerylEngine.recoverFromWal(gpa, eng.getWalBytes());
    defer recovered.deinit();
    try std.testing.expectEqual(@as(usize, 30), try recovered.count());
}

test "every allocation failure is reported without leaks or damage" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseAllocations, .{});
}
