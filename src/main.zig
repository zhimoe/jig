const std = @import("std");
const jig = @import("jig");

pub fn main(init: std.process.Init) !void {
    const code = jig.cli.run(init);
    if (code != 0) std.process.exit(code);
}
