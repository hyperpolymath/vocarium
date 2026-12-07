// SPDX-License-Identifier: MPL-2.0
// Copyright (c) Jonathan D.A. Jewell <j.d.a.jewell@open.ac.uk>
//
// Trope IR v0.2 Document emitter (the wire boundary, ADR-0002 §2).
//
// The document shape is fixed by trope-checker/schemas/trope-ir.schema.json:
//   {version, profile, nodes[], edges[], use_model{output, floor}}
// Grades and floors are re-emitted verbatim from the store's opaque JSON
// values via a small recursive writer — vocarium never interprets them.
// Vocarium-only fields (warrant_id, source) are stripped: the IR edge schema
// is additionalProperties:false; warrants are store-side obligations.

const std = @import("std");
const storemod = @import("store.zig");

fn writeJsonString(out: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, s: []const u8) error{ NumberTooLong, OutOfMemory }!void {
    try out.append(a, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(a, "\\\""),
            '\\' => try out.appendSlice(a, "\\\\"),
            '\n' => try out.appendSlice(a, "\\n"),
            '\r' => try out.appendSlice(a, "\\r"),
            '\t' => try out.appendSlice(a, "\\t"),
            else => {
                if (c < 0x20) {
                    var buf: [6]u8 = undefined;
                    const hex = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c}) catch return error.NumberTooLong;
                    try out.appendSlice(a, hex);
                } else {
                    try out.append(a, c);
                }
            },
        }
    }
    try out.append(a, '"');
}

/// Faults the emitter reports instead of asserting. A store loaded by
/// Store.load never produces them (numbers arrive as `.number_string` and are
/// written verbatim); they guard `Value`s built any other way.
pub const EmitError = error{
    /// NaN or an infinity: JSON has no spelling for it.
    NonFiniteNumber,
    /// A number or escape did not fit its formatting buffer.
    NumberTooLong,
    OutOfMemory,
};

fn writeValue(out: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, v: std.json.Value) EmitError!void {
    switch (v) {
        .null => try out.appendSlice(a, "null"),
        .bool => |b| try out.appendSlice(a, if (b) "true" else "false"),
        .integer => |i| {
            var buf: [24]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{d}", .{i}) catch return error.NumberTooLong;
            try out.appendSlice(a, s);
        },
        .float => |f| {
            if (!std.math.isFinite(f)) return error.NonFiniteNumber;
            // `{d}` prints a float positionally, never in exponent form: up to
            // 309 integer digits (f64 max) or ~343 chars (smallest subnormal
            // at 17 significant digits). The old 40-byte buffer overflowed.
            var buf: [512]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{d}", .{f}) catch return error.NumberTooLong;
            try out.appendSlice(a, s);
        },
        .number_string => |s| {
            // An integral value spelled with a fraction or exponent (`1.0`,
            // `1e0`) is an integer to JSON Schema, but the checker reads only
            // the plain spelling. Emit that spelling (as RFC 8785 would) when
            // the value is exactly an integer in f64; anything else, including
            // integers too large for that, is written as it was read.
            if (!std.json.isNumberFormattedLikeAnInteger(s)) {
                if (std.fmt.parseFloat(f64, s)) |f| {
                    const limit: f64 = 9007199254740992.0; // 2^53
                    if (std.math.isFinite(f) and @trunc(f) == f and @abs(f) < limit) {
                        var buf: [24]u8 = undefined;
                        const i: i64 = @intFromFloat(f);
                        const txt = std.fmt.bufPrint(&buf, "{d}", .{i}) catch return error.NumberTooLong;
                        return out.appendSlice(a, txt);
                    }
                } else |_| {}
            }
            try out.appendSlice(a, s);
        },
        .string => |s| try writeJsonString(out, a, s),
        .array => |arr| {
            try out.append(a, '[');
            for (arr.items, 0..) |item, i| {
                if (i != 0) try out.append(a, ',');
                try writeValue(out, a, item);
            }
            try out.append(a, ']');
        },
        .object => |obj| {
            try out.append(a, '{');
            var i: usize = 0;
            var it = obj.iterator();
            while (it.next()) |entry| {
                if (i != 0) try out.append(a, ',');
                try writeJsonString(out, a, entry.key_ptr.*);
                try out.append(a, ':');
                try writeValue(out, a, entry.value_ptr.*);
                i += 1;
            }
            try out.append(a, '}');
        },
    }
}

/// Emit the invoke-slice Document for `target` under `um`, over the edges
/// selected by Store.pathInto. Output is a complete Trope IR v0.2 document.
pub fn emitDocument(
    a: std.mem.Allocator,
    store: *storemod.Store,
    trope_ids: [][]const u8,
    edge_indices: []usize,
    um: storemod.UseModel,
    target_id: []const u8,
) EmitError![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a,
        \\{"$schema":"https://github.com/hyperpolymath/trope-checker/schemas/trope-ir.schema.json","version":"0.2","profile":"prevent","nodes":[
    );
    for (trope_ids, 0..) |tid, i| {
        if (i != 0) try out.append(a, ',');
        const tr = store.tropes.get(tid).?;
        try out.appendSlice(a, "{\"id\":");
        try writeJsonString(&out, a, tr.id);
        try out.appendSlice(a, ",\"type\":\"Trope\",\"present\":[");
        var buf: [4][]const u8 = undefined;
        const present = tr.presentFields(&buf);
        for (present, 0..) |f, j| {
            if (j != 0) try out.append(a, ',');
            try writeJsonString(&out, a, f);
        }
        try out.appendSlice(a, "]}");
    }
    try out.appendSlice(a, "],\"edges\":[");
    for (edge_indices, 0..) |ei, i| {
        if (i != 0) try out.append(a, ',');
        const e = store.edges.items[ei];
        try out.appendSlice(a, "{\"id\":");
        try writeJsonString(&out, a, e.id);
        try out.appendSlice(a, ",\"effect\":");
        try writeJsonString(&out, a, e.effect);
        try out.appendSlice(a, ",\"inputs\":[");
        for (e.inputs, 0..) |inp, j| {
            if (j != 0) try out.append(a, ',');
            try writeJsonString(&out, a, inp);
        }
        try out.appendSlice(a, "],\"output\":");
        try writeJsonString(&out, a, e.output);
        try out.appendSlice(a, ",\"grade\":");
        try writeValue(&out, a, e.grade);
        try out.append(a, '}');
    }
    try out.appendSlice(a, "],\"use_model\":{\"id\":");
    try writeJsonString(&out, a, um.id);
    try out.appendSlice(a, ",\"output\":");
    try writeJsonString(&out, a, target_id);
    try out.appendSlice(a, ",\"floor\":");
    try writeValue(&out, a, um.floor);
    try out.appendSlice(a, "}}\n");
    return out.toOwnedSlice(a);
}

test "emitted document round-trips as JSON with required keys" {
    const fixture =
        \\{"t":"warrant","id":"w1","text":""}
        \\{"t":"trope","id":"a","quality":"authentic language","bearer":"quoted phrase","context":"ctx","record":"src"}
        \\{"t":"trope","id":"b","quality":"real language","bearer":"paraphrase","context":"","record":""}
        \\{"t":"edge","id":"e1","effect":"attenuate","inputs":["a"],"output":"b","grade":{"fate":{"quality":{"k":"Attenuated","delta":6},"bearer":{"k":"Present"},"context":{"k":"Present"},"record":{"k":"Present"}},"bond":{"k":"Intact"},"merge":{"k":"Single"}},"warrant_id":"w1"}
        \\{"t":"use_model","id":"casual-note","floor":{"fate":{"quality":{"k":"Attenuated","delta":10}}}}
    ;
    var diag = storemod.Diag{};
    var s = try storemod.Store.load(std.testing.allocator, fixture, &diag);
    defer s.deinit();
    const a = s.arena.allocator();
    var eidx: std.ArrayListUnmanaged(usize) = .empty;
    var tids: std.ArrayListUnmanaged([]const u8) = .empty;
    try s.pathInto("b", &eidx, &tids);
    const doc = try emitDocument(a, &s, tids.items, eidx.items, s.use_models.get("casual-note").?, "b");

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, doc, .{});
    const obj = parsed.object;
    try std.testing.expectEqualStrings("0.2", obj.get("version").?.string);
    try std.testing.expectEqualStrings("prevent", obj.get("profile").?.string);
    try std.testing.expectEqual(@as(usize, 2), obj.get("nodes").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), obj.get("edges").?.array.items.len);
    // vocarium-only fields must be stripped from IR edges
    const edge0 = obj.get("edges").?.array.items[0].object;
    try std.testing.expect(edge0.get("warrant_id") == null);
    try std.testing.expect(edge0.get("source") == null);
    // grade re-emitted verbatim
    const delta = edge0.get("grade").?.object.get("fate").?.object.get("quality").?.object.get("delta").?;
    try std.testing.expectEqual(@as(i64, 6), delta.integer);
    // use_model targets the invoked trope
    try std.testing.expectEqualStrings("b", obj.get("use_model").?.object.get("output").?.string);
}

// --- Buffer lifetime (main.zig frees the input once load() returns) ---------
// Settled empirically, not by reading: (1) no slice the store holds may point
// into the input buffer; (2) after the buffer is poisoned and freed, the
// emitted document is byte-identical. Both run under std.testing.allocator.

fn aliases(buf: []const u8, s: []const u8) bool {
    if (s.len == 0) return false;
    const b0 = @intFromPtr(buf.ptr);
    const s0 = @intFromPtr(s.ptr);
    return s0 < b0 + buf.len and s0 + s.len > b0;
}

fn valueAliases(buf: []const u8, v: std.json.Value) bool {
    switch (v) {
        .null, .bool, .integer, .float => return false,
        .number_string, .string => |s| return aliases(buf, s),
        .array => |arr| {
            for (arr.items) |item| if (valueAliases(buf, item)) return true;
            return false;
        },
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |entry| {
                if (aliases(buf, entry.key_ptr.*)) return true;
                if (valueAliases(buf, entry.value_ptr.*)) return true;
            }
            return false;
        },
    }
}

fn expectStoreOwnsItsStrings(src: []const u8) !void {
    const gpa = std.testing.allocator;
    const buf = try gpa.dupe(u8, src);
    var buf_live = true;
    defer if (buf_live) gpa.free(buf);

    var diag = storemod.Diag{};
    var s = try storemod.Store.load(gpa, buf, &diag);
    defer s.deinit();

    for (s.tropes.keys(), s.tropes.values()) |k, tr| {
        try std.testing.expect(!aliases(buf, k));
        inline for (.{ tr.id, tr.quality, tr.bearer, tr.context, tr.record }) |f|
            try std.testing.expect(!aliases(buf, f));
    }
    for (s.edges.items) |e| {
        inline for (.{ e.id, e.effect, e.output, e.warrant_id, e.source }) |f|
            try std.testing.expect(!aliases(buf, f));
        for (e.inputs) |inp| try std.testing.expect(!aliases(buf, inp));
        try std.testing.expect(!valueAliases(buf, e.grade));
    }
    for (s.use_models.keys(), s.use_models.values()) |k, um| {
        try std.testing.expect(!aliases(buf, k));
        try std.testing.expect(!aliases(buf, um.id));
        try std.testing.expect(!valueAliases(buf, um.floor));
    }
    for (s.warrants.keys()) |k| try std.testing.expect(!aliases(buf, k));

    const a = s.arena.allocator();
    const target = s.tropes.keys()[s.tropes.count() - 1];
    const um = s.use_models.values()[0];
    var eidx: std.ArrayListUnmanaged(usize) = .empty;
    var tids: std.ArrayListUnmanaged([]const u8) = .empty;
    try s.pathInto(target, &eidx, &tids);
    const before = try emitDocument(a, &s, tids.items, eidx.items, um, target);

    // Poison, then free: exactly what `defer gpa.free(bytes)` does in main.zig,
    // made deterministic. A dangling slice would now read 0xAA.
    @memset(buf, 0xAA);
    gpa.free(buf);
    buf_live = false;

    var eidx2: std.ArrayListUnmanaged(usize) = .empty;
    var tids2: std.ArrayListUnmanaged([]const u8) = .empty;
    try s.pathInto(target, &eidx2, &tids2);
    const after = try emitDocument(a, &s, tids2.items, eidx2.items, um, target);
    try std.testing.expectEqualStrings(before, after);
    try std.testing.expect(std.mem.indexOfScalar(u8, after, 0xAA) == null);
}

test "store owns its strings: canonical fixture survives the input buffer being freed" {
    try expectStoreOwnsItsStrings(@embedFile("canonical_fixture"));
}

test "store owns its strings: strings with escapes, numbers and nested values" {
    try expectStoreOwnsItsStrings(
        \\{"t":"warrant","id":"w\u00e9"}
        \\{"t":"trope","id":"a","quality":"plain","bearer":"esc\"aped\n","context":"c","record":"r"}
        \\{"t":"trope","id":"b","quality":"q","bearer":"b","context":"","record":"r"}
        \\{"t":"edge","id":"e1","effect":"attenuate","inputs":["a"],"output":"b","grade":{"fate":{"quality":{"k":"Attenuated","delta":6}},"x":[1.5,"s",123456789012345678901234567890]},"warrant_id":"w\u00e9","source":"src"}
        \\{"t":"use_model","id":"u","floor":{"fate":{"quality":{"k":"Attenuated","delta":"inf"}}}}
    );
}

test "negative fixture: diagnostic survives the input buffer being freed" {
    const gpa = std.testing.allocator;
    const buf = try gpa.dupe(u8, @embedFile("unwarranted_fixture"));
    var diag = storemod.Diag{};
    try std.testing.expectError(storemod.StoreError.Validation, storemod.Store.load(gpa, buf, &diag));
    @memset(buf, 0xAA);
    gpa.free(buf);
    try std.testing.expect(std.mem.indexOf(u8, diag.msg, "unknown warrant") != null);
    try std.testing.expectEqualStrings("e_substitution", diag.subject());
}

// --- Number emission ---------------------------------------------------------

fn emitFloorFor(comptime number: []const u8) ![]u8 {
    const src =
        \\{"t":"trope","id":"a","quality":"q","bearer":"b","context":"c","record":"r"}
        \\{"t":"use_model","id":"u","floor":{"fate":{"quality":{"k":"Attenuated","delta":
    ++ number ++ "}}}}";
    var diag = storemod.Diag{};
    var s = try storemod.Store.load(std.testing.allocator, src, &diag);
    defer s.deinit();
    const a = s.arena.allocator();
    var eidx: std.ArrayListUnmanaged(usize) = .empty;
    var tids: std.ArrayListUnmanaged([]const u8) = .empty;
    try s.pathInto("a", &eidx, &tids);
    const doc = try emitDocument(a, &s, tids.items, eidx.items, s.use_models.get("u").?, "a");
    return std.testing.allocator.dupe(u8, doc);
}

test "non-integral and out-of-range numbers are re-emitted verbatim" {
    // 1e300 reached `catch unreachable` (a 40-byte buffer; `{d}` needs 301).
    // None of these is an exact f64 integer below 2^53, so each is verbatim.
    inline for (.{ "1e300", "-1E+308", "5e-324", "1.50", "6", "1e999", "123456789012345678901234567890" }) |n| {
        const doc = try emitFloorFor(n);
        defer std.testing.allocator.free(doc);
        try std.testing.expect(std.mem.indexOf(u8, doc, "\"delta\":" ++ n ++ "}") != null);
    }
}

test "writeValue returns an error, never panics, on a float JSON cannot carry" {
    const a = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try std.testing.expectError(error.NonFiniteNumber, writeValue(&out, a, .{ .float = std.math.inf(f64) }));
    try std.testing.expectError(error.NonFiniteNumber, writeValue(&out, a, .{ .float = std.math.nan(f64) }));
    // Finite floats of any magnitude are written and read back equal.
    inline for (.{ 1e300, -1.7976931348623157e308, 5e-324, 0.1 }) |f| {
        out.clearRetainingCapacity();
        try writeValue(&out, a, .{ .float = f });
        try std.testing.expectEqual(@as(f64, f), try std.fmt.parseFloat(f64, out.items));
    }
    out.clearRetainingCapacity();
    try writeValue(&out, a, .{ .integer = std.math.minInt(i64) });
    try std.testing.expectEqualStrings("-9223372036854775808", out.items);
}

test "integral numbers emit as plain integers however they are spelled" {
    // `1.0` and `1e0` are integers to JSON Schema, and the old formatter
    // emitted them as `1`; verbatim emission made the pinned checker reject them.
    const want = try emitFloorFor("1");
    defer std.testing.allocator.free(want);
    inline for (.{ "1e0", "1.0", "10E-1", "0.1e1", "1.000" }) |n| {
        const got = try emitFloorFor(n);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(want, got);
    }
    const zero = try emitFloorFor("-0.0");
    defer std.testing.allocator.free(zero);
    try std.testing.expect(std.mem.indexOf(u8, zero, "\"delta\":0}") != null);
    // Not exactly representable as an integer in f64: left as written.
    const big = try emitFloorFor("9007199254740993.0");
    defer std.testing.allocator.free(big);
    try std.testing.expect(std.mem.indexOf(u8, big, "\"delta\":9007199254740993.0}") != null);
}

test "emitDocument frees its partial output when emission fails" {
    var diag = storemod.Diag{};
    var s = try storemod.Store.load(std.testing.allocator,
        \\{"t":"trope","id":"a","quality":"q","bearer":"b","context":"c","record":"r"}
    , &diag);
    defer s.deinit();
    var tids = [_][]const u8{"a"};
    const um = storemod.UseModel{ .id = "u", .floor = .{ .float = std.math.inf(f64) } };
    // std.testing.allocator fails the test if the partial buffer leaks.
    try std.testing.expectError(error.NonFiniteNumber, emitDocument(std.testing.allocator, &s, &tids, &.{}, um, "a"));
}
