const std = @import("std");
const log = std.log;
const mem = std.mem;

const wayland = @import("wayland");
const wl_client = wayland.client;
const wl = wl_client.wl;
const river = wl_client.river;

const xkb = @import("xkbcommon");

const HandleArray = @import("handle_array.zig").HandleArray;
const Handle = @import("handle_array.zig").Handle;

const keybindings = @import("keybindings.zig");

// To summarize, the main loop of this protocol is as follows:
//
// 1. The server sends events indicating all changes since the last manage sequence followed by the manage_start event.
// 2. The client sends requests modifying window management state or rendering state (as defined above) followed by the manage_finish request.
// 3. The server sends new state to windows and waits for responses.
// 4. The server sends new window dimensions to the client followed by the render_start event.
// 5. The client sends requests modifying rendering state (as defined above) followed by the render_finish request.
// 6. If window dimensions change, loop back to step 4. If state that requires a manage sequence changes or if the client makes a manage_dirty request, loop back to step 1.

const DLLNode = std.DoublyLinkedList.Node;

const Vec2 = struct {
    x: i32 = 0,
    y: i32 = 0,
};

const LayoutNode = struct {
    node: DLLNode = .{},
    window: WindowHandle = .invalid,
    size: Vec2 = .{},
};

const Layout = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    root: std.DoublyLinkedList = .{},
    free: std.DoublyLinkedList = .{},

    const Self = @This();

    pub fn create_node(self: *Self) *LayoutNode {
        if (self.free.first) |free| {
            self.free.remove(free);

            const node: *LayoutNode = @fieldParentPtr("node", free);
            node.* = .{};
            return node;
        }

        const node = self.arena.allocator()
            .create(LayoutNode) catch |err| oom(err);
        node.* = .{};
        return node;
    }
};

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    log.err(format, args);
    std.process.exit(1);
}

pub fn oom(err: anyerror) noreturn {
    fatal("OOM: {}", .{err});
}

fn fatal_scoped(scope: anytype, comptime format: []const u8, args: anytype) noreturn {
    scope.err(format, args);
    std.process.exit(1);
}

const ManagementOperation = union(enum) {
    window_propose_dimensions: struct {
        window: WindowHandle,
        width: i32,
        height: i32,
    },
    seat_focus_window: struct {
        seat: SeatHandle,
        window: WindowHandle,
    },
    seat_enable_keybindings: struct {
        seat: SeatHandle,
    },
};

const Globals = struct {
    window_manager: ?*river.WindowManagerV1,
    xkb_bindings: ?*river.XkbBindingsV1,
};

const Window = struct {
    state: *State,
    river_window: *river.WindowV1,
    river_node: *river.NodeV1,

    layout_node: *LayoutNode,

    handle: WindowHandle = .invalid,
};

const Seat = struct {
    node: DLLNode = .{},
    state: *State,
    river_seat: *river.SeatV1,
    bindings: ?keybindings.SeatBindings = null,

    handle: SeatHandle = .invalid,
};

const Output = struct {
    node: DLLNode = .{},

    state: *State,
    river_output: *river.OutputV1,

    width: i32 = 0,
    height: i32 = 0,

    handle: OutputHandle = .invalid,
};

fn StateHandle(comptime H: type) type {
    return struct {
        node: std.SinglyLinkedList.Node = .{},
        state: *State,
        handle: H,

        const Self = @This();

        pub fn create_from_freelist(
            free_list: *std.SinglyLinkedList,
            state: *State,
            handle: H,
        ) *Self {
            if (free_list.first) |free| {
                free_list.first = free.next;
                const state_handle: *Self = @fieldParentPtr("node", free);
                state_handle.* = .{
                    .state = state,
                    .handle = handle,
                };
                return state_handle;
            }

            const state_handle = state.state_handles_arena.allocator()
                .create(Self) catch |err| oom(err);

            state_handle.* = .{
                .handle = handle,
                .state = state,
            };
            return state_handle;
        }
    };
}

const WindowHandleArray = HandleArray(Window, 1024, undefined);
const OutputHandleArray = HandleArray(Output, 32, undefined);
const SeatHandleArray = HandleArray(Seat, 4, undefined);

const WindowHandle = Handle;
const OutputHandle = Handle;
const SeatHandle = Handle;

const WindowStateHandle = StateHandle(Handle);
const OutputStateHandle = StateHandle(Handle);
const SeatStateHandle = StateHandle(Handle);

pub const State = struct {
    const Self = @This();

    window_pool: WindowHandleArray = .empty,
    output_pool: OutputHandleArray = .empty,
    seat_pool: SeatHandleArray = .empty,

    keybindings_manager: keybindings.Manager,

    state_handles_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    free_window_state_handles: std.SinglyLinkedList = .{},
    free_output_state_handles: std.SinglyLinkedList = .{},
    free_seat_state_handles: std.SinglyLinkedList = .{},

    seats: std.DoublyLinkedList = .{},
    outputs: std.DoublyLinkedList = .{},

    queued_management_ops: std.ArrayList(ManagementOperation) = .empty,
    queued_management_ops_arena_allocator: std.heap.ArenaAllocator = .init(
        std.heap.page_allocator,
    ),
    window_manager: *river.WindowManagerV1,
    xkb_bindings: *river.XkbBindingsV1,

    layout: Layout = .{},
    focused: WindowHandle = .invalid, // Is invalid if none

    finished: bool = false,

    pub fn deinit(self: *Self, display: *wl.Display) void {
        self.window_manager.stop();

        while (!self.finished) {
            const e = display.dispatch();
            if (e != .SUCCESS) {
                log.err("could not dispatch window while waiting for finish: {}", .{e});
                break;
            }
        }

        self.window_pool = .{};
        self.output_pool = .{};
        self.outputs = .{};
        self.queued_management_ops.deinit(
            self.queued_management_ops_arena_allocator.allocator(),
        );
        self.queued_management_ops_arena_allocator.deinit();
        self.window_manager.destroy();
    }
};

const globalsLogger = log.scoped(.globals);

pub fn main() !void {
    const display = try wl_client.wl.Display.connect(null);
    defer display.disconnect();
    const registry = try display.getRegistry();
    defer registry.destroy();

    var globals = mem.zeroInit(Globals, .{});
    registry.setListener(*Globals, registry_listener, &globals);
    const posix_err = display.roundtrip();
    if (posix_err != .SUCCESS) {
        fatal("could not do display roundtrip: {}", .{posix_err});
    }

    if (globals.window_manager == null) {
        fatal("Missing global river_window_manager_v1", .{});
    }

    var state = State{
        .window_manager = globals.window_manager.?,
        .xkb_bindings = globals.xkb_bindings.?,
        .keybindings_manager = undefined,
    };

    state.keybindings_manager = .init(&state);

    state.window_manager.setListener(*State, window_manager_listener, &state);

    // Launch example process
    var child = std.process.Child.init(&.{"foot"}, std.heap.c_allocator);
    defer _ = child.kill() catch |err| log.err("Could not kill child {}", .{err});
    child.spawn() catch |err| {
        log.err("could not spawn child: {}", .{err});
    };

    while (true) {
        const e = display.dispatch();
        if (e != .SUCCESS) {
            log.err("Could not dispatch window: {}", .{e});
            break;
        }
    }

    state.deinit(display);
}

fn registry_listener(registry: *wl.Registry, event: wl.Registry.Event, globals: *Globals) void {
    switch (event) {
        .global => |global| {
            if (mem.orderZ(u8, global.interface, river.WindowManagerV1.interface.name) == .eq) {
                if (global.version < 4) {
                    fatal_scoped(
                        globalsLogger,
                        "river_window_manager_v1 version to old, supported 4, got {}",
                        .{global.version},
                    );
                }
                globals.window_manager = registry.bind(
                    global.name,
                    river.WindowManagerV1,
                    4,
                ) catch |err| {
                    fatal_scoped(globalsLogger, "OOM: {}", .{err});
                };
                globalsLogger.info("Found river_window_manager_v1 version {}", .{global.version});
            } else if (mem.orderZ(u8, global.interface, river.XkbBindingsV1.interface.name) == .eq) {
                if (global.version < 2) {
                    fatal_scoped(
                        globalsLogger,
                        "river_xkb_bindings_v1 version to old, supported 2, got {}",
                        .{global.version},
                    );
                }
                globals.xkb_bindings = registry.bind(
                    global.name,
                    river.XkbBindingsV1,
                    2,
                ) catch |err| {
                    fatal_scoped(globalsLogger, "OOM: {}", .{err});
                };
                globalsLogger.info("Found river_xkb_bindings_v1 version {}", .{global.version});
            }
        },
        .global_remove => {},
    }
}

fn state_handle_queued_management_ops(state: *State) void {
    for (state.queued_management_ops.items) |item| {
        switch (item) {
            .window_propose_dimensions => |propose_dimensions| {
                if (state.window_pool.get_ptr_optional(propose_dimensions.window)) |window| {
                    window.river_window.proposeDimensions(
                        propose_dimensions.width,
                        propose_dimensions.height,
                    );
                }
            },
            .seat_focus_window => |seat_focus_window| {
                if (state.window_pool.get_ptr_optional(seat_focus_window.window)) |window| {
                    if (state.seat_pool.get_ptr_optional(seat_focus_window.seat)) |seat| {
                        seat.river_seat.focusWindow(window.river_window);
                        state.focused = seat_focus_window.window;
                    } else if (seat_focus_window.seat.is_invalid()) {
                        var seat_it = state.seats.first;
                        while (seat_it) |seat_node| : (seat_it = seat_node.next) {
                            const seat: *Seat = @fieldParentPtr("node", seat_node);
                            log.info("{} {}", .{ seat.river_seat, window.river_window });
                            seat.river_seat.focusWindow(window.river_window);
                        }
                        state.focused = seat_focus_window.window;
                    }
                } else {
                    if (state.seat_pool.get_ptr_optional(seat_focus_window.seat)) |seat| {
                        seat.river_seat.clearFocus();
                        state.focused = .invalid;
                    } else if (seat_focus_window.seat.is_invalid()) {
                        var seat_it = state.seats.first;
                        while (seat_it) |seat_node| : (seat_it = seat_node.next) {
                            const seat: *Seat = @fieldParentPtr("node", seat_node);
                            seat.river_seat.clearFocus();
                        }
                        state.focused = seat_focus_window.window;
                    }
                }
            },
            .seat_enable_keybindings => |seat_enable_keybindings| {
                if (state.seat_pool.get_ptr_optional(seat_enable_keybindings.seat)) |seat| {
                    seat.bindings = state.keybindings_manager.enable_for_seat(seat.river_seat, state, keybinding_listener);
                }
            },
        }
    }
}

fn state_render(state: *State) void {
    var layout_node_iter = state.layout.root.first;
    var x: i32 = 0;

    while (layout_node_iter) |layout_node_node| : (layout_node_iter = layout_node_node.next) {
        const layout_node: *LayoutNode = @fieldParentPtr("node", layout_node_node);
        if (state.window_pool.get_ptr_optional(layout_node.window)) |window| {
            window.river_node.setPosition(x, 0);

            x += layout_node.size.x + 5;
        }
    }
}

fn window_manager_listener(
    window_manager: *river.WindowManagerV1,
    event: river.WindowManagerV1.Event,
    state: *State,
) void {
    switch (event) {
        .manage_start => {
            state_handle_queued_management_ops(state);

            window_manager.manageFinish();
        },
        .render_start => {
            state_render(state);

            window_manager.renderFinish();
        },
        .finished => state.finished = true,
        .unavailable => fatal("Window manager is not available", .{}),
        .output => |output_event| {
            const output_handle = state.output_pool.create(.{
                .width = 0,
                .height = 0,
                .river_output = output_event.id,
                .state = state,
            });

            const output = state.output_pool.get_ptr(output_handle);
            state.outputs.append(&output.node);

            const state_handle = OutputStateHandle.create_from_freelist(
                &state.free_output_state_handles,
                state,
                output_handle,
            );
            output.river_output.setListener(*OutputStateHandle, output_listener, state_handle);
        },
        .seat => |seat_event| {
            const seat_handle = state.seat_pool.create(.{
                .river_seat = seat_event.id,
                .state = state,
            });
            const seat = state.seat_pool.get_ptr(seat_handle);
            state.seats.append(&seat.node);

            state.queued_management_ops.append(
                state.queued_management_ops_arena_allocator.allocator(),
                .{ .seat_enable_keybindings = .{ .seat = seat_handle } },
            ) catch |err| oom(err);
        },
        .session_locked => {},
        .session_unlocked => {},
        .window => |window_event| {
            const window_handle = state.window_pool.create(.{
                .river_window = window_event.id,
                .state = state,
                .river_node = window_event.id.getNode() catch |err| oom(err),
                .layout_node = state.layout.create_node(),
            });

            const window = state.window_pool.get_ptr(window_handle);
            window.layout_node.window = window_handle;
            state.layout.root.prepend(&window.layout_node.node);

            const state_handle = WindowStateHandle.create_from_freelist(
                &state.free_window_state_handles,
                state,
                window_handle,
            );
            window.river_window.setListener(*WindowStateHandle, window_listener, state_handle);

            if (state.outputs.first) |outputNode| {
                const output: *Output = @fieldParentPtr("node", outputNode);
                state.queued_management_ops.append(
                    state.queued_management_ops_arena_allocator.allocator(),
                    .{
                        .window_propose_dimensions = .{
                            .window = window_handle,
                            .height = output.height,
                            .width = @divTrunc(output.width, 2),
                        },
                    },
                ) catch |err| oom(err);
            }

            var seat_it = state.seats.first;
            while (seat_it) |seat_node| : (seat_it = seat_node.next) {
                const seat: *Seat = @fieldParentPtr("node", seat_node);

                state.queued_management_ops.append(
                    state.queued_management_ops_arena_allocator.allocator(),
                    .{
                        .seat_focus_window = .{
                            .window = window_handle,
                            .seat = seat.handle,
                        },
                    },
                ) catch |err| oom(err);
            }
        },
    }
}

// The window handle is allowed to be invalid
// An invalid window handle clears the focus of all seats
fn window_focus(state: *State, window: WindowHandle) void {
    state.queued_management_ops.append(
        state.queued_management_ops_arena_allocator.allocator(),
        .{
            .seat_focus_window = .{ .window = window, .seat = .invalid },
        },
    ) catch |err| oom(err);
}

fn handle_keybinding(keybinding: *keybindings.Keybinding) void {
    const state = keybinding.state;
    switch (keybinding.action) {
        .spawn_foot => {
            // TODO(robin): how should I free the resources up, have a list of spawned processes maybe?
            var child = std.process.Child.init(&.{"foot"}, std.heap.c_allocator);
            child.spawn() catch |err| {
                log.err("could not spawn foot {}", .{err});
            };
        },
        .focus_left => {
            if (state.window_pool.get_ptr_optional(state.focused)) |focused| {
                if (focused.layout_node.node.prev) |previous_layout_node| {
                    const previous_layout: *LayoutNode = @fieldParentPtr(
                        "node",
                        previous_layout_node,
                    );
                    window_focus(keybinding.state, previous_layout.window);
                }
            }
        },
        .focus_right => {
            if (state.window_pool.get_ptr_optional(state.focused)) |focused| {
                if (focused.layout_node.node.next) |next_layout_node| {
                    const next_layout: *LayoutNode = @fieldParentPtr(
                        "node",
                        next_layout_node,
                    );
                    window_focus(keybinding.state, next_layout.window);
                }
            }
        },
        .close_window => {
            if (state.window_pool.get_ptr_optional(state.focused)) |window| {
                window.river_window.close();
            }
        },
    }
}

fn keybinding_listener(
    river_keybinding: *river.XkbBindingV1,
    event: river.XkbBindingV1.Event,
    keybinding: *keybindings.Keybinding,
) void {
    _ = river_keybinding;
    switch (event) {
        .pressed => {
            handle_keybinding(keybinding);
        },
        .released => log.info("{} released", .{keybinding.action}),
        .stop_repeat => log.info("{} stop repeat", .{keybinding.action}),
    }
}

fn seat_listener(_: *river.SeatV1, event: river.SeatV1.Event, seat: *Seat) void {
    switch (event) {
        .removed => {
            seat.river_seat.destroy();
            seat.state.seats.remove(&seat.node);
            seat.state.seat_pool.destroy(seat);
        },
        else => |ev| log.info("unhandled seat event {}", .{ev}),
    }
}

fn window_handle_closed(window: *Window, window_state_handle: *WindowStateHandle) void {
    if (std.meta.eql(window.handle, window.state.focused)) {
        const prev = window.layout_node.node.prev;
        const next = window.layout_node.node.next;

        var focused_window = false;

        if (prev) |prev_node| {
            window_focus(
                window.state,
                @as(*LayoutNode, @fieldParentPtr("node", prev_node)).window,
            );
            focused_window = true;
        } else if (next) |next_node| {
            window_focus(
                window.state,
                @as(*LayoutNode, @fieldParentPtr("node", next_node)).window,
            );
            focused_window = true;
        }

        if (!focused_window) {
            // clear focus on all seats as there are no more windows
            window_focus(window.state, .invalid);
        }
    }

    window.state.layout.root.remove(&window.layout_node.node);
    window.river_window.destroy();
    window.state.window_pool.destroy(window_state_handle.handle);
    window_state_handle.state.free_window_state_handles.prepend(&window_state_handle.node);
}

fn window_listener(
    _: *river.WindowV1,
    event: river.WindowV1.Event,
    window_state_handle: *WindowStateHandle,
) void {
    const window = window_state_handle.state.window_pool.get_ptr_optional(
        window_state_handle.handle,
    ) orelse return;

    switch (event) {
        .closed => window_handle_closed(window, window_state_handle),
        .dimensions => |dimensions| {
            window.layout_node.size.x = dimensions.width;
            window.layout_node.size.y = dimensions.height;
        },
        else => |ev| log.info("Unhandled window event {}", .{ev}),
    }
}

fn output_listener(
    _: *river.OutputV1,
    event: river.OutputV1.Event,
    output_state_handle: *OutputStateHandle,
) void {
    const output = output_state_handle.state.output_pool.get_ptr_optional(
        output_state_handle.handle,
    ) orelse return;

    switch (event) {
        .dimensions => |dimensionsEvent| {
            output.width = dimensionsEvent.width;
            output.height = dimensionsEvent.height;
        },
        .removed => {
            output.state.outputs.remove(&output.node);
            output.river_output.destroy();
            output.state.output_pool.destroy(output_state_handle.handle);
        },
        else => |ev| log.info("Unhandled output event {}", .{ev}),
    }
}
