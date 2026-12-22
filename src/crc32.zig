//! CRC-32 (IEEE 802.3, reflected polynomial 0xEDB88320) using slicing-by-8.
//!
//! Bit-for-bit identical to `std.hash.Crc32`, so page and WAL checksums are
//! unchanged, but consumes eight bytes per step instead of one. The standard
//! library's table-per-byte loop was the dominant cost of every page read and
//! write in the B-Tree.

const std = @import("std");

const POLY: u32 = 0xEDB88320;

const tables: [8][256]u32 = blk: {
    @setEvalBranchQuota(20000);
    var t: [8][256]u32 = undefined;
    for (0..256) |i| {
        var c: u32 = @intCast(i);
        for (0..8) |_| {
            c = if (c & 1 != 0) (c >> 1) ^ POLY else c >> 1;
        }
        t[0][i] = c;
    }
    for (1..8) |k| {
        for (0..256) |i| {
            const prev = t[k - 1][i];
            t[k][i] = (prev >> 8) ^ t[0][prev & 0xFF];
        }
    }
    break :blk t;
};

pub const Crc32 = struct {
    crc: u32 = 0xFFFFFFFF,

    pub fn init() Crc32 {
        return .{};
    }

    pub fn update(self: *Crc32, bytes: []const u8) void {
        var c = self.crc;
        var p = bytes;
        while (p.len >= 8) {
            const lo = c ^ std.mem.readInt(u32, p[0..4], .little);
            const hi = std.mem.readInt(u32, p[4..8], .little);
            c = tables[7][lo & 0xFF] ^
                tables[6][(lo >> 8) & 0xFF] ^
                tables[5][(lo >> 16) & 0xFF] ^
                tables[4][lo >> 24] ^
                tables[3][hi & 0xFF] ^
                tables[2][(hi >> 8) & 0xFF] ^
                tables[1][(hi >> 16) & 0xFF] ^
                tables[0][hi >> 24];
            p = p[8..];
        }
        for (p) |b| {
            c = tables[0][(c ^ b) & 0xFF] ^ (c >> 8);
        }
        self.crc = c;
    }

    pub fn final(self: Crc32) u32 {
        return ~self.crc;
    }

    pub fn hash(bytes: []const u8) u32 {
        var h = Crc32.init();
        h.update(bytes);
        return h.final();
    }
};

test "slicing-by-8 CRC32 matches std.hash.Crc32 for every length and split" {
    var buf: [1024]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0xC4C3_2026);
    prng.random().bytes(&buf);

    try std.testing.expectEqual(@as(u32, 0xCBF43926), Crc32.hash("123456789"));
    try std.testing.expectEqual(@as(u32, 0), Crc32.hash(""));

    for (0..buf.len + 1) |len| {
        try std.testing.expectEqual(std.hash.Crc32.hash(buf[0..len]), Crc32.hash(buf[0..len]));
    }
    // Incremental updates across unaligned split points must agree too.
    for (0..64) |split| {
        var h = Crc32.init();
        h.update(buf[0..split]);
        h.update(buf[split..]);
        try std.testing.expectEqual(std.hash.Crc32.hash(&buf), h.final());
    }
}
