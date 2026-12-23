const std = @import("std");
const builtin = @import("builtin");
pub const wal = @import("wal.zig");
pub const btree = @import("btree.zig");
pub const engine = @import("engine.zig");
pub const crc32 = @import("crc32.zig");

const VERSION = "0.4.0";
const DEFAULT_DB_PATH = "beryl.wal";

/// Writes `"name":"..."`. Valid UTF-8 is kept; any other string is written
/// with one `\u00XX` per byte and repeated in hexadecimal as `name_hex`, so
/// binary keys and values can be told apart from text.
fn writeJsonField(w: *std.Io.Writer, comptime name: []const u8, s: []const u8) !void {
    const is_text = std.unicode.utf8ValidateSlice(s);
    try w.writeAll("\"" ++ name ++ "\":\"");
    for (s) |ch| {
        switch (ch) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (ch < 0x20 or ch == 0x7f or (ch >= 0x80 and !is_text)) {
                    try w.print("\\u{x:0>4}", .{@as(u16, ch)});
                } else {
                    try w.writeByte(ch);
                }
            },
        }
    }
    try w.writeByte('"');
    if (!is_text) try w.print(",\"" ++ name ++ "_hex\":\"{x}\"", .{s});
}

const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,

    /// Prints a message for the user and returns the error that ends the
    /// command with exit code 2.
    fn fail(self: Context, comptime fmt: []const u8, args: anytype) anyerror {
        try self.err_out.print("Error: " ++ fmt ++ "\n", args);
        return error.Reported;
    }
};

pub fn main(init: std.process.Init) u8 {
    var out_buf: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    var err_buf: [2048]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
    const err_out = &stderr_writer.interface;
    defer err_out.flush() catch {};

    const ctx = Context{
        .allocator = init.gpa,
        .io = init.io,
        .out = &stdout_writer.interface,
        .err_out = err_out,
    };
    const code = run(ctx, init) catch |err| {
        if (err != error.Reported) err_out.print("Error: {t}\n", .{err}) catch {};
        ctx.out.flush() catch {};
        return 2;
    };
    ctx.out.flush() catch {
        err_out.writeAll("Error: cannot write to standard output\n") catch {};
        return 2;
    };
    return code;
}

fn run(ctx: Context, init: std.process.Init) !u8 {
    var args_list: std.ArrayList([]const u8) = .empty;
    var arg_it = init.minimal.args.iterate();
    _ = arg_it.next(); // skip executable name
    while (arg_it.next()) |arg| {
        try args_list.append(init.arena.allocator(), arg);
    }

    if (args_list.items.len == 0) {
        try printUsage(ctx.out);
        return 0;
    }

    const cmd = args_list.items[0];
    const rest = args_list.items[1..];
    const eql = std.mem.eql;

    if (eql(u8, cmd, "--help") or eql(u8, cmd, "-h") or eql(u8, cmd, "help")) {
        try printUsage(ctx.out);
        return 0;
    }
    if (eql(u8, cmd, "--version") or eql(u8, cmd, "-v")) {
        try ctx.out.print("Beryl v{s} (Crash-Consistent CoW B-Tree & WAL Engine)\n", .{VERSION});
        return 0;
    }
    if (eql(u8, cmd, "bench")) return cmdBench(ctx, try parseArguments(ctx, rest, &.{.json}, 1));
    if (eql(u8, cmd, "put")) return cmdPut(ctx, try parseArguments(ctx, rest, &.{ .db, .json }, 2));
    if (eql(u8, cmd, "get")) return cmdGet(ctx, try parseArguments(ctx, rest, &.{ .db, .json }, 1));
    if (eql(u8, cmd, "delete") or eql(u8, cmd, "del")) {
        return cmdDelete(ctx, try parseArguments(ctx, rest, &.{ .db, .json }, 1));
    }
    if (eql(u8, cmd, "scan")) {
        return cmdScan(ctx, try parseArguments(ctx, rest, std.enums.values(Flag), 0));
    }
    if (eql(u8, cmd, "stats")) return cmdStats(ctx, try parseArguments(ctx, rest, &.{ .db, .json }, 0));
    if (eql(u8, cmd, "verify")) return cmdVerify(ctx, try parseArguments(ctx, rest, &.{ .db, .json }, 0));
    if (eql(u8, cmd, "compact")) return cmdCompact(ctx, try parseArguments(ctx, rest, &.{ .db, .json }, 0));

    try printUsage(ctx.err_out);
    return ctx.fail("unknown command '{s}'", .{cmd});
}

const Flag = enum {
    db,
    json,
    prefix,
    start,
    end,
    @"inclusive-end",
    limit,
};

const Arguments = struct {
    db: []const u8 = DEFAULT_DB_PATH,
    json: bool = false,
    prefix: ?[]const u8 = null,
    start: ?[]const u8 = null,
    end: ?[]const u8 = null,
    inclusive_end: bool = false,
    limit: ?usize = null,
    positional: [2][]const u8 = undefined,
    positional_count: usize = 0,

    fn at(self: *const Arguments, i: usize) ?[]const u8 {
        return if (i < self.positional_count) self.positional[i] else null;
    }
};

fn parseArguments(ctx: Context, args: []const []const u8, allowed: []const Flag, max_positional: usize) !Arguments {
    var parsed: Arguments = .{};
    var options_ended = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!options_ended and std.mem.eql(u8, arg, "--")) {
            options_ended = true;
            continue;
        }
        if (!options_ended and std.mem.startsWith(u8, arg, "--")) {
            const flag = std.meta.stringToEnum(Flag, arg[2..]) orelse
                return ctx.fail("unknown option '{s}' (put `--` before keys and values that start with `--`)", .{arg});
            if (std.mem.indexOfScalar(Flag, allowed, flag) == null) {
                return ctx.fail("this command has no option '{s}'", .{arg});
            }
            switch (flag) {
                .json => {
                    parsed.json = true;
                    continue;
                },
                .@"inclusive-end" => {
                    parsed.inclusive_end = true;
                    continue;
                },
                else => {},
            }
            i += 1;
            if (i >= args.len) return ctx.fail("{s} requires a value", .{arg});
            const value = args[i];
            switch (flag) {
                .db => parsed.db = value,
                .prefix => parsed.prefix = value,
                .start => parsed.start = value,
                .end => parsed.end = value,
                .limit => parsed.limit = std.fmt.parseInt(usize, value, 10) catch
                    return ctx.fail("invalid limit '{s}'", .{value}),
                .json, .@"inclusive-end" => unreachable,
            }
            continue;
        }
        if (parsed.positional_count >= max_positional) return ctx.fail("unexpected argument '{s}'", .{arg});
        parsed.positional[parsed.positional_count] = arg;
        parsed.positional_count += 1;
    }
    return parsed;
}

const Missing = enum { create, fail };

/// Rejects paths that cannot be a database before a lock file is made for them.
fn checkBeforeLock(ctx: Context, path: []const u8, missing: Missing) !void {
    if (path.len == 0) return ctx.fail("--db requires a path", .{});
    var start: [4]u8 = undefined;
    const got = std.Io.Dir.cwd().readFile(ctx.io, path, &start) catch |err| switch (err) {
        error.FileNotFound => return if (missing == .create) {} else ctx.fail("no database at '{s}'", .{path}),
        else => return ctx.fail("cannot open '{s}': {t}", .{ path, err }),
    };
    if (!wal.beginsLikeWal(got)) {
        return ctx.fail("'{s}' is not a Beryl database; it was left unchanged", .{path});
    }
}

/// Opens the database for a command. Only `put` may start a new one; for all
/// others a missing file is an error, so a mistyped path is not reported as an
/// empty database.
fn openDatabase(ctx: Context, path: []const u8, missing: Missing) !engine.BerylEngine {
    const cwd = std.Io.Dir.cwd();
    if (missing == .fail) {
        cwd.access(ctx.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return ctx.fail("no database at '{s}'", .{path}),
            else => return ctx.fail("cannot open '{s}': {t}", .{ path, err }),
        };
    }
    const eng = engine.BerylEngine.openFile(ctx.allocator, ctx.io, cwd, path) catch |err| switch (err) {
        error.NotABerylLog => return ctx.fail("'{s}' is not a Beryl database; it was left unchanged", .{path}),
        error.DamagedLog => return ctx.fail(
            "'{s}' is damaged and has valid records behind the damage; it was left unchanged (`beryl verify` shows how many bytes before it are valid)",
            .{path},
        ),
        else => return ctx.fail("cannot open '{s}': {t}", .{ path, err }),
    };
    if (eng.dropped_tail_bytes > 0) {
        try ctx.err_out.print("Warning: ignored {d} bytes of an incomplete or damaged last record in '{s}'\n", .{ eng.dropped_tail_bytes, path });
    }
    return eng;
}

fn lockDatabase(ctx: Context, path: []const u8) !engine.WriteLock {
    return engine.WriteLock.acquire(ctx.allocator, ctx.io, std.Io.Dir.cwd(), path) catch |err|
        ctx.fail("cannot lock '{s}': {t}", .{ path, err });
}

fn saveDatabase(ctx: Context, eng: *const engine.BerylEngine, path: []const u8) !void {
    eng.saveFile(ctx.io, std.Io.Dir.cwd(), path) catch |err|
        return ctx.fail("cannot write '{s}': {t}", .{ path, err });
}

fn checkSizes(ctx: Context, key: []const u8, value: []const u8) !void {
    if (key.len > btree.MAX_KEY_LEN) {
        return ctx.fail("the key has {d} bytes; at most {d} are possible", .{ key.len, btree.MAX_KEY_LEN });
    }
    if (value.len > btree.MAX_VAL_LEN) {
        return ctx.fail("the value has {d} bytes; at most {d} are possible", .{ value.len, btree.MAX_VAL_LEN });
    }
}

fn printUsage(w: *std.Io.Writer) !void {
    try w.writeAll(
        \\Beryl: Crash-Consistent Append-Only B-Tree & WAL Engine
        \\Usage: beryl <command> [options]
        \\
        \\Commands:
        \\  bench [count] [--json]
        \\      Run CoW B-Tree put/get/scan/delete/recovery benchmark
        \\  put [--db <path>] [--json] <key> <val>
        \\      Store key-value pair, commit transaction, and persist WAL
        \\  get [--db <path>] [--json] <key>
        \\      Retrieve committed value for key
        \\  delete [--db <path>] [--json] <key>
        \\      Delete key, commit transaction, and persist WAL
        \\  scan [--db <path>] [--prefix <p>] [--start <k>] [--end <k>] [--inclusive-end] [--limit <n>] [--json]
        \\      Scan ordered key-value pairs by range or prefix
        \\  stats [--db <path>] [--json]
        \\      Show B-Tree geometry, fill factor, page utilization, and WAL metrics
        \\  verify [--db <path>] [--json]
        \\      Validate WAL CRC32 framing and B-Tree structural/checksum invariants
        \\  compact [--db <path>] [--json]
        \\      Reclaim unreachable CoW pages, compact WAL, and persist atomically
        \\  --version, -v
        \\      Print engine version
        \\  --help, -h
        \\      Print this help message
        \\
        \\Default WAL file path: beryl.wal (override with --db <path>)
        \\`--` ends the options, for keys and values that start with `--`.
        \\Exit codes: 0 success, 1 key not found or verification failed, 2 error
        \\
    );
}

fn cmdPut(ctx: Context, args: Arguments) !u8 {
    const out = ctx.out;
    const k = args.at(0) orelse return ctx.fail("missing key", .{});
    const v = args.at(1) orelse return ctx.fail("missing value", .{});
    try checkSizes(ctx, k, v);
    try checkBeforeLock(ctx, args.db, .create);

    var lock = try lockDatabase(ctx, args.db);
    defer lock.release(ctx.io);
    var eng = try openDatabase(ctx, args.db, .create);
    defer eng.deinit();

    try eng.put(k, v);
    const root = try eng.commit();
    try saveDatabase(ctx, &eng, args.db);

    if (args.json) {
        try out.writeAll("{\"ok\":true,\"op\":\"put\",");
        try writeJsonField(out, "key", k);
        try out.writeByte(',');
        try writeJsonField(out, "value", v);
        try out.print(",\"root_page_id\":{d},\"wal_bytes\":{d}}}\n", .{ root, eng.getWalBytes().len });
    } else {
        try out.print("Committed key '{s}' = '{s}' at root page {d}\n", .{ k, v, root });
    }
    return 0;
}

fn cmdGet(ctx: Context, args: Arguments) !u8 {
    const out = ctx.out;
    const k = args.at(0) orelse return ctx.fail("missing key", .{});
    var eng = try openDatabase(ctx, args.db, .fail);
    defer eng.deinit();

    if (try eng.get(k)) |kv| {
        if (args.json) {
            try out.writeAll("{\"found\":true,");
            try writeJsonField(out, "key", kv.getKey());
            try out.writeByte(',');
            try writeJsonField(out, "value", kv.getValue());
            try out.writeAll("}\n");
        } else {
            try out.print("{s}\n", .{kv.getValue()});
        }
        return 0;
    }
    if (args.json) {
        try out.writeAll("{\"found\":false,");
        try writeJsonField(out, "key", k);
        try out.writeAll("}\n");
    } else {
        // Not on standard output, where it would look like a value.
        try ctx.err_out.print("Key '{s}' not found\n", .{k});
    }
    return 1;
}

fn cmdDelete(ctx: Context, args: Arguments) !u8 {
    const out = ctx.out;
    const k = args.at(0) orelse return ctx.fail("missing key", .{});
    try checkSizes(ctx, k, "");

    try checkBeforeLock(ctx, args.db, .fail);
    var lock = try lockDatabase(ctx, args.db);
    defer lock.release(ctx.io);
    var eng = try openDatabase(ctx, args.db, .fail);
    defer eng.deinit();

    const deleted = try eng.delete(k);
    var root = eng.committed_root;
    if (deleted) {
        root = try eng.commit();
        try saveDatabase(ctx, &eng, args.db);
    }

    if (args.json) {
        try out.print("{{\"ok\":true,\"op\":\"delete\",\"deleted\":{s},", .{if (deleted) "true" else "false"});
        try writeJsonField(out, "key", k);
        try out.print(",\"root_page_id\":{d}}}\n", .{root});
    } else if (deleted) {
        try out.print("Deleted key '{s}' at root page {d}\n", .{ k, root });
    } else {
        try ctx.err_out.print("Key '{s}' not found\n", .{k});
    }
    return if (deleted) 0 else 1;
}

fn cmdScan(ctx: Context, args: Arguments) !u8 {
    const out = ctx.out;
    if (args.prefix != null and (args.start != null or args.end != null or args.inclusive_end)) {
        return ctx.fail("--prefix cannot be combined with --start, --end or --inclusive-end", .{});
    }
    var eng = try openDatabase(ctx, args.db, .fail);
    defer eng.deinit();

    const items = if (args.prefix) |p|
        try eng.scanPrefix(ctx.allocator, p, args.limit)
    else
        try eng.scanRange(ctx.allocator, .{
            .start_key = args.start,
            .end_key = args.end,
            .inclusive_end = args.inclusive_end,
            .limit = args.limit,
        });
    defer ctx.allocator.free(items);

    if (args.json) {
        try out.print("{{\"count\":{d},\"entries\":[", .{items.len});
        for (items, 0..) |*kv, idx| {
            if (idx > 0) try out.writeByte(',');
            try out.writeByte('{');
            try writeJsonField(out, "key", kv.getKey());
            try out.writeByte(',');
            try writeJsonField(out, "value", kv.getValue());
            try out.writeByte('}');
        }
        try out.writeAll("]}\n");
    } else {
        for (items) |*kv| {
            try out.print("{s}\t{s}\n", .{ kv.getKey(), kv.getValue() });
        }
    }
    return 0;
}

fn cmdStats(ctx: Context, args: Arguments) !u8 {
    const out = ctx.out;
    const db_path = args.db;
    const json_mode = args.json;
    var eng = try openDatabase(ctx, db_path, .fail);
    defer eng.deinit();

    const st = try eng.stats();
    if (json_mode) {
        try out.print(
            \\{{
        , .{});
        try writeJsonField(out, "db", db_path);
        try out.print(
            \\,"root_page_id":{d},"generation":{d},"height":{d},"key_count":{d},"leaf_pages":{d},"internal_pages":{d},"reachable_pages":{d},"total_allocated_pages":{d},"dead_pages":{d},"avg_fill_factor":{d:.4},"wal_bytes":{d},"wal_records":{d},"wal_clean":{s},"snapshots":{d}}}
            \\
        , .{
            st.committed_root,
            st.tree.generation,
            st.tree.height,
            st.tree.key_count,
            st.tree.leaf_pages,
            st.tree.internal_pages,
            st.tree.reachable_pages,
            st.tree.total_allocated_pages,
            st.tree.dead_pages,
            st.tree.avg_fill_factor,
            st.wal.total_bytes,
            st.wal.total_records,
            if (st.wal.clean) "true" else "false",
            st.snapshot_count,
        });
    } else {
        try out.print(
            \\Database:            {s}
            \\Committed Root Page: {d} (generation {d})
            \\B-Tree Height:       {d}
            \\Live Keys:           {d}
            \\Pages (Leaf/Int):    {d} / {d} ({d} reachable, {d} allocated, {d} dead)
            \\Avg Fill Factor:     {d:.1}%
            \\WAL Size / Records:  {d} bytes / {d} records (clean={s})
            \\Snapshots:           {d}
            \\
        , .{
            db_path,
            st.committed_root,
            st.tree.generation,
            st.tree.height,
            st.tree.key_count,
            st.tree.leaf_pages,
            st.tree.internal_pages,
            st.tree.reachable_pages,
            st.tree.total_allocated_pages,
            st.tree.dead_pages,
            st.tree.avg_fill_factor * 100.0,
            st.wal.total_bytes,
            st.wal.total_records,
            if (st.wal.clean) "true" else "false",
            st.snapshot_count,
        });
    }
    return 0;
}

fn cmdVerify(ctx: Context, args: Arguments) !u8 {
    const out = ctx.out;
    const raw_wal = std.Io.Dir.cwd().readFileAlloc(ctx.io, args.db, ctx.allocator, .unlimited) catch |err|
        return ctx.fail("cannot read '{s}': {t}", .{ args.db, err });
    defer ctx.allocator.free(raw_wal);

    const raw_insp = wal.inspectWal(raw_wal);

    var eng = engine.BerylEngine.recoverFromWal(ctx.allocator, raw_wal) catch |err|
        return ctx.fail("cannot replay '{s}': {t}", .{ args.db, err });
    defer eng.deinit();

    const tree_stats = try eng.tree.verify(eng.committed_root);

    if (args.json) {
        try out.print(
            \\{{"ok":{s},"wal_clean":{s},"wal_bytes":{d},"wal_valid_bytes":{d},"wal_trailing_corrupt_bytes":{d},"wal_records":{d},"tree_height":{d},"key_count":{d},"reachable_pages":{d}
        , .{
            if (raw_insp.clean) "true" else "false",
            if (raw_insp.clean) "true" else "false",
            raw_insp.total_bytes,
            raw_insp.valid_bytes,
            raw_insp.trailing_corrupt_bytes,
            raw_insp.total_records,
            tree_stats.height,
            tree_stats.key_count,
            tree_stats.reachable_pages,
        });
        if (raw_insp.first_error) |e| {
            try out.writeByte(',');
            try writeJsonField(out, "wal_error", e);
        }
        try out.writeAll("}\n");
    } else {
        try out.print(
            \\WAL Integrity:    {s} ({d}/{d} bytes valid, {d} records)
            \\B-Tree Integrity: OK (height={d}, keys={d}, reachable_pages={d})
            \\
        , .{
            if (raw_insp.clean) "OK" else (raw_insp.first_error orelse "CORRUPT"),
            raw_insp.valid_bytes,
            raw_insp.total_bytes,
            raw_insp.total_records,
            tree_stats.height,
            tree_stats.key_count,
            tree_stats.reachable_pages,
        });
    }
    return if (raw_insp.clean) 0 else 1;
}

fn cmdCompact(ctx: Context, args: Arguments) !u8 {
    const out = ctx.out;
    const db_path = args.db;
    const json_mode = args.json;
    try checkBeforeLock(ctx, db_path, .fail);
    var lock = try lockDatabase(ctx, db_path);
    defer lock.release(ctx.io);
    var eng = try openDatabase(ctx, db_path, .fail);
    defer eng.deinit();

    const rep = try eng.compact();
    try saveDatabase(ctx, &eng, db_path);

    if (json_mode) {
        try out.print(
            \\{{"ok":true,"live_keys":{d},"pages_before":{d},"pages_after":{d},"pages_reclaimed":{d},"wal_bytes_before":{d},"wal_bytes_after":{d},"new_root_page_id":{d}}}
            \\
        , .{
            rep.live_keys,
            rep.pages_before,
            rep.pages_after,
            rep.pages_reclaimed,
            rep.wal_bytes_before,
            rep.wal_bytes_after,
            rep.new_root_page_id,
        });
    } else {
        try out.print(
            \\Compacted {s}: {d} live keys, pages {d} -> {d} (reclaimed {d}), WAL {d} -> {d} bytes
            \\
        , .{
            db_path,
            rep.live_keys,
            rep.pages_before,
            rep.pages_after,
            rep.pages_reclaimed,
            rep.wal_bytes_before,
            rep.wal_bytes_after,
        });
    }
    return 0;
}

fn cmdBench(ctx: Context, args: Arguments) !u8 {
    const allocator = ctx.allocator;
    const io = ctx.io;
    const out = ctx.out;
    const json_mode = args.json;
    const count: usize = if (args.at(0)) |arg|
        std.fmt.parseInt(usize, arg, 10) catch return ctx.fail("invalid benchmark count '{s}'", .{arg})
    else
        1000;

    var eng = try engine.BerylEngine.init(allocator);
    defer eng.deinit();

    var kbuf: [32]u8 = undefined;
    var vbuf: [64]u8 = undefined;

    // 1. Batched Put benchmark
    const t_put_0 = std.Io.Clock.Timestamp.now(io, .awake);
    _ = try eng.beginTransaction();
    for (0..count) |i| {
        const k = std.fmt.bufPrint(&kbuf, "bench_key_{d:0>6}", .{i}) catch unreachable;
        const v = std.fmt.bufPrint(&vbuf, "val_payload_{d:0>12}", .{i}) catch unreachable;
        try eng.put(k, v);
        if ((i + 1) % 100 == 0) {
            _ = try eng.commit();
            _ = try eng.beginTransaction();
        }
    }
    _ = try eng.commit();
    const t_put_1 = std.Io.Clock.Timestamp.now(io, .awake);

    // 2. Point Get benchmark
    const t_get_0 = std.Io.Clock.Timestamp.now(io, .awake);
    var hits: usize = 0;
    for (0..count) |i| {
        const k = std.fmt.bufPrint(&kbuf, "bench_key_{d:0>6}", .{i}) catch unreachable;
        if (try eng.get(k)) |_| hits += 1;
    }
    const t_get_1 = std.Io.Clock.Timestamp.now(io, .awake);

    // 3. Full ordered range scan benchmark
    const t_scan_0 = std.Io.Clock.Timestamp.now(io, .awake);
    const scanned = try eng.scanPrefix(allocator, "bench_key_", null);
    defer allocator.free(scanned);
    const t_scan_1 = std.Io.Clock.Timestamp.now(io, .awake);

    // 4. WAL Crash Recovery benchmark
    const wal_snapshot = eng.getWalBytes();
    const t_rec_0 = std.Io.Clock.Timestamp.now(io, .awake);
    var recovered = try engine.BerylEngine.recoverFromWal(allocator, wal_snapshot);
    defer recovered.deinit();
    const t_rec_1 = std.Io.Clock.Timestamp.now(io, .awake);

    // 5. Delete half + Compact benchmark
    const del_count = count / 2;
    const t_del_0 = std.Io.Clock.Timestamp.now(io, .awake);
    _ = try eng.beginTransaction();
    for (0..del_count) |i| {
        const k = std.fmt.bufPrint(&kbuf, "bench_key_{d:0>6}", .{i}) catch unreachable;
        _ = try eng.delete(k);
        if ((i + 1) % 100 == 0) {
            _ = try eng.commit();
            _ = try eng.beginTransaction();
        }
    }
    _ = try eng.commit();
    const t_del_1 = std.Io.Clock.Timestamp.now(io, .awake);

    const comp = try eng.compact();
    const st = try eng.verify();

    const put_ms = durationMs(t_put_0, t_put_1);
    const get_ms = durationMs(t_get_0, t_get_1);
    const scan_ms = durationMs(t_scan_0, t_scan_1);
    const rec_ms = durationMs(t_rec_0, t_rec_1);
    const del_ms = durationMs(t_del_0, t_del_1);

    const put_ops = opsPerSec(count, put_ms);
    const get_ops = opsPerSec(hits, get_ms);
    const del_ops = opsPerSec(del_count, del_ms);

    if (json_mode) {
        try out.print(
            \\{{"records":{d},"put_ms":{d:.3},"put_ops_sec":{d:.0},"get_ms":{d:.3},"get_ops_sec":{d:.0},"scan_count":{d},"scan_ms":{d:.3},"recover_ms":{d:.3},"delete_count":{d},"delete_ms":{d:.3},"delete_ops_sec":{d:.0},"compaction":{{"pages_before":{d},"pages_after":{d},"pages_reclaimed":{d},"wal_bytes_before":{d},"wal_bytes_after":{d}}},"verified":{s}}}
            \\
        , .{
            count,
            put_ms,
            put_ops,
            get_ms,
            get_ops,
            scanned.len,
            scan_ms,
            rec_ms,
            del_count,
            del_ms,
            del_ops,
            comp.pages_before,
            comp.pages_after,
            comp.pages_reclaimed,
            comp.wal_bytes_before,
            comp.wal_bytes_after,
            if (st.ok) "true" else "false",
        });
    } else {
        try out.print(
            \\Beryl CoW B-Tree & WAL Benchmark ({d} records)
            \\  Put:      {d:.2} ms ({d:.0} ops/sec)
            \\  Get:      {d:.2} ms ({d:.0} ops/sec, hits={d})
            \\  Scan:     {d:.2} ms ({d} entries)
            \\  Recover:  {d:.2} ms ({d} WAL bytes)
            \\  Delete:   {d:.2} ms ({d:.0} ops/sec, {d} keys)
            \\  Compact:  pages {d} -> {d} (reclaimed {d}), WAL {d} -> {d} bytes
            \\  Verify:   {s}
            \\
        , .{
            count,
            put_ms,
            put_ops,
            get_ms,
            get_ops,
            hits,
            scan_ms,
            scanned.len,
            rec_ms,
            wal_snapshot.len,
            del_ms,
            del_ops,
            del_count,
            comp.pages_before,
            comp.pages_after,
            comp.pages_reclaimed,
            comp.wal_bytes_before,
            comp.wal_bytes_after,
            if (st.ok) "OK" else "FAILED",
        });
    }
    return 0;
}

fn durationMs(t0: std.Io.Clock.Timestamp, t1: std.Io.Clock.Timestamp) f64 {
    const ns = t0.durationTo(t1).raw.nanoseconds;
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

fn opsPerSec(ops: usize, ms: f64) f64 {
    return if (ms > 0.0) @as(f64, @floatFromInt(ops)) / (ms / 1000.0) else 0.0;
}

fn cAbiAllocator() std.mem.Allocator {
    return if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;
}

fn cAbiIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// C callers may pass a null pointer for an empty key or value.
fn bytes(ptr: ?[*]const u8, len: usize) ?[]const u8 {
    if (len == 0) return "";
    return (ptr orelse return null)[0..len];
}

// C-ABI Exports for foreign language embedding
pub export fn beryl_create() ?*anyopaque {
    const allocator = cAbiAllocator();
    const eng_ptr = allocator.create(engine.BerylEngine) catch return null;
    eng_ptr.* = engine.BerylEngine.init(allocator) catch {
        allocator.destroy(eng_ptr);
        return null;
    };
    return @ptrCast(eng_ptr);
}

/// Opens the database file at `path`, or an empty database when there is no
/// such file. Returns null when it cannot be read, is not a Beryl file, or is
/// damaged before its last record.
pub export fn beryl_open(path_ptr: ?[*]const u8, path_len: usize) ?*anyopaque {
    const path = bytes(path_ptr, path_len) orelse return null;
    const allocator = cAbiAllocator();
    const eng_ptr = allocator.create(engine.BerylEngine) catch return null;
    eng_ptr.* = engine.BerylEngine.openFile(allocator, cAbiIo(), std.Io.Dir.cwd(), path) catch {
        allocator.destroy(eng_ptr);
        return null;
    };
    return @ptrCast(eng_ptr);
}

/// Writes all committed transactions to `path`, replacing the file atomically.
/// Refuses (-2) while a transaction is open.
pub export fn beryl_save(handle: ?*anyopaque, path_ptr: ?[*]const u8, path_len: usize) i32 {
    if (handle == null) return -1;
    const eng: *engine.BerylEngine = @ptrCast(@alignCast(handle.?));
    const path = bytes(path_ptr, path_len) orelse return -2;
    if (eng.tx_in_progress) return -2;
    eng.saveFile(cAbiIo(), std.Io.Dir.cwd(), path) catch return -2;
    return 0;
}

pub export fn beryl_destroy(handle: ?*anyopaque) void {
    if (handle == null) return;
    const eng_ptr: *engine.BerylEngine = @ptrCast(@alignCast(handle.?));
    const allocator = eng_ptr.allocator;
    eng_ptr.deinit();
    allocator.destroy(eng_ptr);
}

pub export fn beryl_begin(handle: ?*anyopaque) u64 {
    if (handle == null) return 0;
    const eng: *engine.BerylEngine = @ptrCast(@alignCast(handle.?));
    return eng.beginTransaction() catch 0;
}

pub export fn beryl_put(handle: ?*anyopaque, key_ptr: ?[*]const u8, key_len: usize, val_ptr: ?[*]const u8, val_len: usize) i32 {
    if (handle == null) return -1;
    const eng: *engine.BerylEngine = @ptrCast(@alignCast(handle.?));
    const k = bytes(key_ptr, key_len) orelse return -2;
    const v = bytes(val_ptr, val_len) orelse return -2;
    eng.put(k, v) catch return -2;
    return 0;
}

pub export fn beryl_get(
    handle: ?*anyopaque,
    key_ptr: ?[*]const u8,
    key_len: usize,
    out_buf: ?[*]u8,
    out_cap: usize,
    out_len: ?*usize,
) i32 {
    if (handle == null) return -1;
    const eng: *engine.BerylEngine = @ptrCast(@alignCast(handle.?));
    const k = bytes(key_ptr, key_len) orelse return -2;
    const maybe_kv = eng.get(k) catch return -2;
    return copyKvToCOut(maybe_kv, out_buf, out_cap, out_len);
}

pub export fn beryl_get_at(
    handle: ?*anyopaque,
    root_id: u32,
    key_ptr: ?[*]const u8,
    key_len: usize,
    out_buf: ?[*]u8,
    out_cap: usize,
    out_len: ?*usize,
) i32 {
    if (handle == null) return -1;
    const eng: *engine.BerylEngine = @ptrCast(@alignCast(handle.?));
    const k = bytes(key_ptr, key_len) orelse return -2;
    const maybe_kv = eng.getAtSnapshot(root_id, k) catch return -2;
    return copyKvToCOut(maybe_kv, out_buf, out_cap, out_len);
}

fn copyKvToCOut(maybe_kv: ?btree.KeyValue, out_buf: ?[*]u8, out_cap: usize, out_len: ?*usize) i32 {
    const kv = maybe_kv orelse {
        if (out_len) |ol| ol.* = 0;
        return 1;
    };
    const val = kv.getValue();
    if (out_len) |ol| ol.* = val.len;
    if (val.len > out_cap) return -3;
    if (val.len > 0) {
        const dst = out_buf orelse return -3;
        @memcpy(dst[0..val.len], val);
    }
    return 0;
}

pub export fn beryl_delete(handle: ?*anyopaque, key_ptr: ?[*]const u8, key_len: usize) i32 {
    if (handle == null) return -1;
    const eng: *engine.BerylEngine = @ptrCast(@alignCast(handle.?));
    const k = bytes(key_ptr, key_len) orelse return -2;
    const deleted = eng.delete(k) catch return -2;
    return if (deleted) 0 else 1;
}

pub export fn beryl_commit(handle: ?*anyopaque) u32 {
    if (handle == null) return 0;
    const eng: *engine.BerylEngine = @ptrCast(@alignCast(handle.?));
    return eng.commit() catch 0;
}

pub export fn beryl_rollback(handle: ?*anyopaque) void {
    if (handle == null) return;
    const eng: *engine.BerylEngine = @ptrCast(@alignCast(handle.?));
    eng.rollback();
}

pub export fn beryl_checkpoint(handle: ?*anyopaque) i32 {
    if (handle == null) return -1;
    const eng: *engine.BerylEngine = @ptrCast(@alignCast(handle.?));
    eng.checkpoint() catch return -2;
    return 0;
}

pub export fn beryl_compact(handle: ?*anyopaque) i32 {
    if (handle == null) return -1;
    const eng: *engine.BerylEngine = @ptrCast(@alignCast(handle.?));
    _ = eng.compact() catch return -2;
    return 0;
}

pub export fn beryl_verify(handle: ?*anyopaque) i32 {
    if (handle == null) return -1;
    const eng: *engine.BerylEngine = @ptrCast(@alignCast(handle.?));
    const rep = eng.verify() catch return -2;
    return if (rep.ok) 0 else -3;
}

pub export fn beryl_count(handle: ?*anyopaque) usize {
    if (handle == null) return 0;
    const eng: *engine.BerylEngine = @ptrCast(@alignCast(handle.?));
    return eng.count() catch 0;
}

test "C-ABI lifecycle, snapshot reads, deletes, verify, and compaction" {
    const h = beryl_create() orelse return error.OutOfMemory;
    defer beryl_destroy(h);

    try std.testing.expectEqual(@as(i32, 0), beryl_put(h, "alpha", 5, "first", 5));
    const snap1 = beryl_commit(h);
    try std.testing.expect(snap1 != 0);

    try std.testing.expectEqual(@as(u64, 2), beryl_begin(h));
    try std.testing.expectEqual(@as(i32, 0), beryl_put(h, "alpha", 5, "second", 6));
    try std.testing.expectEqual(@as(i32, 0), beryl_put(h, "beta", 4, "value_b", 7));
    const snap2 = beryl_commit(h);
    try std.testing.expect(snap2 != snap1);
    try std.testing.expectEqual(@as(usize, 2), beryl_count(h));

    // Read current value
    var buf: [64]u8 = undefined;
    var out_len: usize = 0;
    try std.testing.expectEqual(@as(i32, 0), beryl_get(h, "alpha", 5, &buf, buf.len, &out_len));
    try std.testing.expectEqualStrings("second", buf[0..out_len]);

    // Buffer too small returns -3 and sets required out_len
    try std.testing.expectEqual(@as(i32, -3), beryl_get(h, "alpha", 5, &buf, 2, &out_len));
    try std.testing.expectEqual(@as(usize, 6), out_len);

    // Historical snapshot read returns original value
    try std.testing.expectEqual(@as(i32, 0), beryl_get_at(h, snap1, "alpha", 5, &buf, buf.len, &out_len));
    try std.testing.expectEqualStrings("first", buf[0..out_len]);
    try std.testing.expectEqual(@as(i32, 1), beryl_get_at(h, snap1, "beta", 4, &buf, buf.len, &out_len));

    // Delete + rollback leaves key intact; delete + commit removes key
    try std.testing.expectEqual(@as(i32, 0), beryl_delete(h, "beta", 4));
    beryl_rollback(h);
    try std.testing.expectEqual(@as(usize, 2), beryl_count(h));

    try std.testing.expectEqual(@as(i32, 0), beryl_delete(h, "beta", 4));
    _ = beryl_commit(h);
    try std.testing.expectEqual(@as(usize, 1), beryl_count(h));
    try std.testing.expectEqual(@as(i32, 1), beryl_delete(h, "beta", 4));

    try std.testing.expectEqual(@as(i32, 0), beryl_checkpoint(h));
    try std.testing.expectEqual(@as(i32, 0), beryl_compact(h));
    try std.testing.expectEqual(@as(i32, 0), beryl_verify(h));
}

test "C-ABI accepts null for empty strings and persists through open and save" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/c.wal", .{path_buf[0..dir_len]});
    defer std.testing.allocator.free(path);

    const h = beryl_open(path.ptr, path.len) orelse return error.OpenFailed;
    try std.testing.expectEqual(@as(i32, 0), beryl_put(h, "k", 1, null, 0));
    try std.testing.expectEqual(@as(i32, -2), beryl_put(h, null, 3, "v", 1));
    try std.testing.expectEqual(@as(i32, -2), beryl_save(h, path.ptr, path.len));
    try std.testing.expect(beryl_commit(h) != 0);
    try std.testing.expectEqual(@as(i32, 0), beryl_save(h, path.ptr, path.len));
    beryl_destroy(h);

    const again = beryl_open(path.ptr, path.len) orelse return error.OpenFailed;
    defer beryl_destroy(again);
    try std.testing.expectEqual(@as(usize, 1), beryl_count(again));
    var len: usize = 9;
    try std.testing.expectEqual(@as(i32, 0), beryl_get(again, "k", 1, null, 0, &len));
    try std.testing.expectEqual(@as(usize, 0), len);
}

test "JSON output keeps UTF-8 and marks binary strings" {
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeJsonField(&w, "key", "\xc3\xa9\"\n");
    try std.testing.expectEqualStrings("\"key\":\"\xc3\xa9\\\"\\n\"", w.buffered());
    w = std.Io.Writer.fixed(&buf);
    try writeJsonField(&w, "key", "a\xff");
    try std.testing.expectEqualStrings("\"key\":\"a\\u00ff\",\"key_hex\":\"61ff\"", w.buffered());
}

test {
    _ = @import("wal.zig");
    _ = @import("btree.zig");
    _ = @import("engine.zig");
}
