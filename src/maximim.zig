const std = @import("std");
const wayland = @import("wayland");
const wl_client = wayland.client;

pub fn main() !void {
    _ = try wl_client.wl.Display.connect(null);
    std.debug.print("Hello", .{});
}
