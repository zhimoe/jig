//! Clean terminal Markdown-to-ANSI renderer for assistant responses.
//! Sanitizes raw escape/control bytes from untrusted text before emitting
//! Agy-aligned SGR sequences (headings, bold, italic, strikethrough, inline
//! code pills, fenced code blocks with diff highlighting, lists, task
//! checkboxes, blockquotes, horizontal rules, links, and tables).

const std = @import("std");
const Allocator = std.mem.Allocator;
const theme = @import("theme.zig");

const esc_reset = "\x1b[0m";

/// Strips raw escape sequences and non-printable control characters (preserving
/// tabs and printable UTF-8) so untrusted text cannot inject terminal commands.
pub fn sanitizeLine(a: Allocator, line: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, line.len);
    var i: usize = 0;
    while (i < line.len) {
        const ch = line[i];
        if (ch == 0x1b) {
            i += 1;
            if (i < line.len and line[i] == '[') {
                i += 1;
                while (i < line.len and !(line[i] >= 0x40 and line[i] <= 0x7e)) i += 1;
                if (i < line.len) i += 1;
            } else if (i < line.len and line[i] == ']') {
                i += 1;
                while (i < line.len and line[i] != 0x07) {
                    if (line[i] == 0x1b and i + 1 < line.len and line[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                    i += 1;
                }
                if (i < line.len and line[i] == 0x07) i += 1;
            }
            continue;
        }
        if (ch < 0x20 and ch != '\t') {
            i += 1;
            continue;
        }
        if (ch == 0x7f) {
            i += 1;
            continue;
        }
        try out.append(a, ch);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

const BaseStyle = enum {
    normal,
    bold_normal,
    h1,
    h2,
    h3,
    quote,
};

fn baseSgr(base: BaseStyle) []const u8 {
    return switch (base) {
        .normal => theme.sgr.text,
        .bold_normal => theme.sgr.text_bold,
        .h1 => theme.sgr.heading1,
        .h2 => theme.sgr.heading2,
        .h3 => theme.sgr.heading3,
        .quote => theme.sgr.thinking,
    };
}

fn emitSgr(a: Allocator, out: *std.ArrayList(u8), use_color: bool, code: []const u8) !void {
    if (!use_color or code.len == 0) return;
    try out.appendSlice(a, "\x1b[");
    try out.appendSlice(a, code);
}

fn emitReset(a: Allocator, out: *std.ArrayList(u8), use_color: bool) !void {
    if (!use_color) return;
    try out.appendSlice(a, esc_reset);
}

fn applyInlineState(
    a: Allocator,
    out: *std.ArrayList(u8),
    use_color: bool,
    base: BaseStyle,
    in_bold: bool,
    in_italic: bool,
    in_strike: bool,
    in_code: bool,
) !void {
    if (!use_color) return;
    try out.appendSlice(a, esc_reset);
    if (in_code) {
        try emitSgr(a, out, true, theme.sgr.code_pill);
        return;
    }
    if (in_strike) {
        try emitSgr(a, out, true, theme.sgr.strike);
        return;
    }
    try emitSgr(a, out, true, baseSgr(base));
    if (in_bold) try out.appendSlice(a, "\x1b[1m");
    if (in_italic) try out.appendSlice(a, "\x1b[3m");
}

fn isWordByte(ch: u8) bool {
    return ch >= 0x80 or std.ascii.isAlphanumeric(ch);
}

fn renderInline(a: Allocator, out: *std.ArrayList(u8), s: []const u8, base: BaseStyle, use_color: bool) !void {
    var in_bold = false;
    var in_italic = false;
    var in_strike = false;
    var in_code = false;
    try applyInlineState(a, out, use_color, base, false, false, false, false);

    var i: usize = 0;
    while (i < s.len) {
        if (in_code) {
            const next_tick = std.mem.findScalarPos(u8, s, i, '`') orelse {
                try out.appendSlice(a, s[i..]);
                break;
            };
            if (next_tick > i) try out.appendSlice(a, s[i..next_tick]);
            in_code = false;
            try applyInlineState(a, out, use_color, base, in_bold, in_italic, in_strike, false);
            i = next_tick + 1;
            continue;
        }

        const ch = s[i];
        if (ch == '`') {
            if (std.mem.findScalarPos(u8, s, i + 1, '`') != null) {
                in_code = true;
                try applyInlineState(a, out, use_color, base, in_bold, in_italic, in_strike, true);
                i += 1;
                continue;
            }
            try out.append(a, '`');
            i += 1;
            continue;
        }

        if (ch == '~' and i + 1 < s.len and s[i + 1] == '~') {
            if (!in_strike and i + 2 < s.len and s[i + 2] != ' ' and std.mem.findPos(u8, s, i + 2, "~~") != null) {
                in_strike = true;
                try applyInlineState(a, out, use_color, base, in_bold, in_italic, in_strike, false);
                i += 2;
                continue;
            } else if (in_strike and i > 0 and s[i - 1] != ' ') {
                in_strike = false;
                try applyInlineState(a, out, use_color, base, in_bold, in_italic, in_strike, false);
                i += 2;
                continue;
            }
            try out.appendSlice(a, "~~");
            i += 2;
            continue;
        }

        if (ch == '_' and i + 1 < s.len and s[i + 1] == '_') {
            if (!in_bold and i + 2 < s.len and s[i + 2] != ' ' and (i == 0 or !isWordByte(s[i - 1])) and std.mem.findPos(u8, s, i + 2, "__") != null) {
                in_bold = true;
                try applyInlineState(a, out, use_color, base, in_bold, in_italic, in_strike, false);
                i += 2;
                continue;
            } else if (in_bold and i > 0 and s[i - 1] != ' ') {
                in_bold = false;
                try applyInlineState(a, out, use_color, base, in_bold, in_italic, in_strike, false);
                i += 2;
                continue;
            }
            try out.appendSlice(a, "__");
            i += 2;
            continue;
        }

        if (ch == '*') {
            if (i + 1 < s.len and s[i + 1] == '*') {
                if (!in_bold and i + 2 < s.len and s[i + 2] != ' ') {
                    if (std.mem.findPos(u8, s, i + 2, "**") != null) {
                        in_bold = true;
                        try applyInlineState(a, out, use_color, base, in_bold, in_italic, in_strike, false);
                        i += 2;
                        continue;
                    }
                } else if (in_bold and i > 0 and s[i - 1] != ' ') {
                    in_bold = false;
                    try applyInlineState(a, out, use_color, base, in_bold, in_italic, in_strike, false);
                    i += 2;
                    continue;
                }
                try out.appendSlice(a, "**");
                i += 2;
                continue;
            }
            const opens = !in_italic and i + 1 < s.len and s[i + 1] != ' ' and (i == 0 or !isWordByte(s[i - 1])) and std.mem.findScalarPos(u8, s, i + 1, '*') != null;
            const closes = in_italic and i > 0 and s[i - 1] != ' ';
            if (opens or closes) {
                in_italic = opens;
                try applyInlineState(a, out, use_color, base, in_bold, in_italic, in_strike, false);
            } else {
                try out.append(a, '*');
            }
            i += 1;
            continue;
        }

        if (ch == '[') {
            if (parseLink(s[i..])) |link| {
                if (use_color) {
                    try out.appendSlice(a, "\x1b[4;");
                    try out.appendSlice(a, theme.sgr.info);
                }
                try out.appendSlice(a, link.label);
                if (use_color) {
                    try out.appendSlice(a, esc_reset);
                    try emitSgr(a, out, true, theme.sgr.dim_text);
                }
                try out.appendSlice(a, " (");
                try out.appendSlice(a, link.url);
                try out.append(a, ')');
                try applyInlineState(a, out, use_color, base, in_bold, in_italic, in_strike, false);
                i += link.consumed;
                continue;
            }
        }

        const next_mark = std.mem.findAnyPos(u8, s, i + 1, "`*[_~") orelse s.len;
        try out.appendSlice(a, s[i..next_mark]);
        i = next_mark;
    }
    try emitReset(a, out, use_color);
}

const ParsedLink = struct {
    label: []const u8,
    url: []const u8,
    consumed: usize,
};

fn parseLink(s: []const u8) ?ParsedLink {
    if (s.len < 5 or s[0] != '[') return null;
    const close_br = std.mem.findScalarPos(u8, s, 1, ']') orelse return null;
    if (close_br == 1 or close_br + 2 >= s.len or s[close_br + 1] != '(') return null;
    const close_par = std.mem.findScalarPos(u8, s, close_br + 2, ')') orelse return null;
    const url = s[close_br + 2 .. close_par];
    if (url.len == 0 or std.mem.findScalar(u8, url, ' ') != null) return null;
    return .{
        .label = s[1..close_br],
        .url = url,
        .consumed = close_par + 1,
    };
}

fn isHorizontalRule(trimmed: []const u8) bool {
    if (trimmed.len < 3) return false;
    const ch = trimmed[0];
    if (ch != '-' and ch != '*' and ch != '_') return false;
    var count: usize = 0;
    for (trimmed) |c| {
        if (c == ch) {
            count += 1;
        } else if (c != ' ') {
            return false;
        }
    }
    return count >= 3;
}

fn isTableSeparator(trimmed: []const u8) bool {
    if (trimmed.len < 3 or trimmed[0] != '|') return false;
    var dashes: usize = 0;
    for (trimmed) |c| {
        switch (c) {
            '-' => dashes += 1,
            '|', ':', ' ', '\t' => {},
            else => return false,
        }
    }
    return dashes >= 2;
}

fn orderedListPrefixLen(trimmed: []const u8) usize {
    var i: usize = 0;
    while (i < trimmed.len and i < 4 and std.ascii.isDigit(trimmed[i])) i += 1;
    if (i == 0 or i + 1 >= trimmed.len) return 0;
    if ((trimmed[i] == '.' or trimmed[i] == ')') and trimmed[i + 1] == ' ') return i + 2;
    return 0;
}

/// Renders Markdown into newline-separated ANSI-styled lines suitable for
/// ANSI-aware wrapping in the TUI. Caller owns the returned slice.
pub fn render(a: Allocator, raw_text: []const u8, width: usize, use_color: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, raw_text.len + raw_text.len / 3 + 64);

    // Split lines up-front so table header rows can peek at the next line.
    var raw_lines: std.ArrayList([]const u8) = .empty;
    defer raw_lines.deinit(a);
    var split_it = std.mem.splitScalar(u8, raw_text, '\n');
    while (split_it.next()) |ln| try raw_lines.append(a, std.mem.trimEnd(u8, ln, "\r"));

    const rule_width: usize = @min(@max(width, 16), 68);
    var in_fence = false;
    var is_diff_fence = false;

    for (raw_lines.items, 0..) |clean_raw, line_idx| {
        if (line_idx > 0) try out.append(a, '\n');

        const line = try sanitizeLine(a, clean_raw);
        defer a.free(line);

        const trimmed = std.mem.trimStart(u8, line, " ");
        const indent = line.len - trimmed.len;

        // Fenced code blocks.
        if (std.mem.startsWith(u8, trimmed, "```")) {
            const fence_w: usize = @min(rule_width, 56);
            if (!in_fence) {
                in_fence = true;
                const lang = std.mem.trim(u8, trimmed[3..], " \t`");
                is_diff_fence = std.mem.eql(u8, lang, "diff");
                try emitSgr(a, &out, use_color, theme.sgr.border);
                try out.appendSlice(a, "╭─");
                if (lang.len > 0) {
                    try emitReset(a, &out, use_color);
                    try out.append(a, ' ');
                    try emitSgr(a, &out, use_color, theme.sgr.code_lang);
                    try out.appendSlice(a, lang);
                    try emitReset(a, &out, use_color);
                    try out.append(a, ' ');
                    try emitSgr(a, &out, use_color, theme.sgr.border);
                    const rem = fence_w -| (lang.len + 4);
                    for (0..rem) |_| try out.appendSlice(a, "─");
                } else {
                    for (0..(fence_w -| 2)) |_| try out.appendSlice(a, "─");
                }
                try emitReset(a, &out, use_color);
            } else {
                in_fence = false;
                is_diff_fence = false;
                try emitSgr(a, &out, use_color, theme.sgr.border);
                try out.appendSlice(a, "╰");
                for (0..(fence_w -| 1)) |_| try out.appendSlice(a, "─");
                try emitReset(a, &out, use_color);
            }
            continue;
        }

        if (in_fence) {
            try emitSgr(a, &out, use_color, theme.sgr.rail);
            try out.appendSlice(a, "│ ");
            try emitReset(a, &out, use_color);
            if (is_diff_fence and line.len > 0) {
                if (line[0] == '+' and !std.mem.startsWith(u8, line, "+++")) {
                    try emitSgr(a, &out, use_color, theme.sgr.diff_add);
                } else if (line[0] == '-' and !std.mem.startsWith(u8, line, "---")) {
                    try emitSgr(a, &out, use_color, theme.sgr.diff_del);
                } else if (std.mem.startsWith(u8, line, "@@")) {
                    try emitSgr(a, &out, use_color, theme.sgr.accent2);
                } else {
                    try emitSgr(a, &out, use_color, theme.sgr.code);
                }
            } else {
                try emitSgr(a, &out, use_color, theme.sgr.code);
            }
            try out.appendSlice(a, line);
            try emitReset(a, &out, use_color);
            continue;
        }

        if (trimmed.len == 0) continue;

        // Horizontal rule.
        if (isHorizontalRule(trimmed)) {
            try emitSgr(a, &out, use_color, theme.sgr.border);
            for (0..rule_width) |_| try out.appendSlice(a, "─");
            try emitReset(a, &out, use_color);
            continue;
        }

        // Heading (# ... ######).
        if (trimmed[0] == '#') {
            var level: usize = 0;
            while (level < trimmed.len and level < 6 and trimmed[level] == '#') level += 1;
            if (level < trimmed.len and trimmed[level] == ' ') {
                const body = std.mem.trimStart(u8, trimmed[level + 1 ..], " ");
                const base: BaseStyle = switch (level) {
                    1 => .h1,
                    2 => .h2,
                    else => .h3,
                };
                try renderInline(a, &out, body, base, use_color);
                continue;
            }
        }

        // Blockquote.
        if (trimmed[0] == '>') {
            const skip: usize = if (trimmed.len > 1 and trimmed[1] == ' ') 2 else 1;
            try out.appendSlice(a, line[0..indent]);
            try emitSgr(a, &out, use_color, theme.sgr.accent2);
            try out.appendSlice(a, "▎ ");
            try emitReset(a, &out, use_color);
            try renderInline(a, &out, trimmed[skip..], .quote, use_color);
            continue;
        }

        // Markdown table separator / row.
        if (trimmed[0] == '|' and trimmed.len > 2) {
            if (isTableSeparator(trimmed)) {
                try emitSgr(a, &out, use_color, theme.sgr.border);
                for (0..@min(rule_width, trimmed.len)) |_| try out.appendSlice(a, "─");
                try emitReset(a, &out, use_color);
                continue;
            }
            const next_is_sep = (line_idx + 1 < raw_lines.items.len) and isTableSeparator(std.mem.trimStart(u8, raw_lines.items[line_idx + 1], " "));
            const cell_base: BaseStyle = if (next_is_sep) .bold_normal else .normal;
            var cell_it = std.mem.splitScalar(u8, trimmed, '|');
            var first_cell = true;
            while (cell_it.next()) |cell| {
                if (!first_cell) {
                    try emitSgr(a, &out, use_color, theme.sgr.rail);
                    try out.appendSlice(a, "│");
                    try emitReset(a, &out, use_color);
                }
                first_cell = false;
                if (cell.len > 0) try renderInline(a, &out, cell, cell_base, use_color);
            }
            continue;
        }

        // Task checkbox or unordered list bullet.
        if ((trimmed[0] == '-' or trimmed[0] == '*' or trimmed[0] == '+') and trimmed.len >= 2 and trimmed[1] == ' ') {
            try out.appendSlice(a, line[0..indent]);
            const body = trimmed[2..];
            if (std.mem.startsWith(u8, body, "[x] ") or std.mem.startsWith(u8, body, "[X] ")) {
                try emitSgr(a, &out, use_color, theme.sgr.success_plain);
                try out.appendSlice(a, "☑ ");
                try emitReset(a, &out, use_color);
                try renderInline(a, &out, body[4..], .normal, use_color);
            } else if (std.mem.startsWith(u8, body, "[ ] ")) {
                try emitSgr(a, &out, use_color, theme.sgr.dim_text);
                try out.appendSlice(a, "☐ ");
                try emitReset(a, &out, use_color);
                try renderInline(a, &out, body[4..], .normal, use_color);
            } else {
                try emitSgr(a, &out, use_color, theme.sgr.accent);
                try out.appendSlice(a, "• ");
                try emitReset(a, &out, use_color);
                try renderInline(a, &out, body, .normal, use_color);
            }
            continue;
        }

        // Ordered list item.
        const ord_len = orderedListPrefixLen(trimmed);
        if (ord_len > 0) {
            try out.appendSlice(a, line[0..indent]);
            try emitSgr(a, &out, use_color, theme.sgr.accent);
            try out.appendSlice(a, trimmed[0..ord_len]);
            try emitReset(a, &out, use_color);
            try renderInline(a, &out, trimmed[ord_len..], .normal, use_color);
            continue;
        }

        // Normal paragraph line.
        try renderInline(a, &out, line, .normal, use_color);
    }

    return out.toOwnedSlice(a);
}

test "markdown renders headings, inline styles, checkboxes, tables, and code fences" {
    const gpa = std.testing.allocator;
    const src =
        \\# Title
        \\- [x] Done with **bold**, ~~old~~, and `code`
        \\- [ ] Pending task
        \\| Col | Val |
        \\| --- | --- |
        \\| a   | 1   |
        \\```zig
        \\const x = 1;
        \\```
    ;
    const colored = try render(gpa, src, 60, true);
    defer gpa.free(colored);
    try std.testing.expect(std.mem.find(u8, colored, "Title") != null);
    try std.testing.expect(std.mem.find(u8, colored, "☑ ") != null);
    try std.testing.expect(std.mem.find(u8, colored, "☐ ") != null);
    try std.testing.expect(std.mem.find(u8, colored, "╭─") != null);
    try std.testing.expect(std.mem.find(u8, colored, "zig") != null);
    try std.testing.expect(std.mem.find(u8, colored, "│ ") != null);
    try std.testing.expect(std.mem.find(u8, colored, "╰") != null);

    const plain = try render(gpa, src, 60, false);
    defer gpa.free(plain);
    try std.testing.expect(std.mem.findScalar(u8, plain, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, plain, "Done with bold, old, and code") != null);
}

test "markdown strips injected escape sequences" {
    const gpa = std.testing.allocator;
    const raw = "hello \x1b[31mred\x1b[0m \x1b]52;c;abc\x07world";
    const clean = try sanitizeLine(gpa, raw);
    defer gpa.free(clean);
    try std.testing.expectEqualStrings("hello red world", clean);
}
