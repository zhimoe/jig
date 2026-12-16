//! Reusable terminal ANSI width, truncation, padding, SGR styling, and
//! ANSI-preserving word-wrapping primitives. Pure TUI toolkit module with
//! zero dependency on agent, coding, or provider layers.

const std = @import("std");
const Allocator = std.mem.Allocator;
const util = @import("../support/util.zig");

pub const esc_reset = "\x1b[0m";

pub fn cellWidth(cp: u21) usize {
    if (cp == 0) return 0;
    if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return 0;
    // Combining marks and zero-width joiners.
    if ((cp >= 0x300 and cp <= 0x36f) or cp == 0x200d or (cp >= 0xfe00 and cp <= 0xfe0f)) return 0;
    // Common wide East Asian ranges (CJK, Hangul, emoji).
    if ((cp >= 0x1100 and cp <= 0x115f) or (cp >= 0x2e80 and cp <= 0xa4cf and cp != 0x303f) or
        (cp >= 0xac00 and cp <= 0xd7a3) or (cp >= 0xf900 and cp <= 0xfaff) or
        (cp >= 0xfe30 and cp <= 0xfe6f) or (cp >= 0xff00 and cp <= 0xff60) or
        (cp >= 0xffe0 and cp <= 0xffe6) or (cp >= 0x1f300 and cp <= 0x1faff) or
        (cp >= 0x20000 and cp <= 0x3fffd)) return 2;
    return 1;
}

pub fn csiLen(s: []const u8, pos: usize) usize {
    if (pos + 1 >= s.len or s[pos] != 0x1b or s[pos + 1] != '[') return 0;
    var i = pos + 2;
    while (i < s.len and !(s[i] >= 0x40 and s[i] <= 0x7e)) i += 1;
    if (i < s.len) return (i - pos) + 1;
    return s.len - pos;
}

pub fn visibleWidth(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            const cl = csiLen(s, i);
            i += if (cl > 0) cl else 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + len, s.len);
        const cp: u21 = if (len > 1 and end == i + len) (util.decodeUtf8(s[i..end]) catch 0xfffd) else s[i];
        w += cellWidth(cp);
        i = end;
    }
    return w;
}

pub fn truncateVisible(a: Allocator, s: []const u8, max: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var w: usize = 0;
    var i: usize = 0;
    var saw_ansi = false;
    var truncated = false;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            const cl = csiLen(s, i);
            if (cl > 0) {
                try out.appendSlice(a, s[i .. i + cl]);
                saw_ansi = true;
                i += cl;
            } else {
                i += 1;
            }
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + len, s.len);
        const cp: u21 = if (len > 1 and end == i + len) (util.decodeUtf8(s[i..end]) catch 0xfffd) else s[i];
        const cw = cellWidth(cp);
        if (w + cw > max) {
            truncated = true;
            break;
        }
        try out.appendSlice(a, s[i..end]);
        w += cw;
        i = end;
    }
    if (saw_ansi and truncated) try out.appendSlice(a, esc_reset);
    return out.toOwnedSlice(a);
}

pub fn fitLine(a: Allocator, s: []const u8, max: usize) ![]const u8 {
    if (visibleWidth(s) <= max) return s;
    if (max <= 1) return truncateVisible(a, s, max);
    const head = try truncateVisible(a, s, max - 1);
    return a.print("{s}…", .{head});
}

pub fn padRight(a: Allocator, s: []const u8, width: usize) ![]u8 {
    const vw = visibleWidth(s);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, s);
    if (vw < width) try out.appendNTimes(a, ' ', width - vw);
    return out.toOwnedSlice(a);
}

pub fn sgr(color: bool, code: []const u8) []const u8 {
    if (!color or code.len == 0) return "";
    return code;
}

pub fn cwrap(a: Allocator, color: bool, code: []const u8, text: []const u8) []const u8 {
    if (!color or code.len == 0) return text;
    return a.print("\x1b[{s}{s}\x1b[0m", .{ code, text }) catch text;
}

/// Wraps ANSI-styled text into screen lines, preserving active SGR state across
/// wrapped continuations and breaking cleanly at word boundaries when possible.
pub fn pushWrappedAnsi(
    a: Allocator,
    out: *std.ArrayList([]const u8),
    text: []const u8,
    width: usize,
    first_prefix: []const u8,
    cont_prefix: []const u8,
    line_suffix: []const u8,
) !void {
    const w = @max(width, 12);
    const first_pw = visibleWidth(first_prefix);
    const cont_pw = visibleWidth(cont_prefix);

    var line_it = std.mem.splitScalar(u8, text, '\n');
    var first_para_line = true;
    while (line_it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const prefix = if (first_para_line) first_prefix else cont_prefix;
        const pw = if (first_para_line) first_pw else cont_pw;
        first_para_line = false;

        if (line.len == 0) {
            if (line_suffix.len > 0) {
                try out.append(a, try a.print("{s}{s}", .{ prefix, line_suffix }));
            } else {
                try out.append(a, try a.dupe(u8, prefix));
            }
            continue;
        }

        var buf: std.ArrayList(u8) = .empty;
        var active_sgr: [64]u8 = undefined;
        var active_len: usize = 0;

        try buf.appendSlice(a, prefix);
        var col: usize = pw;
        var pos: usize = 0;
        var last_break_buf: usize = 0;
        var last_break_pos: usize = 0;
        var last_break_col: usize = 0;
        var last_break_sgr: [64]u8 = undefined;
        var last_break_sgr_len: usize = 0;

        while (pos < line.len) {
            if (line[pos] == 0x1b) {
                const cl = csiLen(line, pos);
                if (cl > 0) {
                    const seq = line[pos .. pos + cl];
                    try buf.appendSlice(a, seq);
                    if (seq[seq.len - 1] == 'm') {
                        if (std.mem.eql(u8, seq, "\x1b[0m") or std.mem.eql(u8, seq, "\x1b[m")) {
                            active_len = 0;
                        } else if (active_len + seq.len <= active_sgr.len) {
                            @memcpy(active_sgr[active_len..][0..seq.len], seq);
                            active_len += seq.len;
                        } else if (seq.len <= active_sgr.len) {
                            @memcpy(active_sgr[0..seq.len], seq);
                            active_len = seq.len;
                        }
                    }
                    pos += cl;
                } else {
                    pos += 1;
                }
                continue;
            }

            if (line[pos] == '\t') {
                const spaces = 4 - (col % 4);
                if (col + spaces > w and col > pw) {
                    if (active_len > 0) try buf.appendSlice(a, esc_reset);
                    if (line_suffix.len > 0) try buf.appendSlice(a, line_suffix);
                    try out.append(a, try buf.toOwnedSlice(a));
                    buf = .empty;
                    try buf.appendSlice(a, cont_prefix);
                    if (active_len > 0) try buf.appendSlice(a, active_sgr[0..active_len]);
                    col = cont_pw;
                    last_break_buf = 0;
                } else {
                    try buf.appendNTimes(a, ' ', spaces);
                    col += spaces;
                }
                pos += 1;
                continue;
            }

            const len = std.unicode.utf8ByteSequenceLength(line[pos]) catch 1;
            const end = @min(pos + len, line.len);
            const cp: u21 = if (len > 1 and end == pos + len) (util.decodeUtf8(line[pos..end]) catch 0xfffd) else line[pos];
            const cw = cellWidth(cp);

            if (col + cw > w and col > pw) {
                const min_break_col = pw + (w -| pw) / 3;
                if (last_break_buf > 0 and last_break_col >= min_break_col) {
                    buf.shrinkRetainingCapacity(last_break_buf);
                    if (last_break_sgr_len > 0) try buf.appendSlice(a, esc_reset);
                    if (line_suffix.len > 0) try buf.appendSlice(a, line_suffix);
                    try out.append(a, try buf.toOwnedSlice(a));
                    buf = .empty;
                    try buf.appendSlice(a, cont_prefix);
                    if (last_break_sgr_len > 0) try buf.appendSlice(a, last_break_sgr[0..last_break_sgr_len]);
                    @memcpy(active_sgr[0..last_break_sgr_len], last_break_sgr[0..last_break_sgr_len]);
                    active_len = last_break_sgr_len;
                    col = cont_pw;
                    pos = last_break_pos;
                    last_break_buf = 0;
                    continue;
                }
                if (active_len > 0) try buf.appendSlice(a, esc_reset);
                if (line_suffix.len > 0) try buf.appendSlice(a, line_suffix);
                try out.append(a, try buf.toOwnedSlice(a));
                buf = .empty;
                try buf.appendSlice(a, cont_prefix);
                if (active_len > 0) try buf.appendSlice(a, active_sgr[0..active_len]);
                col = cont_pw;
                last_break_buf = 0;
            }

            if (cp == ' ') {
                last_break_buf = buf.items.len;
                last_break_pos = end;
                last_break_col = col;
                @memcpy(last_break_sgr[0..active_len], active_sgr[0..active_len]);
                last_break_sgr_len = active_len;
            }

            try buf.appendSlice(a, line[pos..end]);
            col += cw;
            pos = end;
        }
        if (active_len > 0) try buf.appendSlice(a, esc_reset);
        if (line_suffix.len > 0) try buf.appendSlice(a, line_suffix);
        try out.append(a, try buf.toOwnedSlice(a));
    }
}

/// Plain text wrapping used for composer editing and cursor coordinate math.
pub fn pushWrappedPlain(a: Allocator, out: *std.ArrayList([]const u8), text: []const u8, width: usize, first_prefix: []const u8, cont_prefix: []const u8) !void {
    const w = @max(width, 8);
    const first_pw = visibleWidth(first_prefix);
    const cont_pw = visibleWidth(cont_prefix);
    var line_it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (line_it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const prefix = if (first) first_prefix else cont_prefix;
        const pw = if (first) first_pw else cont_pw;
        first = false;
        if (line.len == 0) {
            try out.append(a, try a.dupe(u8, prefix));
            continue;
        }
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(a, prefix);
        var col: usize = pw;
        var pos: usize = 0;
        while (pos < line.len) {
            if (line[pos] == '\t') {
                const spaces = 4 - (col % 4);
                try buf.appendNTimes(a, ' ', spaces);
                col += spaces;
                pos += 1;
                continue;
            }
            const len = std.unicode.utf8ByteSequenceLength(line[pos]) catch 1;
            const end = @min(pos + len, line.len);
            const cp: u21 = if (len > 1 and end == pos + len) (util.decodeUtf8(line[pos..end]) catch 0xfffd) else line[pos];
            const cw = cellWidth(cp);
            if (col + cw > w and col > pw) {
                try out.append(a, try buf.toOwnedSlice(a));
                buf = .empty;
                try buf.appendSlice(a, cont_prefix);
                col = cont_pw;
            }
            try buf.appendSlice(a, line[pos..end]);
            col += cw;
            pos = end;
        }
        try out.append(a, try buf.toOwnedSlice(a));
    }
}

/// Extracts selected terminal cells as plain text (`paint = false`), or
/// highlights them (`paint = true`) while preserving surrounding SGR styling.
/// `first` and `past` are 0-based inclusive/exclusive display columns.
pub fn selectScreenCells(
    a: Allocator,
    line: []const u8,
    first: usize,
    past: usize,
    paint: bool,
    color: bool,
    selection_sgr: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    var sel_seq_buf: [64]u8 = undefined;
    const sel_seq: []const u8 = if (color and selection_sgr.len > 0)
        (std.mem.print(&sel_seq_buf, "\x1b[{s}", .{selection_sgr}) catch "\x1b[7m")
    else
        "\x1b[7m";

    var styles: std.ArrayList(u8) = .empty;
    defer styles.deinit(a);

    var i: usize = 0;
    var col: usize = 0;
    var selected = false;

    while (i < line.len) {
        if (line[i] == 0x1b) {
            const cl = csiLen(line, i);
            const end = if (cl > 0) i + cl else i + 1;
            if (paint and cl > 0) {
                const seq = line[i..end];
                try out.appendSlice(a, seq);
                if (seq[seq.len - 1] == 'm') {
                    if (std.mem.eql(u8, seq, "\x1b[0m") or std.mem.eql(u8, seq, "\x1b[m")) {
                        styles.clearRetainingCapacity();
                    } else if (styles.items.len + seq.len <= 256) {
                        try styles.appendSlice(a, seq);
                    }
                    if (selected) try out.appendSlice(a, sel_seq);
                }
            }
            i = end;
            continue;
        }

        const len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        const end = @min(i + len, line.len);
        const cp: u21 = if (len > 1 and end == i + len) (util.decodeUtf8(line[i..end]) catch 0xfffd) else line[i];
        const cw = cellWidth(cp);
        if (cw > 0) {
            const inside = col < past and col + cw > first;
            if (paint and selected != inside) {
                if (inside) {
                    try out.appendSlice(a, sel_seq);
                } else {
                    try out.appendSlice(a, esc_reset);
                    try out.appendSlice(a, styles.items);
                }
            }
            selected = inside;
        }
        if (paint or selected) {
            try out.appendSlice(a, line[i..end]);
        }
        col += cw;
        i = end;
    }

    if (paint and selected) {
        try out.appendSlice(a, esc_reset);
    }
    return out.toOwnedSlice(a);
}

test "visibleWidth ignores ANSI CSI sequences and handles wide chars" {
    try std.testing.expectEqual(@as(usize, 5), visibleWidth("\x1b[1;38;5;69mhello\x1b[0m"));
    try std.testing.expectEqual(@as(usize, 4), visibleWidth("你好"));
    try std.testing.expectEqual(@as(usize, 7), visibleWidth("\x1b[36m◈ jig\x1b[0m!!"));
}

test "truncateVisible respects max width and resets ANSI" {
    const gpa = std.testing.allocator;
    const t = try truncateVisible(gpa, "\x1b[1;38;5;69mabcdef\x1b[0m", 3);
    defer gpa.free(t);
    try std.testing.expectEqual(@as(usize, 3), visibleWidth(t));
    try std.testing.expect(std.mem.endsWith(u8, t, "\x1b[0m"));
}

test "selectScreenCells extracts plain text and paints highlight across ANSI and wide chars" {
    const gpa = std.testing.allocator;
    const line = "\x1b[38;5;69mhello 你好 world\x1b[0m";

    const extracted = try selectScreenCells(gpa, line, 6, 10, false, true, "7m");
    defer gpa.free(extracted);
    try std.testing.expectEqualStrings("你好", extracted);

    const painted = try selectScreenCells(gpa, line, 6, 10, true, true, "22;27;38;5;255;48;5;60m");
    defer gpa.free(painted);
    try std.testing.expectEqual(visibleWidth(line), visibleWidth(painted));
    try std.testing.expect(std.mem.find(u8, painted, "\x1b[22;27;38;5;255;48;5;60m你好") != null);
    try std.testing.expect(std.mem.find(u8, painted, "\x1b[0m\x1b[38;5;69m world") != null);
}
