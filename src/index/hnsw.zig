const std = @import("std");
const common = @import("../types/common.zig");

pub const HnswIndex = struct {
    dim: usize,
    m: usize,
    ef_construction: usize,
    ef_search: usize,
    nodes: std.ArrayList(HnswNode),
    vectors: std.ArrayList([]f32),
    mutex: std.Thread.RwLock,
    allocator: std.mem.Allocator,
    path: []const u8,

    pub const HnswNode = struct {
        id: []const u8,
        level: u32,
        neighbors: [][]u32,
    };

    pub fn load(path: []const u8, dim: usize, allocator: std.mem.Allocator) !HnswIndex {
        var idx = HnswIndex{
            .dim = dim,
            .m = 16,
            .ef_construction = 200,
            .ef_search = 50,
            .nodes = std.ArrayList(HnswNode).init(allocator),
            .vectors = std.ArrayList([]f32).init(allocator),
            .mutex = std.Thread.RwLock{},
            .allocator = allocator,
            .path = path,
        };

        const file = std.fs.cwd().openFile(path, .{}) catch return idx;
        defer file.close();

        const reader = file.reader();
        const magic = reader.readInt(u32, .little) catch return idx;
        if (magic != 0x484E5357) return idx;

        const version = reader.readInt(u32, .little) catch return idx;
        _ = version;

        const count = reader.readInt(u64, .little) catch return idx;
        const file_dim = reader.readInt(u64, .little) catch return idx;
        if (file_dim != dim) return idx;

        for (0..count) |_| {
            const id_len = reader.readInt(u32, .little) catch break;
            if (id_len > 4096) break;
            const id_buf = try allocator.alloc(u8, id_len);
            errdefer allocator.free(id_buf);
            reader.readNoEof(id_buf) catch break;

            const vec = try allocator.alloc(f32, dim);
            errdefer allocator.free(vec);
            for (vec) |*v| {
                const bits = reader.readInt(u32, .little) catch break;
                v.* = @bitCast(bits);
            }

            const node = HnswNode{
                .id = id_buf,
                .level = 1,
                .neighbors = &.{},
            };
            idx.nodes.append(node) catch break;
            idx.vectors.append(vec) catch break;
        }

        return idx;
    }

    pub fn deinit(self: *HnswIndex) void {
        for (self.vectors.items) |vec| {
            self.allocator.free(vec);
        }
        self.vectors.deinit();
        for (self.nodes.items) |node| {
            self.allocator.free(node.id);
        }
        self.nodes.deinit();
    }

    pub fn save(self: *HnswIndex, path: []const u8) !void {
        self.mutex.lockShared();
        defer self.mutex.unlockShared();

        if (self.nodes.items.len == 0) return;

        std.fs.cwd().makePath(std.fs.path.dirname(path) orelse ".") catch {};

        const file = try std.fs.cwd().createFile(path, .{});
        defer file.close();

        const writer = file.writer();
        try writer.writeInt(u32, 0x484E5357, .little);
        try writer.writeInt(u32, 1, .little);
        try writer.writeInt(u64, @intCast(self.nodes.items.len), .little);
        try writer.writeInt(u64, @intCast(self.dim), .little);

        for (self.nodes.items, 0..) |node, i| {
            try writer.writeInt(u32, @intCast(node.id.len), .little);
            try writer.writeAll(node.id);
            if (i < self.vectors.items.len) {
                const vec = self.vectors.items[i];
                for (vec) |v| {
                    const bits: u32 = @bitCast(v);
                    try writer.writeInt(u32, bits, .little);
                }
            }
        }
    }

    pub fn insert(self: *HnswIndex, id: []const u8, vec: []const f32) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const vec_copy = try self.allocator.alloc(f32, vec.len);
        @memcpy(vec_copy, vec);
        try self.vectors.append(vec_copy);

        const node = HnswNode{
            .id = try self.allocator.dupe(u8, id),
            .level = 1,
            .neighbors = &.{},
        };
        try self.nodes.append(node);
    }

    pub fn search(self: *HnswIndex, query_vec: []const f32, k: usize, allocator: std.mem.Allocator) ![]common.SearchHit {
        self.mutex.lockShared();
        defer self.mutex.unlockShared();

        if (self.vectors.items.len == 0) {
            return &.{};
        }

        const n = self.vectors.items.len;
        const result_count = @min(k, n);

        var scored = try allocator.alloc(struct { idx: usize, score: f32 }, n);
        defer allocator.free(scored);

        for (self.vectors.items, 0..) |vec, idx| {
            scored[idx] = .{ .idx = idx, .score = cosineSimilarity(query_vec, vec) };
        }

        std.mem.sort(@TypeOf(scored[0]), scored, {}, struct {
            fn lessThan(_: void, a: @TypeOf(scored[0]), b: @TypeOf(scored[0])) bool {
                return a.score > b.score;
            }
        }.lessThan);

        var hits = try allocator.alloc(common.SearchHit, result_count);
        for (0..result_count) |i| {
            const idx = scored[i].idx;
            const id = if (idx < self.nodes.items.len) self.nodes.items[idx].id else "";
            hits[i] = common.SearchHit{
                .id = id,
                .score = scored[i].score,
            };
        }
        return hits;
    }
};

pub fn cosineSimilarity(a: []const f32, b: []const f32) f32 {
    if (a.len != b.len) return 0;

    var dot_product: f32 = 0;
    var norm_a: f32 = 0;
    var norm_b: f32 = 0;

    const vector_width = 8;

    var i: usize = 0;
    while (i + vector_width <= a.len) : (i += vector_width) {
        const va: @Vector(vector_width, f32) = a[i..i + vector_width][0..vector_width].*;
        const vb: @Vector(vector_width, f32) = b[i..i + vector_width][0..vector_width].*;

        dot_product += @reduce(.Add, va * vb);
        norm_a += @reduce(.Add, va * va);
        norm_b += @reduce(.Add, vb * vb);
    }

    while (i < a.len) : (i += 1) {
        dot_product += a[i] * b[i];
        norm_a += a[i] * a[i];
        norm_b += b[i] * b[i];
    }

    if (norm_a == 0 or norm_b == 0) return 0;
    return dot_product / (@sqrt(norm_a) * @sqrt(norm_b));
}

test "cosine similarity" {
    const a = [_]f32{ 1, 0, 0 };
    const b = [_]f32{ 1, 0, 0 };
    try std.testing.expectApproxEqAbs(@as(f32, 1), cosineSimilarity(&a, &b), 0.001);

    const c = [_]f32{ 1, 0, 0 };
    const d = [_]f32{ 0, 1, 0 };
    try std.testing.expectApproxEqAbs(@as(f32, 0), cosineSimilarity(&c, &d), 0.001);
}
