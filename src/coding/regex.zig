//! Small, linear-memory regular expression engine for grep (RE2-like subset:
//! literals, `.`, classes, anchors, groups, alternation, `* + ? {m,n}`,
//! `\d \w \s`). No backreferences. Bounded sets prevent pathological blowup.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Class = struct {
    bits: [32]u8 = @splat(0),
    negate: bool = false,

    fn add(self: *Class, c: u8) void {
        self.bits[c >> 3] |= @as(u8, 1) << @intCast(c & 7);
    }
    fn has(self: Class, c: u8) bool {
        const v = (self.bits[c >> 3] & (@as(u8, 1) << @intCast(c & 7))) != 0;
        return if (self.negate) !v else v;
    }
    fn addRange(self: *Class, lo: u8, hi: u8) void {
        var c: usize = lo;
        while (c <= hi) : (c += 1) self.add(@intCast(c));
    }
};

const Node = struct {
    kind: Kind,
    const Kind = union(enum) {
        empty,
        literal: u8,
        any,
        class: Class,
        bol,
        eol,
        word_boundary,
        not_word_boundary,
        seq: []*Node,
        alt: []*Node,
        rep: struct { child: *Node, min: usize, max: ?usize },
    };
};

const Parser = struct {
    a: Allocator,
    pat: []const u8,
    i: usize = 0,
    ci: bool,
    depth: usize = 0,
    err: bool = false,

    fn node(self: *Parser, kind: Node.Kind) !*Node {
        const n = try self.a.create(Node);
        n.* = .{ .kind = kind };
        return n;
    }

    fn fold(self: *Parser, c: u8) u8 {
        return if (self.ci) std.ascii.toLower(c) else c;
    }

    fn parseAlt(self: *Parser) Allocator.Error!*Node {
        if (self.depth > 64) {
            self.err = true;
            return self.node(.empty);
        }
        self.depth += 1;
        defer self.depth -= 1;
        var branches: std.ArrayList(*Node) = .empty;
        try branches.append(self.a, try self.parseConcat());
        while (self.i < self.pat.len and self.pat[self.i] == '|') {
            self.i += 1;
            try branches.append(self.a, try self.parseConcat());
        }
        if (branches.items.len == 1) return branches.items[0];
        return self.node(.{ .alt = try branches.toOwnedSlice(self.a) });
    }

    fn parseConcat(self: *Parser) Allocator.Error!*Node {
        var items: std.ArrayList(*Node) = .empty;
        while (self.i < self.pat.len) {
            const c = self.pat[self.i];
            if (c == ')' or c == '|') break;
            const atom = try self.parseRepeat();
            try items.append(self.a, atom);
        }
        if (items.items.len == 0) return self.node(.empty);
        if (items.items.len == 1) return items.items[0];
        return self.node(.{ .seq = try items.toOwnedSlice(self.a) });
    }

    fn parseRepeat(self: *Parser) Allocator.Error!*Node {
        var atom = try self.parseAtom();
        while (self.i < self.pat.len) {
            const c = self.pat[self.i];
            var min: usize = 0;
            var max: ?usize = null;
            if (c == '*') {
                self.i += 1;
            } else if (c == '+') {
                min = 1;
                self.i += 1;
            } else if (c == '?') {
                max = 1;
                self.i += 1;
            } else if (c == '{') {
                const save = self.i;
                self.i += 1;
                const m1 = self.parseNum();
                if (m1 == null) {
                    self.i = save;
                    break;
                }
                min = m1.?;
                if (self.i < self.pat.len and self.pat[self.i] == ',') {
                    self.i += 1;
                    if (self.i < self.pat.len and self.pat[self.i] == '}') {
                        max = null;
                    } else {
                        max = self.parseNum();
                    }
                } else max = min;
                if (self.i >= self.pat.len or self.pat[self.i] != '}' or (max != null and max.? < min) or min > 200) {
                    self.i = save;
                    break;
                }
                self.i += 1;
            } else break;
            if (self.i < self.pat.len and (self.pat[self.i] == '*' or self.pat[self.i] == '+' or self.pat[self.i] == '?')) {
                // Nested quantifiers like a** are treated as invalid.
                self.err = true;
                return atom;
            }
            atom = try self.node(.{ .rep = .{ .child = atom, .min = min, .max = max } });
        }
        return atom;
    }

    fn parseNum(self: *Parser) ?usize {
        const start = self.i;
        var n: usize = 0;
        while (self.i < self.pat.len and std.ascii.isDigit(self.pat[self.i])) {
            n = n * 10 + (self.pat[self.i] - '0');
            if (n > 10_000) return null;
            self.i += 1;
        }
        if (self.i == start) return null;
        return n;
    }

    fn parseAtom(self: *Parser) Allocator.Error!*Node {
        if (self.i >= self.pat.len) return self.node(.empty);
        const c = self.pat[self.i];
        switch (c) {
            '(' => {
                self.i += 1;
                if (self.i + 1 < self.pat.len and self.pat[self.i] == '?' and self.pat[self.i + 1] == ':') self.i += 2;
                const n = try self.parseAlt();
                if (self.i < self.pat.len and self.pat[self.i] == ')') self.i += 1 else self.err = true;
                return n;
            },
            '[' => return self.parseClass(),
            '.' => {
                self.i += 1;
                return self.node(.any);
            },
            '^' => {
                self.i += 1;
                return self.node(.bol);
            },
            '$' => {
                self.i += 1;
                return self.node(.eol);
            },
            '\\' => {
                self.i += 1;
                if (self.i >= self.pat.len) {
                    self.err = true;
                    return self.node(.empty);
                }
                const e = self.pat[self.i];
                self.i += 1;
                var cl: Class = .{};
                switch (e) {
                    'd' => return self.node(.{ .class = digitClass(false) }),
                    'D' => return self.node(.{ .class = digitClass(true) }),
                    'w' => return self.node(.{ .class = wordClass(false) }),
                    'W' => return self.node(.{ .class = wordClass(true) }),
                    's' => return self.node(.{ .class = spaceClass(false) }),
                    'S' => return self.node(.{ .class = spaceClass(true) }),
                    'b' => return self.node(.word_boundary),
                    'B' => return self.node(.not_word_boundary),
                    'n' => return self.node(.{ .literal = '\n' }),
                    't' => return self.node(.{ .literal = '\t' }),
                    'r' => return self.node(.{ .literal = '\r' }),
                    else => return self.node(.{ .literal = self.fold(e) }),
                }
                _ = &cl;
            },
            ')', '|' => return self.node(.empty),
            '+', '*', '?' => {
                // A quantifier with nothing to repeat: treat literally.
                self.i += 1;
                return self.node(.{ .literal = self.fold(c) });
            },
            else => {
                self.i += 1;
                return self.node(.{ .literal = self.fold(c) });
            },
        }
    }

    fn parseClass(self: *Parser) Allocator.Error!*Node {
        self.i += 1; // '['
        var cl: Class = .{};
        if (self.i < self.pat.len and self.pat[self.i] == '^') {
            cl.negate = true;
            self.i += 1;
        }
        var first = true;
        while (self.i < self.pat.len) {
            const c = self.pat[self.i];
            if (c == ']' and !first) {
                self.i += 1;
                return self.node(.{ .class = cl });
            }
            first = false;
            var lo: u8 = undefined;
            if (c == '\\' and self.i + 1 < self.pat.len) {
                const e = self.pat[self.i + 1];
                self.i += 2;
                switch (e) {
                    'd' => {
                        var k: usize = '0';
                        while (k <= '9') : (k += 1) cl.add(@intCast(k));
                        continue;
                    },
                    'w' => {
                        addWord(&cl);
                        continue;
                    },
                    's' => {
                        addSpace(&cl);
                        continue;
                    },
                    'n' => lo = '\n',
                    't' => lo = '\t',
                    'r' => lo = '\r',
                    else => lo = e,
                }
            } else {
                self.i += 1;
                lo = c;
            }
            var hi = lo;
            if (self.i + 1 < self.pat.len and self.pat[self.i] == '-' and self.pat[self.i + 1] != ']') {
                self.i += 1;
                hi = self.pat[self.i];
                if (hi == '\\' and self.i + 1 < self.pat.len) {
                    self.i += 1;
                    hi = self.pat[self.i];
                }
                self.i += 1;
            }
            if (self.ci) {
                var k: usize = std.ascii.toLower(lo);
                const h = std.ascii.toLower(hi);
                while (k <= h) : (k += 1) {
                    cl.add(@intCast(k));
                    cl.add(std.ascii.toUpper(@intCast(k)));
                }
                var k2: usize = lo;
                while (k2 <= hi) : (k2 += 1) cl.add(@intCast(k2));
            } else {
                if (lo <= hi) cl.addRange(lo, hi) else {
                    self.err = true;
                    cl.add(lo);
                    cl.add(hi);
                }
            }
        }
        self.err = true; // missing ']'
        return self.node(.{ .class = cl });
    }
};

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn digitClass(neg: bool) Class {
    var c: Class = .{ .negate = neg };
    var k: usize = '0';
    while (k <= '9') : (k += 1) c.add(@intCast(k));
    return c;
}
fn wordClass(neg: bool) Class {
    var c: Class = .{ .negate = neg };
    addWord(&c);
    return c;
}
fn spaceClass(neg: bool) Class {
    var c: Class = .{ .negate = neg };
    addSpace(&c);
    return c;
}
fn addWord(c: *Class) void {
    c.addRange('a', 'z');
    c.addRange('A', 'Z');
    c.addRange('0', '9');
    c.add('_');
}
fn addSpace(c: *Class) void {
    c.add(' ');
    c.add('\t');
    c.add('\r');
    c.add('\n');
    c.add(0x0b);
    c.add(0x0c);
}

pub const Pattern = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    root: *Node,
    ci: bool,
    anchored_start: bool = false,

    pub fn compile(gpa: Allocator, pat: []const u8, case_insensitive: bool) error{ InvalidPattern, OutOfMemory }!Pattern {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        var p: Parser = .{ .a = arena.allocator(), .pat = pat, .ci = case_insensitive };
        // An empty pattern matches everything.
        const root = if (pat.len == 0) try p.node(.empty) else try p.parseAlt();
        if (p.err or p.i < pat.len) return error.InvalidPattern;
        const anchored = pat.len > 0 and pat[0] == '^';
        return .{ .gpa = gpa, .arena = arena, .root = root, .ci = case_insensitive, .anchored_start = anchored };
    }

    pub fn deinit(self: *Pattern) void {
        self.arena.deinit();
    }

    fn fold(self: Pattern, c: u8) u8 {
        return if (self.ci) std.ascii.toLower(c) else c;
    }

    const Ends = std.ArrayList(usize);

    fn pushUnique(out: *Ends, a: Allocator, pos: usize) !void {
        if (out.items.len >= 1024) return;
        for (out.items) |e| if (e == pos) return;
        try out.append(a, pos);
    }

    fn collect(self: Pattern, node: *const Node, text: []const u8, pos: usize, out: *Ends, a: Allocator, steps: *usize) !void {
        if (steps.* > 200_000 or out.items.len >= 1024) return;
        steps.* += 1;
        switch (node.kind) {
            .empty => try pushUnique(out, a, pos),
            .literal => |c| {
                if (pos < text.len and self.fold(text[pos]) == c) try pushUnique(out, a, pos + 1);
            },
            .any => {
                if (pos < text.len and text[pos] != '\n') try pushUnique(out, a, pos + 1);
            },
            .class => |cl| {
                if (pos < text.len) {
                    const c = text[pos];
                    const ok = cl.has(c) or (self.ci and (cl.has(std.ascii.toLower(c)) or cl.has(std.ascii.toUpper(c))));
                    if (ok) try pushUnique(out, a, pos + 1);
                }
            },
            .bol => if (pos == 0) try pushUnique(out, a, pos),
            .eol => if (pos == text.len) try pushUnique(out, a, pos),
            .word_boundary => {
                const before = pos > 0 and isWord(text[pos - 1]);
                const after = pos < text.len and isWord(text[pos]);
                if (before != after) try pushUnique(out, a, pos);
            },
            .not_word_boundary => {
                const before = pos > 0 and isWord(text[pos - 1]);
                const after = pos < text.len and isWord(text[pos]);
                if (before == after) try pushUnique(out, a, pos);
            },
            .seq => |items| {
                var cur: Ends = .empty;
                defer cur.deinit(a);
                try cur.append(a, pos);
                for (items) |child| {
                    var next: Ends = .empty;
                    defer next.deinit(a);
                    for (cur.items) |p| try self.collect(child, text, p, &next, a, steps);
                    cur.deinit(a);
                    cur = next;
                    next = .empty;
                    if (cur.items.len == 0) return;
                }
                for (cur.items) |p| try pushUnique(out, a, p);
            },
            .alt => |branches| {
                for (branches) |b| try self.collect(b, text, pos, out, a, steps);
            },
            .rep => |r| {
                var frontier: Ends = .empty;
                defer frontier.deinit(a);
                try frontier.append(a, pos);
                var seen: Ends = .empty;
                defer seen.deinit(a);
                var count: usize = 0;
                const limit: usize = if (r.max) |m| m else text.len - pos + 2;
                while (true) {
                    if (count >= r.min) {
                        for (frontier.items) |p| try pushUnique(out, a, p);
                    }
                    if (count >= limit) break;
                    var next: Ends = .empty;
                    defer next.deinit(a);
                    for (frontier.items) |p| {
                        var one: Ends = .empty;
                        defer one.deinit(a);
                        try self.collect(r.child, text, p, &one, a, steps);
                        for (one.items) |q| {
                            if (q == p) continue; // empty iteration does not advance
                            var dup = false;
                            for (seen.items) |s| if (s == q) {
                                dup = true;
                                break;
                            };
                            if (!dup) try pushUnique(&next, a, q);
                        }
                    }
                    if (next.items.len == 0) break;
                    for (next.items) |q| try seen.append(a, q);
                    frontier.deinit(a);
                    frontier = next;
                    next = .empty;
                    count += 1;
                }
            },
        }
    }

    pub const Match = struct { start: usize, end: usize };

    /// Finds the leftmost match; returns its byte range in `text`.
    pub fn find(self: Pattern, text: []const u8) ?Match {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var start: usize = 0;
        while (start <= text.len) : (start += 1) {
            if (self.anchored_start and start > 0) break;
            var steps: usize = 0;
            var ends: Ends = .empty;
            self.collect(self.root, text, start, &ends, a, &steps) catch return null;
            if (ends.items.len > 0) {
                // Greedy semantics: pick the farthest end for the leftmost start.
                var best = ends.items[0];
                for (ends.items) |e| if (e > best) {
                    best = e;
                };
                return .{ .start = start, .end = best };
            }
        }
        return null;
    }

    pub fn matches(self: Pattern, text: []const u8) bool {
        return self.find(text) != null;
    }

    /// Finds all non-overlapping matches (for highlighting/replacement).
    pub fn findAll(self: Pattern, a: Allocator, text: []const u8) ![]Match {
        var out: std.ArrayList(Match) = .empty;
        var pos: usize = 0;
        while (pos <= text.len) {
            const m = self.find(text[pos..]) orelse break;
            try out.append(a, .{ .start = pos + m.start, .end = pos + m.end });
            pos = if (m.end > m.start) pos + m.end else pos + m.start + 1;
        }
        return out.toOwnedSlice(a);
    }
};

test "regex basics" {
    const gpa = std.testing.allocator;
    {
        var p = try Pattern.compile(gpa, "foo|bar", false);
        defer p.deinit();
        try std.testing.expect(p.matches("xxbarxx"));
        try std.testing.expect(!p.matches("baz"));
    }
    {
        var p = try Pattern.compile(gpa, "a+b*c?", false);
        defer p.deinit();
        try std.testing.expect(p.matches("aaab"));
        try std.testing.expect(p.matches("ac"));
        try std.testing.expect(!p.matches("b"));
    }
    {
        var p = try Pattern.compile(gpa, "[0-9]{2,4}-[a-z]+", false);
        defer p.deinit();
        try std.testing.expect(p.matches("x 123-abc y"));
        try std.testing.expect(!p.matches("1-abc"));
    }
    {
        var p = try Pattern.compile(gpa, "^(\\d+)\\.\\w+$", false);
        defer p.deinit();
        try std.testing.expect(p.matches("42.hello_1"));
        try std.testing.expect(!p.matches("x 42.hello"));
    }
    {
        var p = try Pattern.compile(gpa, "def\\s+foo", true);
        defer p.deinit();
        try std.testing.expect(p.matches("DEF   Foo(x)"));
    }
    // tb-regex-log style: last date on a line containing an IPv4 address.
    {
        var p = try Pattern.compile(gpa, "\\b(?:19|20)\\d{2}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12]\\d|3[01])\\b", false);
        defer p.deinit();
        const m = p.find("2024-01-01 start then 2024-02-03 end").?;
        try std.testing.expectEqualStrings("2024-01-01", "2024-01-01 start then 2024-02-03 end"[m.start..m.end]);
    }
}

test "regex findAll returns ordered non-overlapping matches" {
    const gpa = std.testing.allocator;
    var p = try Pattern.compile(gpa, "[0-9]+", false);
    defer p.deinit();
    const all = try p.findAll(gpa, "a12b345c6");
    defer gpa.free(all);
    try std.testing.expectEqual(@as(usize, 3), all.len);
    try std.testing.expectEqualStrings("12", "a12b345c6"[all[0].start..all[0].end]);
    try std.testing.expectEqualStrings("345", "a12b345c6"[all[1].start..all[1].end]);
    try std.testing.expectEqualStrings("6", "a12b345c6"[all[2].start..all[2].end]);
}

test "property regex: matches stay in bounds and findAll is ordered" {
    const prop = @import("../support/proptest.zig");
    const gpa = std.testing.allocator;
    const tokens = [_][]const u8{ "a", "b", "c", ".", "*", "+", "?", "|", "(", ")", "[a-c]", "^", "$", "\\d", "\\s" };
    const seeds = [_]u64{ 3, 17, 4096 };
    for (seeds) |s0| {
        var rng = prop.Rng.init(s0);
        for (0..120) |_| {
            var pat: std.ArrayList(u8) = .empty;
            defer pat.deinit(gpa);
            const n_tok = rng.below(6);
            for (0..n_tok) |_| try pat.appendSlice(gpa, tokens[rng.below(tokens.len)]);
            var p = Pattern.compile(gpa, pat.items, false) catch |err| switch (err) {
                error.InvalidPattern => continue,
                error.OutOfMemory => return err,
            };
            defer p.deinit();
            var text_buf: [24]u8 = undefined;
            const tlen = rng.below(text_buf.len + 1);
            rng.fill(text_buf[0..tlen], "abc123 \n");
            const text = text_buf[0..tlen];
            const first = p.find(text);
            if (first) |m| {
                try std.testing.expect(m.start <= m.end and m.end <= text.len);
            }
            const all = try p.findAll(gpa, text);
            defer gpa.free(all);
            var prev: usize = 0;
            for (all) |m| {
                try std.testing.expect(m.start <= m.end and m.end <= text.len);
                try std.testing.expect(m.start >= prev);
                prev = m.end;
            }
            if (first) |m| {
                try std.testing.expect(all.len > 0);
                try std.testing.expectEqual(m.start, all[0].start);
            } else {
                try std.testing.expectEqual(@as(usize, 0), all.len);
            }
        }
    }
}
