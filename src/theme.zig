//! Agy-inspired color palette shared by the TUI (and mirrored in the Web UI).
//! Dark neutral surfaces with periwinkle accent, lavender secondary, and
//! success / warning / danger hues lifted from the Antigravity logo gradient.

pub const palette = struct {
    pub const bg = "#0F1117";
    pub const panel = "#151925";
    pub const panel2 = "#1C2231";
    pub const border = "#2B3347";
    pub const text = "#E6E9F2";
    pub const muted = "#8B93A7";
    pub const dim = "#66708A";
    pub const accent = "#5F87FF";
    pub const accent2 = "#AF87FF";
    pub const success = "#87D75F";
    pub const warning = "#D7AF5F";
    pub const danger = "#FF5F5F";
    pub const info = "#5FAFD7";
    pub const gradient = [_][]const u8{ "#FF8700", "#FF5F5F", "#D7AF5F", "#87D75F", "#5F87FF", "#AF87FF" };
};

/// 256-color SGR foreground codes approximating the truecolor palette
/// (matches how `agy` emits its own UI colors).
pub const sgr = struct {
    pub const accent = "38;5;69m";
    pub const accent_bold = "1;38;5;69m";
    pub const accent2 = "38;5;141m";
    pub const success = "1;38;5;113m";
    pub const warning = "1;38;5;179m";
    pub const danger = "38;5;203m";
    pub const info = "38;5;74m";
    pub const tool = "1;38;5;179m";
    pub const muted = "38;5;103m";
    pub const thinking = "2;3;38;5;103m";
    pub const border = "38;5;238m";
    pub const banner_bg = "48;5;236m";
};

test "theme codes are non-empty" {
    const std = @import("std");
    try std.testing.expect(sgr.accent.len > 0);
    try std.testing.expectEqual(@as(usize, 6), palette.gradient.len);
}
