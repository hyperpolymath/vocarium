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
    /// Containers nested deeper than `storemod.max_value_depth`.
    NestingTooDeep,
    OutOfMemory,
};

/// If the JSON number `s` is spelled with a fraction or exponent but denotes
/// an integer of magnitude at most u64 max, return its plain decimal spelling
/// (written into `buf`). Otherwise null: the caller writes `s` unchanged.
/// Decided on the decimal text alone — no float, so no rounding.
fn plainInteger(s: []const u8, buf: *[24]u8) ?[]const u8 {
    if (std.json.isNumberFormattedLikeAnInteger(s)) return null;
    var i: usize = 0;
    const neg = s.len != 0 and s[0] == '-';
    if (neg) i = 1;
    // Significant digits (integer part then fraction): leading zeros are
    // dropped, and a run of zeros is only counted (`pending`) until a later
    // non-zero digit shows it is not trailing. So no input length overflows.
    var digits: [20]u8 = undefined; // u64 max has 20 digits
    var n: usize = 0;
    var pending: usize = 0;
    var frac_len: i64 = 0;
    var in_frac = false;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '.') {
            in_frac = true;
        } else if (c >= '0' and c <= '9') {
            if (in_frac) frac_len += 1;
            if (c == '0') {
                if (n != 0) pending += 1;
                continue;
            }
            if (pending >= digits.len or n + pending >= digits.len) return null;
            @memset(digits[n..][0..pending], '0');
            n += pending;
            pending = 0;
            digits[n] = c;
            n += 1;
        } else break; // 'e' or 'E'
    }
    if (n == 0) {
        buf[0] = '0';
        return buf[0..1];
    }
    var exp: i64 = 0;
    if (i < s.len) {
        exp = std.fmt.parseInt(i64, s[i + 1 ..], 10) catch return null;
        // Far beyond any exponent that could yield a u64, and small enough
        // that the arithmetic below cannot overflow.
        const bound: i64 = 1 << 40;
        if (exp > bound or exp < -bound) return null;
    }
    // value = digits[0..n] * 10^shift
    const shift = exp - frac_len + @as(i64, @intCast(pending));
    if (shift < 0) return null; // a non-zero digit after the decimal point
    if (shift > 20 or n + @as(usize, @intCast(shift)) > 20) return null;
    var k: usize = 0;
    if (neg) {
        buf[0] = '-';
        k = 1;
    }
    @memcpy(buf[k..][0..n], digits[0..n]);
    k += n;
    @memset(buf[k..][0..@intCast(shift)], '0');
    k += @intCast(shift);
    const mag = buf[@intFromBool(neg)..k];
    _ = std.fmt.parseInt(u64, mag, 10) catch return null; // beyond u64
    return buf[0..k];
}

fn writeValue(out: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, v: std.json.Value) EmitError!void {
    return writeValueWithin(out, a, v, storemod.max_value_depth);
}

/// `depth_left` is how many more container levels may open. The recursion is
/// bounded by it, so no input can overflow the stack.
fn writeValueWithin(out: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, v: std.json.Value, depth_left: usize) EmitError!void {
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
            // the plain spelling, so emit that. Everything else is written
            // exactly as it was read.
            var buf: [24]u8 = undefined;
            try out.appendSlice(a, plainInteger(s, &buf) orelse s);
        },
        .string => |s| try writeJsonString(out, a, s),
        .array => |arr| {
            if (depth_left == 0) return error.NestingTooDeep;
            try out.append(a, '[');
            for (arr.items, 0..) |item, i| {
                if (i != 0) try out.append(a, ',');
                try writeValueWithin(out, a, item, depth_left - 1);
            }
            try out.append(a, ']');
        },
        .object => |obj| {
            if (depth_left == 0) return error.NestingTooDeep;
            try out.append(a, '{');
            var i: usize = 0;
            var it = obj.iterator();
            while (it.next()) |entry| {
                if (i != 0) try out.append(a, ',');
                try writeJsonString(out, a, entry.key_ptr.*);
                try out.append(a, ':');
                try writeValueWithin(out, a, entry.value_ptr.*, depth_left - 1);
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
    // None of these is an integer of magnitude <= u64 max spelled with a
    // fraction or exponent, so each is verbatim.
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

test "writeValue returns an error, never overflows the stack, on a deeply nested value" {
    // 200k nested arrays in a grade segfaulted `voc invoke` (exit 134): the
    // parser is iterative, this writer recurses. Store.load refuses such a
    // store; this guards a `Value` that reaches the writer any other way.
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const depth = 200_000;
    const src = try gpa.alloc(u8, 2 * depth);
    defer gpa.free(src);
    @memset(src[0..depth], '[');
    @memset(src[depth..], ']');
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), src, .{});
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(gpa);
    try std.testing.expectError(error.NestingTooDeep, writeValue(&out, gpa, v));

    // Exactly at the bound is written.
    out.clearRetainingCapacity();
    const at = "[" ** storemod.max_value_depth ++ "]" ** storemod.max_value_depth;
    const ok = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), at, .{});
    try writeValue(&out, gpa, ok);
    try std.testing.expectEqualStrings(at, out.items);
    out.clearRetainingCapacity();
    const over = "[" ** (storemod.max_value_depth + 1) ++ "]" ** (storemod.max_value_depth + 1);
    const bad = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), over, .{});
    try std.testing.expectError(error.NestingTooDeep, writeValue(&out, gpa, bad));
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
    // Decided on the decimal text, so there is no f64 rounding: integers
    // beyond 2^53 keep every digit, and a near-integer is not rounded to one.
    inline for (.{
        .{ "9007199254740992.0", "9007199254740992" },
        .{ "9007199254740993.0", "9007199254740993" },
        .{ "18446744073709551615.0", "18446744073709551615" }, // u64 max
        .{ "-12.50e1", "-125" },
        .{ "1200e-2", "12" },
        .{ "0e5", "0" },
        .{ "1.0000000000000001", "1.0000000000000001" },
        .{ "0.99999999999999999", "0.99999999999999999" },
        .{ "18446744073709551616.0", "18446744073709551616.0" }, // > u64: as written
        .{ "1e-1", "1e-1" },
    }) |c| {
        const doc = try emitFloorFor(c[0]);
        defer std.testing.allocator.free(doc);
        errdefer std.debug.print("case {s}: {s}\n", .{ c[0], doc });
        try std.testing.expect(std.mem.indexOf(u8, doc, "\"delta\":" ++ c[1] ++ "}") != null);
    }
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

test "plainInteger: extreme exponents and long zero runs neither panic nor lose the integer" {
    var buf: [24]u8 = undefined;
    // i64-min exponent overflowed `exp - frac_len` (a panic in safe builds).
    try std.testing.expect(plainInteger("1.0e-9223372036854775808", &buf) == null);
    try std.testing.expect(plainInteger("1e9223372036854775807", &buf) == null);
    try std.testing.expect(plainInteger("1e99999999999999999999999999", &buf) == null);
    try std.testing.expectEqualStrings("0", plainInteger("0.0e-9223372036854775808", &buf).?);
    // More trailing zeros than any fixed digit buffer.
    try std.testing.expectEqualStrings("1", plainInteger("1." ++ "0" ** 64, &buf).?);
    try std.testing.expectEqualStrings("-7", plainInteger("-7." ++ "0" ** 5000, &buf).?);
    try std.testing.expectEqualStrings("12", plainInteger("12" ++ "0" ** 300 ++ "e-300", &buf).?);
    try std.testing.expectEqualStrings("100", plainInteger("0." ++ "0" ** 97 ++ "1e100", &buf).?);
    // Zeros in the middle are significant.
    try std.testing.expectEqualStrings("1001", plainInteger("100.1e1", &buf).?);
    try std.testing.expect(plainInteger("1." ++ "0" ** 64 ++ "1", &buf) == null);
}

test "plainInteger agrees with exact arithmetic on random respellings" {
    // Property: any respelling of an integer v <= u64 max (digits shifted
    // across the point, zeros padded, exponent compensating) yields v's plain
    // spelling; making it non-integral yields null. Fixed seed: reproducible.
    var prng = std.Random.DefaultPrng.init(0x7065_7376);
    const r = prng.random();
    var plain_buf: [24]u8 = undefined;
    var out_buf: [24]u8 = undefined;
    var s: std.ArrayListUnmanaged(u8) = .empty;
    defer s.deinit(std.testing.allocator);
    const a = std.testing.allocator;

    var iter: usize = 0;
    while (iter < 20_000) : (iter += 1) {
        const v: u64 = switch (r.uintLessThan(u8, 4)) {
            0 => r.int(u64),
            1 => r.uintLessThan(u64, 1000),
            2 => std.math.maxInt(u64) - r.uintLessThan(u64, 3),
            else => r.uintLessThan(u64, 1_000_000) * std.math.pow(u64, 10, r.uintLessThan(u64, 13)),
        };
        const plain = try std.fmt.bufPrint(&plain_buf, "{d}", .{v});
        const neg = r.boolean();
        // Move the point `left` places into the digits, pad `pad` zeros.
        const left = r.uintLessThan(usize, plain.len + 3);
        const pad = r.uintLessThan(usize, 90);
        const integral = r.uintLessThan(u8, 5) != 0;

        s.clearRetainingCapacity();
        if (neg) try s.append(a, '-');
        if (left >= plain.len) {
            try s.appendSlice(a, "0.");
            try s.appendNTimes(a, '0', left - plain.len);
            try s.appendSlice(a, plain);
        } else {
            try s.appendSlice(a, plain[0 .. plain.len - left]);
            try s.append(a, '.');
            try s.appendSlice(a, plain[plain.len - left ..]);
        }
        try s.appendNTimes(a, '0', pad);
        if (!integral) try s.append(a, '1' + r.uintLessThan(u8, 9));
        if (left != 0 or r.boolean()) {
            try s.append(a, if (r.boolean()) 'e' else 'E');
            if (r.boolean()) try s.append(a, '+');
            try s.print(a, "{d}", .{left});
        } else if (s.items[s.items.len - 1] == '.') {
            try s.append(a, '0');
        }

        errdefer std.debug.print("input: {s} (v={d})\n", .{ s.items, v });
        const got = plainInteger(s.items, &out_buf);
        if (!integral) {
            try std.testing.expect(got == null);
        } else if (v == 0) {
            try std.testing.expectEqualStrings("0", got.?);
        } else {
            try std.testing.expectEqualStrings(plain, got.?[@intFromBool(neg)..]);
            try std.testing.expectEqual(neg, got.?[0] == '-');
        }
    }
}
