const std = @import("std");

const xkb = @import("xkbcommon");

const wl_client = @import("wayland").client;
const river = wl_client.river;

const State = @import("maximim.zig").State;
const oom = @import("maximim.zig").oom;

pub const Action = enum {
    focus_left,
    focus_right,
    spawn_foot,
    close_window,
};

const keybinding_count = @typeInfo(Action).@"enum".fields.len;

const Binding = struct {
    keysym: xkb.Keysym,
    modifiers: river.SeatV1.Modifiers,
};

const default_bindings: std.EnumArray(Action, Binding) = .init(.{
    .focus_left = .{ .keysym = .h, .modifiers = .{ .shift = true } },
    .focus_right = .{ .keysym = .l, .modifiers = .{ .shift = true } },
    .spawn_foot = .{ .keysym = .Return, .modifiers = .{ .shift = true } },
    .close_window = .{ .keysym = .q, .modifiers = .{ .shift = true } },
});

pub const Keybinding = struct {
    action: Action,
    state: *State,
};

pub const SeatBindings = struct {
    bindings: std.EnumArray(Action, *river.XkbBindingV1),
};

pub const Manager = struct {
    keybindings: std.EnumArray(Action, Keybinding),

    const Self = @This();
    fn keybindings_init(state: *State) std.EnumArray(Action, Keybinding) {
        var bindings: std.EnumArray(Action, Keybinding) = .initUndefined();

        var iter = bindings.iterator();
        while (iter.next()) |binding| {
            binding.value.* = .{
                .action = binding.key,
                .state = state,
            };
        }

        return bindings;
    }

    pub fn init(state: *State) Self {
        const self = Self{
            .keybindings = keybindings_init(state),
        };
        return self;
    }

    pub fn enable_for_seat(
        self: *Self,
        seat: *river.SeatV1,
        state: *State,
        keybinding_listener: fn (*river.XkbBindingV1, river.XkbBindingV1.Event, *Keybinding) void,
    ) SeatBindings {
        var bindings: SeatBindings = .{ .bindings = .initUndefined() };

        var iter = bindings.bindings.iterator();
        while (iter.next()) |binding| {
            const default = default_bindings.get(binding.key);
            binding.value.* = state.xkb_bindings.getXkbBinding(
                seat,
                @intFromEnum(default.keysym),
                default.modifiers,
            ) catch |err| oom(err);
            binding.value.*.setListener(*Keybinding, keybinding_listener, self.keybindings.getPtr(binding.key));
            binding.value.*.enable();
        }

        return bindings;
    }
};
