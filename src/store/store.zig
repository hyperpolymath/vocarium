// SPDX-License-Identifier: MPL-2.0
// Copyright (c) Jonathan D.A. Jewell <j.d.a.jewell@open.ac.uk>
//
// The vocarium store: append-only JSONL replayed into in-memory indexes.
//
// Records (one JSON object per line):
//   {"t":"trope",     "id","quality","bearer","context","record"}   (strings; "" = field absent)
//   {"t":"edge",      "id","effect","inputs":[..],"output","grade":{..},"warrant_id","source"?}
//   {"t":"use_model", "id","floor":{..}}
//   {"t":"warrant",   "id","text"?}
//   {"t":"revocation", ...}   reserved for M2; accepted at parse, rejected at validate
//
// Grades and floors are carried as opaque JSON values: vocarium stores the
// loss-shape claim, it never interprets the grading algebra (ADR-0002 §4).

const std = @import("std");

pub const StoreError = error{
    Validation, // maps to exit 2 (mirrors tropecheck's validation-fault)
    OutOfMemory,
};

pub const Trope = struct {
    id: []const u8,
    quality: []const u8,
    bearer: []const u8,
    context: []const u8,
    record: []const u8,

    pub fn presentFields(self: Trope, buf: *[4][]const u8) [][]const u8 {
        var n: usize = 0;
        if (self.quality.len != 0) {
            buf[n] = "quality";
            n += 1;
        }
        if (self.bearer.len != 0) {
            buf[n] = "bearer";
            n += 1;
        }
        if (self.context.len != 0) {
            buf[n] = "context";
            n += 1;
        }
        if (self.record.len != 0) {
            buf[n] = "record";
            n += 1;
        }
        return buf[0..n];
    }
};

pub const Edge = struct {
    id: []const u8,
    effect: []const u8,
    inputs: [][]const u8,
    output: []const u8,
    grade: std.json.Value, // opaque loss-shape
    warrant_id: []const u8,
    source: []const u8, // "" if absent
    line: usize, // 1-based line of the record, for diagnostics
};

pub const UseModel = struct {
    id: []const u8,
    floor: std.json.Value, // opaque floor grade
};

/// Deepest container nesting accepted in a grade or floor (the value itself
/// is level 1). The IR's grade is 4 levels deep; this is a structural bound on
/// the wire shape, not a reading of the grading algebra. It exists because
/// the emitter recurses over these values: unbounded depth overflowed the
/// stack (`voc invoke` died with SIGSEGV on 200k nested arrays).
pub const max_value_depth = 64;

const effects = [_][]const u8{ "preserve", "project", "collapse", "detach", "attenuate", "fuse" };

/// The tag of a grade's merge (`grade.merge.k`), or null when it is absent or
/// not a string. This is the one place the door reads inside a grade: which
/// tag an effect may carry is a rule of the wire shape (the IR schema states
/// it), not of the grading algebra.
fn mergeTag(grade: std.json.Value) ?[]const u8 {
    if (grade != .object) return null;
    const merge = grade.object.get("merge") orelse return null;
    if (merge != .object) return null;
    return Store.getString(merge.object, "k");
}

/// True iff `v`'s containers nest at most `limit` deep. Recursion is bounded
/// by `limit` itself, so this is safe on any input.
fn nestingWithin(v: std.json.Value, limit: usize) bool {
    switch (v) {
        .array => |arr| {
            if (limit == 0) return false;
            for (arr.items) |item| if (!nestingWithin(item, limit - 1)) return false;
        },
        .object => |obj| {
            if (limit == 0) return false;
            for (obj.values()) |item| if (!nestingWithin(item, limit - 1)) return false;
        },
        else => {},
    }
    return true;
}

fn isEffect(s: []const u8) bool {
    for (effects) |e| if (std.mem.eql(u8, e, s)) return true;
    return false;
}

/// Diagnostics for validation failures — filled in when load() returns
/// StoreError.Validation. `line` is the offending record's line; faults found
/// after replay (unknown refs, cycles) report the line of the edge at fault.
pub const Diag = struct {
    line: usize = 0,
    msg: []const u8 = "",
    /// The offending record id, copied (truncated) into the diag so it
    /// survives the store arena being torn down on error.
    subject_buf: [96]u8 = undefined,
    subject_len: usize = 0,

    pub fn subject(self: *const Diag) []const u8 {
        return self.subject_buf[0..self.subject_len];
    }
};

pub const Store = struct {
    arena: *std.heap.ArenaAllocator,
    tropes: std.StringArrayHashMapUnmanaged(Trope) = .empty,
    edges: std.ArrayListUnmanaged(Edge) = .empty,
    use_models: std.StringArrayHashMapUnmanaged(UseModel) = .empty,
    warrants: std.StringArrayHashMapUnmanaged(void) = .empty,
    diag: *Diag,

    pub fn deinit(self: *Store) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
    }

    fn fail(self: *Store, line: usize, msg: []const u8) StoreError {
        return self.failOn(line, msg, "");
    }

    /// As `fail`, naming the offending record. `subject` is copied: it lives
    /// in the arena, which is torn down before the caller reads the diag.
    fn failOn(self: *Store, line: usize, msg: []const u8, subject: []const u8) StoreError {
        self.diag.line = line;
        self.diag.msg = msg;
        var n = @min(subject.len, self.diag.subject_buf.len);
        // Never cut inside a UTF-8 character: back off over continuation bytes.
        if (n < subject.len) {
            while (n > 0 and (subject[n] & 0xC0) == 0x80) n -= 1;
        }
        @memcpy(self.diag.subject_buf[0..n], subject[0..n]);
        self.diag.subject_len = n;
        return StoreError.Validation;
    }

    fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
        const v = obj.get(key) orelse return null;
        return switch (v) {
            .string => |s| s,
            else => null,
        };
    }

    /// Load and validate a JSONL byte stream. All memory lives in the store's
    /// arena; on error the arena is torn down before returning, and `diag`
    /// (caller-owned, may outlive the store) carries the fault.
    ///
    /// OWNERSHIP: the returned store holds no slice into `bytes`, so the caller
    /// may free `bytes` as soon as load() returns (main.zig does). That rests
    /// on std.json's `Value` parser copying every string, key and number
    /// (`.alloc_always` in std/json/dynamic.zig) — an implementation detail,
    /// not a documented guarantee, so the "store owns its strings" tests in
    /// emit.zig pin it: they fail if a std upgrade starts borrowing.
    ///
    /// GRAPH: an accepted store is a DAG of well-formed edges — unique
    /// non-empty edge ids, fuse with exactly 2 inputs and every other effect
    /// with exactly 1 (the IR schema's arity rule), no self-loops, no cycles,
    /// a fuse's two inputs distinct and its grade's merge tagged Fused, no
    /// other effect's merge tagged Fused (the IR schema's rule on fuse),
    /// and at most one producer edge per trope (the calculus makes duplicate
    /// producers a validation fault). Grades and floors nest at most
    /// `max_value_depth` deep.
    /// These are structural facts about the wire shape, not the grading
    /// algebra, which stays opaque here (ADR-0002 §4).
    pub fn load(gpa: std.mem.Allocator, bytes: []const u8, diag: *Diag) StoreError!Store {
        const arena_ptr = gpa.create(std.heap.ArenaAllocator) catch return StoreError.OutOfMemory;
        arena_ptr.* = std.heap.ArenaAllocator.init(gpa);
        var self = Store{ .arena = arena_ptr, .diag = diag };
        const a = arena_ptr.allocator();
        errdefer self.deinit();

        // Edge ids seen so far (the IR requires them unique; tropecheck faults
        // on a duplicate, and a consumer keyed on edge id would mis-attribute).
        var edge_ids: std.StringHashMapUnmanaged(void) = .empty;
        // Tropes that already have a producer edge (the IR allows one each).
        var produced: std.StringHashMapUnmanaged(void) = .empty;

        var it = std.mem.splitScalar(u8, bytes, '\n');
        var lineno: usize = 0;
        while (it.next()) |raw| {
            lineno += 1;
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            // parse_numbers=false: numbers are kept as their source text, so
            // the emitter decides their spelling (emit.zig). Parsing to f64 and re-printing is
            // lossy, and is what overflowed the emitter's buffer (1e300).
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{ .parse_numbers = false }) catch
                return self.fail(lineno, "invalid JSON");
            const obj = switch (parsed) {
                .object => |o| o,
                else => return self.fail(lineno, "record is not a JSON object"),
            };
            const t = getString(obj, "t") orelse return self.fail(lineno, "missing record tag \"t\"");

            if (std.mem.eql(u8, t, "trope")) {
                const id = getString(obj, "id") orelse return self.fail(lineno, "trope: missing id");
                if (id.len == 0) return self.fail(lineno, "trope: empty id");
                const tr = Trope{
                    .id = id,
                    .quality = getString(obj, "quality") orelse return self.fail(lineno, "trope: quality must be a string (\"\" for absent)"),
                    .bearer = getString(obj, "bearer") orelse return self.fail(lineno, "trope: bearer must be a string (\"\" for absent)"),
                    .context = getString(obj, "context") orelse return self.fail(lineno, "trope: context must be a string (\"\" for absent)"),
                    .record = getString(obj, "record") orelse return self.fail(lineno, "trope: record must be a string (\"\" for absent)"),
                };
                const gop = self.tropes.getOrPut(a, id) catch return StoreError.OutOfMemory;
                if (gop.found_existing) return self.fail(lineno, "duplicate trope id");
                gop.value_ptr.* = tr;
            } else if (std.mem.eql(u8, t, "edge")) {
                const id = getString(obj, "id") orelse return self.fail(lineno, "edge: missing id");
                if (id.len == 0) return self.fail(lineno, "edge: empty id");
                const id_gop = edge_ids.getOrPut(a, id) catch return StoreError.OutOfMemory;
                if (id_gop.found_existing) return self.failOn(lineno, "duplicate edge id", id);
                const effect = getString(obj, "effect") orelse return self.fail(lineno, "edge: missing effect");
                if (!isEffect(effect)) return self.fail(lineno, "edge: effect is not one of the six writable effects");
                const inputs_v = obj.get("inputs") orelse return self.fail(lineno, "edge: missing inputs");
                const inputs_arr = switch (inputs_v) {
                    .array => |arr| arr,
                    else => return self.fail(lineno, "edge: inputs must be an array"),
                };
                if (std.mem.eql(u8, effect, "fuse")) {
                    if (inputs_arr.items.len != 2)
                        return self.failOn(lineno, "edge: fuse takes exactly 2 inputs", id);
                } else if (inputs_arr.items.len != 1) {
                    return self.failOn(lineno, "edge: a non-fuse effect takes exactly 1 input (only fuse takes 2)", id);
                }
                var inputs = a.alloc([]const u8, inputs_arr.items.len) catch return StoreError.OutOfMemory;
                for (inputs_arr.items, 0..) |iv, i| {
                    inputs[i] = switch (iv) {
                        .string => |s| s,
                        else => return self.fail(lineno, "edge: inputs must be strings"),
                    };
                }
                const is_fuse = std.mem.eql(u8, effect, "fuse");
                if (is_fuse and std.mem.eql(u8, inputs[0], inputs[1]))
                    return self.failOn(lineno, "edge: fuse takes two distinct inputs (the same trope is named twice)", id);
                const output = getString(obj, "output") orelse return self.fail(lineno, "edge: missing output");
                for (inputs) |inp| {
                    if (std.mem.eql(u8, inp, output))
                        return self.failOn(lineno, "edge: self-loop (the output is one of the edge's own inputs)", id);
                }
                const out_gop = produced.getOrPut(a, output) catch return StoreError.OutOfMemory;
                if (out_gop.found_existing)
                    return self.failOn(lineno, "edge: output trope is already produced by an earlier edge (the IR allows one producer per trope)", id);
                const grade = obj.get("grade") orelse return self.fail(lineno, "edge: missing grade");
                if (grade != .object) return self.fail(lineno, "edge: grade must be an object");
                if (!nestingWithin(grade, max_value_depth))
                    return self.failOn(lineno, "edge: grade is nested too deeply", id);
                // The effect fixes the merge tag (trope-checker's schema, if/then/else on
                // fuse): a fuse blends two tropes, so a Single there is false
                // singleness; no other effect blends, so none may claim Fused.
                const fused = if (mergeTag(grade)) |k| std.mem.eql(u8, k, "Fused") else false;
                if (is_fuse and !fused)
                    return self.failOn(lineno, "edge: fuse must carry a Fused merge (grade.merge.k)", id);
                if (!is_fuse and fused)
                    return self.failOn(lineno, "edge: only fuse may carry a Fused merge (this effect blends nothing)", id);
                const warrant_id = getString(obj, "warrant_id") orelse
                    return self.fail(lineno, "edge: missing warrant_id (a stored loss-shape is a claim; every claim needs a warrant)");
                if (warrant_id.len == 0)
                    return self.fail(lineno, "edge: empty warrant_id");
                self.edges.append(a, .{
                    .id = id,
                    .effect = effect,
                    .inputs = inputs,
                    .output = output,
                    .grade = grade,
                    .warrant_id = warrant_id,
                    .source = getString(obj, "source") orelse "",
                    .line = lineno,
                }) catch return StoreError.OutOfMemory;
            } else if (std.mem.eql(u8, t, "use_model")) {
                const id = getString(obj, "id") orelse return self.fail(lineno, "use_model: missing id");
                if (id.len == 0) return self.fail(lineno, "use_model: empty id");
                const floor = obj.get("floor") orelse return self.fail(lineno, "use_model: missing floor");
                if (floor != .object) return self.fail(lineno, "use_model: floor must be an object");
                if (!nestingWithin(floor, max_value_depth))
                    return self.failOn(lineno, "use_model: floor is nested too deeply", id);
                const gop = self.use_models.getOrPut(a, id) catch return StoreError.OutOfMemory;
                if (gop.found_existing) return self.fail(lineno, "duplicate use_model id");
                gop.value_ptr.* = .{ .id = id, .floor = floor };
            } else if (std.mem.eql(u8, t, "warrant")) {
                const id = getString(obj, "id") orelse return self.fail(lineno, "warrant: missing id");
                if (id.len == 0) return self.fail(lineno, "warrant: empty id");
                // A warrant id names one warrant. A second record under the same
                // id would leave every edge citing it ambiguous about which
                // warrant backs the claim, so it is refused like any other
                // duplicate id (trope, edge, use_model), never silently merged.
                const wgop = self.warrants.getOrPut(a, id) catch return StoreError.OutOfMemory;
                if (wgop.found_existing) return self.failOn(lineno, "duplicate warrant id", id);
            } else if (std.mem.eql(u8, t, "revocation")) {
                return self.fail(lineno, "revocation records are reserved for M2 (revoke is not implemented)");
            } else {
                return self.fail(lineno, "unknown record tag");
            }
        }

        // Referential validation (order-independent: after full replay).
        for (self.edges.items) |e| {
            for (e.inputs) |inp| {
                if (self.tropes.get(inp) == null)
                    return self.failOn(e.line, "edge references unknown input trope", e.id);
            }
            if (self.tropes.get(e.output) == null)
                return self.failOn(e.line, "edge references unknown output trope", e.id);
            if (self.warrants.get(e.warrant_id) == null)
                return self.failOn(e.line, "edge cites an unknown warrant (unwarranted loss-shape claims are refused)", e.id);
        }
        try self.checkAcyclic();
        return self;
    }

    /// Refuse a store whose edges form a cycle (arcs run input -> output).
    /// Linear time: Kahn's algorithm over the tropes. Requires every edge
    /// endpoint to be a known trope (the referential check above).
    fn checkAcyclic(self: *Store) StoreError!void {
        const gpa = self.arena.child_allocator;
        const n = self.tropes.count();
        var arcs: usize = 0;
        for (self.edges.items) |e| arcs += e.inputs.len;

        // CSR adjacency: successors of trope i are succ[start[i]..start[i+1]].
        const start = gpa.alloc(usize, n + 1) catch return StoreError.OutOfMemory;
        defer gpa.free(start);
        const succ = gpa.alloc(usize, arcs) catch return StoreError.OutOfMemory;
        defer gpa.free(succ);
        const indeg = gpa.alloc(usize, n) catch return StoreError.OutOfMemory;
        defer gpa.free(indeg);
        const queue = gpa.alloc(usize, n) catch return StoreError.OutOfMemory;
        defer gpa.free(queue);

        @memset(start, 0);
        @memset(indeg, 0);
        for (self.edges.items) |e| {
            for (e.inputs) |inp| start[self.tropes.getIndex(inp).? + 1] += 1;
            indeg[self.tropes.getIndex(e.output).?] += e.inputs.len;
        }
        for (1..n + 1) |i| start[i] += start[i - 1];
        // `fill[i]` walks start[i]..start[i+1]; reuse `queue` as the cursor.
        @memcpy(queue, start[0..n]);
        for (self.edges.items) |e| {
            const out = self.tropes.getIndex(e.output).?;
            for (e.inputs) |inp| {
                const i = self.tropes.getIndex(inp).?;
                succ[queue[i]] = out;
                queue[i] += 1;
            }
        }

        var head: usize = 0;
        var tail: usize = 0;
        for (indeg, 0..) |d, i| {
            if (d == 0) {
                queue[tail] = i;
                tail += 1;
            }
        }
        while (head < tail) : (head += 1) {
            const i = queue[head];
            for (succ[start[i]..start[i + 1]]) |o| {
                indeg[o] -= 1;
                if (indeg[o] == 0) {
                    queue[tail] = o;
                    tail += 1;
                }
            }
        }
        if (tail == n) return;

        // Tropes with indeg > 0 are on a cycle or downstream of one. Walk
        // backwards along unresolved arcs from any of them: every such trope
        // has an unresolved predecessor, so the walk must revisit a trope,
        // and the edge that closes the walk lies on a cycle. Name it.
        const pred_edge = gpa.alloc(usize, n) catch return StoreError.OutOfMemory;
        defer gpa.free(pred_edge);
        for (self.edges.items, 0..) |e, ei| {
            const out = self.tropes.getIndex(e.output).?;
            if (indeg[out] == 0) continue;
            for (e.inputs) |inp| {
                if (indeg[self.tropes.getIndex(inp).?] != 0) pred_edge[out] = ei;
            }
        }
        // Reuse `start` as the visit marks (0 = unvisited).
        @memset(start, 0);
        var cur: usize = 0;
        while (indeg[cur] == 0) cur += 1;
        while (start[cur] == 0) {
            start[cur] = 1;
            const e = self.edges.items[pred_edge[cur]];
            for (e.inputs) |inp| {
                const i = self.tropes.getIndex(inp).?;
                if (indeg[i] != 0) cur = i;
            }
        }
        // `cur` is on a cycle; report the earliest-recorded edge on it.
        var worst = self.edges.items[pred_edge[cur]];
        const stop = cur;
        while (true) {
            const e = self.edges.items[pred_edge[cur]];
            if (e.line < worst.line) worst = e;
            for (e.inputs) |inp| {
                const i = self.tropes.getIndex(inp).?;
                if (indeg[i] != 0) cur = i;
            }
            if (cur == stop) break;
        }
        return self.failOn(worst.line, "edge is on a cycle (the store must be a DAG)", worst.id);
    }

    /// The invoke slice: collect every edge on any path INTO `target_id`
    /// (reverse reachability to fixpoint). Returns edge indices in stable
    /// (file) order, plus the set of involved trope ids in first-seen order.
    pub fn pathInto(
        self: *Store,
        target_id: []const u8,
        edge_idx_out: *std.ArrayListUnmanaged(usize),
        trope_ids_out: *std.ArrayListUnmanaged([]const u8),
    ) StoreError!void {
        const a = self.arena.allocator();
        var reachable: std.StringArrayHashMapUnmanaged(void) = .empty;
        reachable.put(a, target_id, {}) catch return StoreError.OutOfMemory;
        var included = self.arena.child_allocator.alloc(bool, self.edges.items.len) catch return StoreError.OutOfMemory;
        defer self.arena.child_allocator.free(included);
        @memset(included, false);

        var changed = true;
        while (changed) {
            changed = false;
            for (self.edges.items, 0..) |e, i| {
                if (included[i]) continue;
                if (reachable.get(e.output) != null) {
                    included[i] = true;
                    changed = true;
                    for (e.inputs) |inp| {
                        reachable.put(a, inp, {}) catch return StoreError.OutOfMemory;
                    }
                }
            }
        }
        for (self.edges.items, 0..) |_, i| {
            if (included[i]) edge_idx_out.append(a, i) catch return StoreError.OutOfMemory;
        }
        // Involved tropes: every input/output of included edges, plus the target.
        var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (edge_idx_out.items) |i| {
            const e = self.edges.items[i];
            for (e.inputs) |inp| {
                const gop = seen.getOrPut(a, inp) catch return StoreError.OutOfMemory;
                if (!gop.found_existing) trope_ids_out.append(a, inp) catch return StoreError.OutOfMemory;
            }
            const gop = seen.getOrPut(a, e.output) catch return StoreError.OutOfMemory;
            if (!gop.found_existing) trope_ids_out.append(a, e.output) catch return StoreError.OutOfMemory;
        }
        const gop = seen.getOrPut(a, target_id) catch return StoreError.OutOfMemory;
        if (!gop.found_existing) trope_ids_out.append(a, target_id) catch return StoreError.OutOfMemory;
    }
};

// ---------------------------------------------------------------------------
// Unit tests (zig build test)
// ---------------------------------------------------------------------------

const t_fixture =
    \\{"t":"warrant","id":"w1","text":"editorial comparison"}
    \\{"t":"trope","id":"a","quality":"authentic language","bearer":"quoted phrase","context":"de Man / rhetoric","record":"source quotation"}
    \\{"t":"trope","id":"b","quality":"real language","bearer":"paraphrase","context":"casual gloss","record":"secondhand"}
    \\{"t":"edge","id":"e1","effect":"attenuate","inputs":["a"],"output":"b","grade":{"fate":{"quality":{"k":"Attenuated","delta":6},"bearer":{"k":"Present"},"context":{"k":"Present"},"record":{"k":"Present"}},"bond":{"k":"Intact"},"merge":{"k":"Single"}},"warrant_id":"w1"}
    \\{"t":"use_model","id":"casual-note","floor":{"fate":{"quality":{"k":"Attenuated","delta":10}}}}
;

test "replay builds indexes" {
    var diag = Diag{};
    var s = try Store.load(std.testing.allocator, t_fixture, &diag);
    defer s.deinit();
    try std.testing.expectEqual(@as(usize, 2), s.tropes.count());
    try std.testing.expectEqual(@as(usize, 1), s.edges.items.len);
    try std.testing.expectEqual(@as(usize, 1), s.use_models.count());
    try std.testing.expectEqual(@as(usize, 1), s.warrants.count());
}

test "presence projection skips empty fields" {
    var diag = Diag{};
    var s = try Store.load(std.testing.allocator,
        \\{"t":"trope","id":"x","quality":"q","bearer":"","context":"c","record":""}
    , &diag);
    defer s.deinit();
    const tr = s.tropes.get("x").?;
    var buf: [4][]const u8 = undefined;
    const present = tr.presentFields(&buf);
    try std.testing.expectEqual(@as(usize, 2), present.len);
    try std.testing.expectEqualStrings("quality", present[0]);
    try std.testing.expectEqualStrings("context", present[1]);
}

test "unwarranted edge is refused (validation)" {
    const bad =
        \\{"t":"trope","id":"a","quality":"q","bearer":"b","context":"c","record":"r"}
        \\{"t":"trope","id":"b2","quality":"q","bearer":"b","context":"c","record":"r"}
        \\{"t":"edge","id":"e1","effect":"preserve","inputs":["a"],"output":"b2","grade":{"fate":{}},"warrant_id":"missing"}
    ;
    var diag = Diag{};
    try std.testing.expectError(StoreError.Validation, Store.load(std.testing.allocator, bad, &diag));
}

test "edge without warrant_id is refused" {
    const bad =
        \\{"t":"trope","id":"a","quality":"q","bearer":"b","context":"c","record":"r"}
        \\{"t":"trope","id":"b","quality":"q","bearer":"b","context":"c","record":"r"}
        \\{"t":"edge","id":"e1","effect":"preserve","inputs":["a"],"output":"b","grade":{"fate":{}}}
    ;
    var diag = Diag{};
    try std.testing.expectError(StoreError.Validation, Store.load(std.testing.allocator, bad, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.msg, "missing warrant_id") != null);
}

test "reverse reachability collects the chain into the target" {
    const chain =
        \\{"t":"warrant","id":"w","text":""}
        \\{"t":"trope","id":"a","quality":"q","bearer":"b","context":"c","record":"r"}
        \\{"t":"trope","id":"b","quality":"q","bearer":"b","context":"c","record":"r"}
        \\{"t":"trope","id":"c","quality":"q","bearer":"b","context":"c","record":"r"}
        \\{"t":"trope","id":"lone","quality":"q","bearer":"b","context":"c","record":"r"}
        \\{"t":"trope","id":"lone2","quality":"q","bearer":"b","context":"c","record":"r"}
        \\{"t":"edge","id":"e1","effect":"preserve","inputs":["a"],"output":"b","grade":{"g":1},"warrant_id":"w"}
        \\{"t":"edge","id":"e2","effect":"attenuate","inputs":["b"],"output":"c","grade":{"g":1},"warrant_id":"w"}
        \\{"t":"edge","id":"e3","effect":"preserve","inputs":["lone"],"output":"lone2","grade":{"g":1},"warrant_id":"w"}
    ;
    var diag = Diag{};
    var s = try Store.load(std.testing.allocator, chain, &diag);
    defer s.deinit();
    var eidx: std.ArrayListUnmanaged(usize) = .empty;
    var tids: std.ArrayListUnmanaged([]const u8) = .empty;
    try s.pathInto("c", &eidx, &tids);
    try std.testing.expectEqual(@as(usize, 2), eidx.items.len); // e1,e2 not e3
    try std.testing.expectEqual(@as(usize, 3), tids.items.len); // a,b,c not lone/lone2
}

test "revocation records are reserved" {
    var diag = Diag{};
    try std.testing.expectError(StoreError.Validation, Store.load(std.testing.allocator,
        \\{"t":"revocation","id":"e1"}
    , &diag));
}

// Wire emit.zig's tests into `zig build test`: the test root is this file,
// and a file nothing references is never analysed, so its tests never ran.
test {
    _ = @import("emit.zig");
}

// --- Graph validation on load ----------------------------------------------
// Each of these stores was ACCEPTED before these checks existed, and voc then
// emitted IR that tropecheck faults on, or (arity, empty id) wrongly accepts.

const t_grade =
    \\{"fate":{"quality":{"k":"Present"},"bearer":{"k":"Present"},"context":{"k":"Present"},"record":{"k":"Present"}},"bond":{"k":"Intact"},"merge":{"k":"Single"}}
;
const t_grade_fused =
    \\{"fate":{"quality":{"k":"Present"},"bearer":{"k":"Present"},"context":{"k":"Present"},"record":{"k":"Present"}},"bond":{"k":"Intact"},"merge":{"k":"Fused","tau":"t"}}
;
const t_head =
    \\{"t":"warrant","id":"w"}
    \\{"t":"trope","id":"a","quality":"q","bearer":"b","context":"c","record":"r"}
    \\{"t":"trope","id":"b","quality":"q","bearer":"b","context":"c","record":"r"}
    \\{"t":"trope","id":"c","quality":"q","bearer":"b","context":"c","record":"r"}
    \\{"t":"trope","id":"d","quality":"q","bearer":"b","context":"c","record":"r"}
    \\
;

fn expectFault(comptime edges: []const u8, line: usize, needle: []const u8, subject: []const u8) !void {
    var diag = Diag{};
    try std.testing.expectError(StoreError.Validation, Store.load(std.testing.allocator, t_head ++ edges, &diag));
    errdefer std.debug.print("got: line {d}: {s} [{s}]\n", .{ diag.line, diag.msg, diag.subject() });
    try std.testing.expect(std.mem.indexOf(u8, diag.msg, needle) != null);
    try std.testing.expectEqual(line, diag.line);
    try std.testing.expectEqualStrings(subject, diag.subject());
}

// A fuse carries the Fused grade, every other effect the Single one: the only
// well-formed pairing.
fn edgeLine(comptime id: []const u8, comptime effect: []const u8, comptime inputs: []const u8, comptime output: []const u8) []const u8 {
    return edgeLineG(id, effect, inputs, output, if (std.mem.eql(u8, effect, "fuse")) t_grade_fused else t_grade);
}

fn edgeLineG(comptime id: []const u8, comptime effect: []const u8, comptime inputs: []const u8, comptime output: []const u8, comptime grade: []const u8) []const u8 {
    return "{\"t\":\"edge\",\"id\":\"" ++ id ++ "\",\"effect\":\"" ++ effect ++ "\",\"inputs\":" ++ inputs ++
        ",\"output\":\"" ++ output ++ "\",\"grade\":" ++ grade ++ ",\"warrant_id\":\"w\"}\n";
}

test "self-loop edge is refused" {
    try expectFault(comptime edgeLine("e1", "attenuate", "[\"a\"]", "a"), 6, "self-loop", "e1");
    // also when the output is the second input of a fuse
    try expectFault(comptime edgeLine("e1", "fuse", "[\"a\",\"b\"]", "b"), 6, "self-loop", "e1");
}

test "fuse arity: fuse takes exactly two inputs" {
    try expectFault(comptime edgeLine("e1", "fuse", "[\"a\"]", "c"), 6, "fuse takes exactly 2 inputs", "e1");
}

test "non-fuse arity: every other effect takes exactly one input" {
    inline for (.{ "preserve", "project", "collapse", "detach", "attenuate" }) |eff| {
        try expectFault(comptime edgeLine("e1", eff, "[\"a\",\"b\"]", "c"), 6, "takes exactly 1 input", "e1");
    }
}

test "fuse merge: a fuse must carry Fused, and only a fuse may" {
    // trope-checker refuses both (a964ea7); voc emitted IR for them before.
    try expectFault(comptime edgeLineG("e1", "fuse", "[\"a\",\"b\"]", "c", t_grade), 6, "fuse must carry a Fused merge", "e1");
    // a fuse with no merge at all, or a merge that is not an object, carries no Fused either
    try expectFault(comptime edgeLineG("e1", "fuse", "[\"a\",\"b\"]", "c", "{\"g\":1}"), 6, "fuse must carry a Fused merge", "e1");
    try expectFault(comptime edgeLineG("e1", "fuse", "[\"a\",\"b\"]", "c", "{\"merge\":\"Fused\"}"), 6, "fuse must carry a Fused merge", "e1");
    inline for (.{ "preserve", "project", "collapse", "detach", "attenuate" }) |eff| {
        try expectFault(comptime edgeLineG("e1", eff, "[\"a\"]", "c", t_grade_fused), 6, "only fuse may carry a Fused merge", "e1");
    }
}

test "fuse inputs: the two inputs must differ" {
    try expectFault(comptime edgeLine("e1", "fuse", "[\"a\",\"a\"]", "c"), 6, "fuse takes two distinct inputs", "e1");
}

test "well-formed fuse and a diamond are accepted" {
    var diag = Diag{};
    var s = try Store.load(std.testing.allocator, t_head ++
        comptime edgeLine("e1", "preserve", "[\"a\"]", "b") ++
            edgeLine("e2", "preserve", "[\"a\"]", "c") ++
            edgeLine("e3", "fuse", "[\"b\",\"c\"]", "d"), &diag);
    defer s.deinit();
    try std.testing.expectEqual(@as(usize, 3), s.edges.items.len);
}

test "duplicate edge id is refused" {
    try expectFault(comptime edgeLine("e1", "preserve", "[\"a\"]", "b") ++
        edgeLine("e1", "attenuate", "[\"b\"]", "c"), 7, "duplicate edge id", "e1");
}

test "duplicate warrant id is refused, naming the warrant" {
    // t_head already declares warrant "w" on line 1.
    try expectFault("{\"t\":\"warrant\",\"id\":\"w\"}\n", 6, "duplicate warrant id", "w");
    // ... also when the second record differs in its other fields
    try expectFault("{\"t\":\"warrant\",\"id\":\"w\",\"text\":\"another\"}\n", 6, "duplicate warrant id", "w");
}

test "a second, distinct warrant is accepted" {
    var diag = Diag{};
    var s = try Store.load(std.testing.allocator, t_head ++ "{\"t\":\"warrant\",\"id\":\"w2\"}\n", &diag);
    defer s.deinit();
    try std.testing.expectEqual(@as(usize, 2), s.warrants.count());
}

test "empty use_model id is refused" {
    try expectFault("{\"t\":\"use_model\",\"id\":\"\",\"floor\":{}}\n", 6, "use_model: empty id", "");
}

test "empty edge id is refused" {
    try expectFault(comptime edgeLine("", "preserve", "[\"a\"]", "b"), 6, "edge: empty id", "");
}

test "two-edge cycle is refused" {
    try expectFault(comptime edgeLine("e1", "attenuate", "[\"a\"]", "b") ++
        edgeLine("e2", "attenuate", "[\"b\"]", "a"), 6, "cycle", "e1");
}

test "longer cycle through a fuse is refused, naming an edge ON the cycle" {
    // The cycle is b->c->b (e1, then e2 fusing a in). e0 (c->d) is recorded
    // first and is downstream of the cycle but not on it; a is upstream.
    try expectFault(comptime edgeLine("e0", "preserve", "[\"c\"]", "d") ++
        edgeLine("e1", "preserve", "[\"b\"]", "c") ++
        edgeLine("e2", "fuse", "[\"a\",\"c\"]", "b"), 7, "cycle", "e1");
}

test "a trope produced by two edges is refused" {
    // The IR allows one producer per node (calculus: "duplicate producers for
    // a node" is a validation fault); tropecheck faults on the emitted document.
    try expectFault(comptime edgeLine("e1", "preserve", "[\"a\"]", "c") ++
        edgeLine("e2", "attenuate", "[\"b\"]", "c"), 7, "already produced by an earlier edge", "e2");
    // also when the second producer is a fuse
    try expectFault(comptime edgeLine("e1", "preserve", "[\"a\"]", "d") ++
        edgeLine("e2", "fuse", "[\"b\",\"c\"]", "d"), 7, "already produced by an earlier edge", "e2");
}

fn nested(comptime depth: usize) []const u8 {
    return "[" ** depth ++ "]" ** depth;
}

test "a grade or floor nested beyond the bound is refused, at the bound accepted" {
    // The grade object is level 1, "x" 's arrays are levels 2..; so
    // max_value_depth - 1 arrays is the deepest accepted value.
    const ok = "{\"t\":\"edge\",\"id\":\"e1\",\"effect\":\"preserve\",\"inputs\":[\"a\"],\"output\":\"b\",\"grade\":{\"x\":" ++
        comptime nested(max_value_depth - 1) ++ "},\"warrant_id\":\"w\"}\n";
    var diag = Diag{};
    var s = try Store.load(std.testing.allocator, t_head ++ ok, &diag);
    s.deinit();

    try expectFault("{\"t\":\"edge\",\"id\":\"e1\",\"effect\":\"preserve\",\"inputs\":[\"a\"],\"output\":\"b\",\"grade\":{\"x\":" ++
        comptime nested(max_value_depth) ++ "},\"warrant_id\":\"w\"}\n", 6, "grade is nested too deeply", "e1");
    try expectFault("{\"t\":\"use_model\",\"id\":\"u9\",\"floor\":{\"x\":{\"y\":" ++
        comptime nested(max_value_depth - 1) ++ "}}}\n", 6, "floor is nested too deeply", "u9");
}

test "referential faults carry the edge's line and id" {
    try expectFault("{\"t\":\"edge\",\"id\":\"e9\",\"effect\":\"preserve\",\"inputs\":[\"a\"],\"output\":\"b\",\"grade\":{\"g\":1},\"warrant_id\":\"nope\"}\n", 6, "unknown warrant", "e9");
}

test "a truncated diagnostic subject stays valid UTF-8" {
    const id = "x" ** 95 ++ "\u{e9}"; // 97 bytes: the cut at 96 would split the é
    const src = t_head ++ comptime edgeLine(id, "preserve", "[\"a\"]", "b") ++ edgeLine(id, "preserve", "[\"b\"]", "c");
    var diag = Diag{};
    try std.testing.expectError(StoreError.Validation, Store.load(std.testing.allocator, src, &diag));
    try std.testing.expect(std.unicode.utf8ValidateSlice(diag.subject()));
    try std.testing.expectEqualStrings("x" ** 95, diag.subject());
}
