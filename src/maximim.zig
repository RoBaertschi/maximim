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

const BoundedArray = @import("bounded_array.zig").BoundedArray;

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

const LayoutStack = struct {
    node: DLLNode = .{},
    nodes: std.DoublyLinkedList = .{}, // LayoutNode's
    size: Vec2,
    output: OutputHandle,

    const Self = @This();

    pub fn removed_node(self: *Self, state: *State, node: *LayoutNode) void {
        const output = state.output_pool.get_ptr_optional(self.output) orelse return;

        const nodes_usize = self.nodes.len();
        if (nodes_usize > std.math.maxInt(i32)) {
            std.debug.panic("Exeeded more than {} nodes in a single stack({}), wtf are you doing?!?", .{ std.math.maxInt(i32), nodes_usize });
        }

        const nodes: i32 = @intCast(nodes_usize);
        const new_distributed_size: i32 = @divTrunc(node.size.y, nodes);
        const new_distributed_size_rest: i32 = @mod(node.size.y, nodes);

        var y: i32 = 0;
        var node_it = self.nodes.first;
        while (node_it) |layout_node_node| : (node_it = layout_node_node.next) {
            const layout_node: *LayoutNode = @fieldParentPtr("node", layout_node_node);
            layout_node.size.y += new_distributed_size;

            if (layout_node_node.next == null and new_distributed_size_rest > 0) {
                layout_node.size.y += new_distributed_size_rest;

                if (layout_node.size.y + y < output.height) {
                    layout_node.size.y += output.height - layout_node.size.y + y; // fill out the rest of the output
                }
            }
            y += layout_node.size.y;
            layout_node.update_size(state);
        }
    }

    pub fn prepare_for_new_node(self: *Self, state: *State, new_node: *LayoutNode) void {
        const output = state.output_pool.get_ptr_optional(self.output) orelse return;

        const nodes = self.nodes.len();
        const scale_factor: f32 = 1 - (1 / @as(f32, @floatFromInt(nodes + 1)));
        var y: i32 = 0;

        var node_it = self.nodes.first;
        while (node_it) |layout_node_node| : (node_it = layout_node_node.next) {
            const layout_node: *LayoutNode = @fieldParentPtr("node", layout_node_node);
            layout_node.size.y = @intFromFloat(@as(f32, @floatFromInt(layout_node.size.y)) * scale_factor);
            y += layout_node.size.y;

            layout_node.update_size(state);
        }

        self.size.y = output.height;
        new_node.size = .{ .y = output.height - y, .x = self.size.x };
        new_node.update_size(state);
    }

    pub fn handle_node_dimensions(self: *Self, state: *State, node: *LayoutNode, dimensions: Vec2) void {
        if (dimensions.y == node.size.y) {
            return;
        }

        const output = state.output_pool.get_ptr_optional(self.output) orelse return;

        if (dimensions.y > node.size.y) {
            const diff = dimensions.y - node.size.y;

            const nodes = self.nodes.len();
        }
    }
};

const LayoutNode = struct {
    node: DLLNode = .{},
    parent_stack: *LayoutStack,
    window: WindowHandle = .invalid,
    size: Vec2 = .{},

    const Self = @This();

    pub fn update_size(self: *const Self, state: *State) void {
        state.queue_management_op(.{
            .window_propose_dimensions = .{
                .window = self.window,
                .size = self.size,
            },
        });
    }
};

const Layout = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),

    stacks: std.DoublyLinkedList = .{}, // LayoutStack
    free_layout_stacks: std.DoublyLinkedList = .{},
    free_layout_nodes: std.DoublyLinkedList = .{},

    const Self = @This();

    pub fn create_node(self: *Self, parent_stack: *LayoutStack) *LayoutNode {
        if (self.free_layout_nodes.first) |free| {
            self.free_layout_nodes.remove(free);

            const node: *LayoutNode = @fieldParentPtr("node", free);
            node.* = .{ .parent_stack = parent_stack };
            parent_stack.nodes.append(&node.node);
            return node;
        }

        const node = self.arena.allocator()
            .create(LayoutNode) catch |err| oom(err);
        node.* = .{ .parent_stack = parent_stack };
        parent_stack.nodes.append(&node.node);
        return node;
    }

    pub fn destroy_node(self: *Self, state: *State, node: *LayoutNode) void {
        node.parent_stack.nodes.remove(&node.node);
        self.free_layout_nodes.prepend(&node.node);

        if (node.parent_stack.nodes.first == null and node.parent_stack.nodes.last == null) {
            self.stacks.remove(&node.parent_stack.node);
            self.free_layout_stacks.prepend(&node.parent_stack.node);
        } else {
            node.parent_stack.removed_node(state, node);
        }

        node.parent_stack = undefined;
    }

    pub fn create_stack(self: *Self, output: OutputHandle) *LayoutStack {
        if (self.free_layout_stacks.first) |free| {
            self.free_layout_stacks.remove(free);

            const stack: *LayoutStack = @fieldParentPtr("node", free);
            stack.* = .{
                .output = output,
                .size = .{},
            };
            return stack;
        }

        const stack = self.arena.allocator()
            .create(LayoutStack) catch |err| oom(err);
        stack.* = .{
            .output = output,
            .size = .{},
        };
        return stack;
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
        size: Vec2,
    },
    window_set_dimensions_bounds: struct {
        window: WindowHandle,
        size: Vec2,
    },
    window_close: struct {
        window: WindowHandle,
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

        pub fn create_from_pool(
            pool: *std.heap.MemoryPoolExtra(Self, .{ .growable = false }),
            state: *State,
            handle: H,
        ) *Self {
            const state_handle = pool.create() catch |err| oom(err);

            state_handle.* = .{
                .handle = handle,
                .state = state,
            };
            return state_handle;
        }
    };
}

const max_windows = 1024;
const max_outputs = 32;
const max_seats = 4;

const WindowHandleArray = HandleArray(Window, max_windows, undefined);
const OutputHandleArray = HandleArray(Output, max_outputs, undefined);
const SeatHandleArray = HandleArray(Seat, max_seats, undefined);

const WindowHandle = Handle;
const OutputHandle = Handle;
const SeatHandle = Handle;

const WindowStateHandle = StateHandle(Handle);
const OutputStateHandle = StateHandle(Handle);
const SeatStateHandle = StateHandle(Handle);

const WindowStateHandlePool = std.heap.MemoryPoolExtra(WindowStateHandle, .{ .growable = false });
const OutputStateHandlePool = std.heap.MemoryPoolExtra(OutputStateHandle, .{ .growable = false });
const SeatStateHandlePool = std.heap.MemoryPoolExtra(SeatStateHandle, .{ .growable = false });

pub const State = struct {
    const Self = @This();

    window_pool: WindowHandleArray = .empty,
    output_pool: OutputHandleArray = .empty,
    seat_pool: SeatHandleArray = .empty,

    keybindings_manager: keybindings.Manager,

    children: BoundedArray(std.process.Child, 128) = .{},

    window_state_handles: WindowStateHandlePool = undefined,
    output_state_handles: OutputStateHandlePool = undefined,
    seat_state_handles: SeatStateHandlePool = undefined,

    seats: std.DoublyLinkedList = .{},
    outputs: std.DoublyLinkedList = .{},

    queued_management_ops: std.ArrayList(ManagementOperation) = .empty,
    queued_management_ops_arena_allocator: std.heap.ArenaAllocator = .init(
        std.heap.page_allocator,
    ),
    queued_marked_dirty: bool = false,

    window_manager: *river.WindowManagerV1,
    xkb_bindings: *river.XkbBindingsV1,

    layout: Layout = .{},
    focused: WindowHandle = .invalid, // Is invalid if none

    finished: enum { running, quitting, finished } = .running,

    pub fn queue_management_op(self: *Self, op: ManagementOperation) void {
        if (!self.queued_marked_dirty) {
            self.window_manager.manageDirty();
            self.queued_marked_dirty = true;
        }
        self.queued_management_ops.append(
            self.queued_management_ops_arena_allocator.allocator(),
            op,
        ) catch |err| oom(err);
    }

    // The window handle is allowed to be invalid
    // An invalid window handle clears the focus of all seats
    fn window_focus(state: *State, window: WindowHandle) void {
        state.queue_management_op(
            .{ .seat_focus_window = .{ .window = window, .seat = .invalid } },
        );
    }

    pub fn spawn_child(self: *Self, args: []const []const u8) void {
        var child = std.process.Child.init(args, std.heap.c_allocator);
        child.spawn() catch |err| {
            log.err("could not spawn child with {any}: {}", .{ args, err });
            return;
        };

        self.children.append(child) catch {
            log.err(
                "could not save spawned child, this means the compositor won't be able" ++
                    " to gracefully shutdown the child on exit. not enough space in child array",
                .{},
            );
        };
    }

    pub fn init(self: *Self) void {
        self.window_state_handles = WindowStateHandlePool.initPreheated(
            std.heap.page_allocator,
            max_windows,
        ) catch |err| oom(err);
        self.output_state_handles = OutputStateHandlePool.initPreheated(
            std.heap.page_allocator,
            max_outputs,
        ) catch |err| oom(err);
        self.seat_state_handles = SeatStateHandlePool.initPreheated(
            std.heap.page_allocator,
            max_seats,
        ) catch |err| oom(err);
        self.keybindings_manager = .init(self);
    }

    pub fn deinit(self: *Self, display: *wl.Display) void {
        // TODO(robin): kill with SIGINT first then wait a bit then SIGTERM and if that is not enough then do the SIGKILL
        for (self.children.slice()) |*child| {
            _ = child.kill() catch |err| log.err("could not kill child: {}", .{err});
        }

        self.window_manager.stop();

        while (self.finished != .finished) {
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
    state.init();
    defer state.deinit(display);

    state.window_manager.setListener(*State, window_manager_listener, &state);

    // Launch example process
    state.spawn_child(&.{"foot"});

    while (state.finished == .running) {
        const e = display.dispatch();
        if (e != .SUCCESS) {
            log.err("Could not dispatch window: {}", .{e});
            break;
        }

        for (state.children.slice(), 0..) |*child, i| {
            const result = std.posix.waitpid(child.id, std.posix.W.NOHANG);
            if (std.posix.W.IFEXITED(result.status) or std.posix.W.IFSIGNALED(result.status)) {
                state.children.removeUnordered(i);
                log.info("child {} died", .{child.id});
                break; // break so that we don't process the same thing out of bounds or to many times
            }
        }
    }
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
                        propose_dimensions.size.x,
                        propose_dimensions.size.y,
                    );
                }
            },
            .window_set_dimensions_bounds => |set_dimensions_bounds| {
                if (state.window_pool.get_ptr_optional(set_dimensions_bounds.window)) |window| {
                    window.river_window.setDimensionBounds(
                        set_dimensions_bounds.size.x,
                        set_dimensions_bounds.size.y,
                    );
                }
            },
            .window_close => |window_close| {
                if (state.window_pool.get_ptr_optional(window_close.window)) |window| {
                    window.river_window.close();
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
                    seat.bindings = state.keybindings_manager.enable_for_seat(
                        seat.river_seat,
                        state,
                        keybinding_listener,
                    );
                }
            },
        }
    }

    state.queued_management_ops.clearRetainingCapacity();
}

fn state_render(state: *State) void {
    var layout_stack_node_iter = state.layout.stacks.first;
    var x: i32 = 0;

    while (layout_stack_node_iter) |layout_stack_node| : (layout_stack_node_iter = layout_stack_node.next) {
        const layout_stack: *LayoutStack = @fieldParentPtr("node", layout_stack_node);

        var y: i32 = 0;
        var max_x: i32 = 0;
        var layout_node_node_iter = layout_stack.nodes.first;
        while (layout_node_node_iter) |layout_node_node| : (layout_node_node_iter = layout_node_node.next) {
            const layout_node: *LayoutNode = @fieldParentPtr("node", layout_node_node);

            if (state.window_pool.get_ptr_optional(layout_node.window)) |window| {
                window.river_node.setPosition(x, y);
                max_x = @max(max_x, layout_node.size.x);
                y += layout_node.size.y;
            }
        }

        x += max_x + 5;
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
            state.queued_marked_dirty = false;

            window_manager.manageFinish();
        },
        .render_start => {
            state_render(state);

            window_manager.renderFinish();
        },
        .finished => state.finished = .finished,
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

            const state_handle = OutputStateHandle.create_from_pool(
                &state.output_state_handles,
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
            std.debug.assert(state.outputs.first != null);

            const output: *Output = @fieldParentPtr("node", state.outputs.first.?);

            const stack = state.layout.create_stack(output.handle);

            const window_handle = state.window_pool.create(.{
                .river_window = window_event.id,
                .state = state,
                .river_node = window_event.id.getNode() catch |err| oom(err),
                .layout_node = state.layout.create_node(stack),
            });

            const window = state.window_pool.get_ptr(window_handle);
            window.layout_node.window = window_handle;

            state.layout.stacks.prepend(&stack.node);

            const state_handle = WindowStateHandle.create_from_pool(
                &state.window_state_handles,
                state,
                window_handle,
            );
            window.river_window.setListener(*WindowStateHandle, window_listener, state_handle);

            state.queued_management_ops.append(
                state.queued_management_ops_arena_allocator.allocator(),
                .{
                    .window_propose_dimensions = .{
                        .window = window_handle,
                        .size = .{
                            .y = output.height,
                            .x = @divTrunc(output.width, 2),
                        },
                    },
                },
            ) catch |err| oom(err);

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

fn handle_keybinding(keybinding: *keybindings.Keybinding) void {
    const state = keybinding.state;
    switch (keybinding.action) {
        .spawn_foot => {
            // TODO(robin): how should I free the resources up, have a list of spawned processes maybe?
            state.spawn_child(&.{"foot"});
        },
        .focus_left => {
            if (state.window_pool.get_ptr_optional(state.focused)) |focused| {
                if (focused.layout_node.parent_stack.node.prev) |previous_layout_stack_node| {
                    const previous_layout_stack: *LayoutStack = @fieldParentPtr(
                        "node",
                        previous_layout_stack_node,
                    );
                    if (previous_layout_stack.nodes.first) |previous_layout_node_node| {
                        const previous_layout_node: *LayoutNode = @fieldParentPtr(
                            "node",
                            previous_layout_node_node,
                        );
                        state.window_focus(previous_layout_node.window);
                    }
                }
            }
        },
        .focus_right => {
            if (state.window_pool.get_ptr_optional(state.focused)) |focused| {
                if (focused.layout_node.parent_stack.node.next) |next_layout_stack_node| {
                    const next_layout_stack: *LayoutStack = @fieldParentPtr(
                        "node",
                        next_layout_stack_node,
                    );
                    if (next_layout_stack.nodes.first) |next_layout_node_node| {
                        const next_layout_node: *LayoutNode = @fieldParentPtr(
                            "node",
                            next_layout_node_node,
                        );
                        state.window_focus(next_layout_node.window);
                    }
                }
            }
        },
        .focus_up => {
            if (state.window_pool.get_ptr_optional(state.focused)) |focused| {
                if (focused.layout_node.node.prev) |above_node| {
                    const above: *LayoutNode = @fieldParentPtr("node", above_node);
                    state.window_focus(above.window);
                }
            }
        },
        .focus_down => {
            if (state.window_pool.get_ptr_optional(state.focused)) |focused| {
                if (focused.layout_node.node.next) |below_node| {
                    const below: *LayoutNode = @fieldParentPtr("node", below_node);
                    state.window_focus(below.window);
                }
            }
        },

        .move_up => {
            if (state.window_pool.get_ptr_optional(state.focused)) |focused| {
                if (focused.layout_node.node.prev) |above_node| {
                    focused.layout_node.parent_stack.nodes.remove(&focused.layout_node.node);
                    focused.layout_node.parent_stack.nodes.insertBefore(
                        above_node,
                        &focused.layout_node.node,
                    );
                }
            }
        },
        .move_down => {
            if (state.window_pool.get_ptr_optional(state.focused)) |focused| {
                if (focused.layout_node.node.next) |below_node| {
                    focused.layout_node.parent_stack.nodes.remove(&focused.layout_node.node);
                    focused.layout_node.parent_stack.nodes.insertAfter(
                        below_node,
                        &focused.layout_node.node,
                    );
                }
            }
        },
        .move_left => {
            if (state.window_pool.get_ptr_optional(state.focused)) |focused| {
                if (focused.layout_node.parent_stack.node.prev) |prev_layout_stack_node| {
                    state.layout.stacks.remove(&focused.layout_node.parent_stack.node);
                    state.layout.stacks.insertBefore(prev_layout_stack_node, &focused.layout_node.parent_stack.node);
                }
            }
        },
        .move_right => {
            if (state.window_pool.get_ptr_optional(state.focused)) |focused| {
                if (focused.layout_node.parent_stack.node.next) |next_layout_stack_node| {
                    state.layout.stacks.remove(&focused.layout_node.parent_stack.node);
                    state.layout.stacks.insertAfter(next_layout_stack_node, &focused.layout_node.parent_stack.node);
                }
            }
        },
        .move_down_to_previous => {
            if (state.window_pool.get_ptr_optional(state.focused)) |focused| {
                if (focused.layout_node.parent_stack.node.prev) |prev_layout_stack_node| {
                    const prev_layout_stack: *LayoutStack = @fieldParentPtr("node", prev_layout_stack_node);
                    focused.layout_node.parent_stack.nodes.remove(&focused.layout_node.node);
                    prev_layout_stack.prepare_for_new_node(state, focused.layout_node);
                    prev_layout_stack.nodes.append(&focused.layout_node.node);
                    focused.layout_node.parent_stack = prev_layout_stack;
                }
            }
        },
        .move_up_to_previous => {
            if (state.window_pool.get_ptr_optional(state.focused)) |focused| {
                if (focused.layout_node.parent_stack.node.prev) |prev_layout_stack_node| {
                    const prev_layout_stack: *LayoutStack = @fieldParentPtr("node", prev_layout_stack_node);
                    focused.layout_node.parent_stack.nodes.remove(&focused.layout_node.node);
                    prev_layout_stack.prepare_for_new_node(state, focused.layout_node);
                    prev_layout_stack.nodes.prepend(&focused.layout_node.node);
                    focused.layout_node.parent_stack = prev_layout_stack;
                }
            }
        },

        .close_window => {
            state.queue_management_op(.{ .window_close = .{ .window = state.focused } });
        },
        .exit_compositor => {
            state.window_manager.exitSession();
            state.finished = .quitting;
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
            window.state.window_focus(
                @as(*LayoutNode, @fieldParentPtr("node", prev_node)).window,
            );
            focused_window = true;
        } else if (next) |next_node| {
            window.state.window_focus(
                @as(*LayoutNode, @fieldParentPtr("node", next_node)).window,
            );
            focused_window = true;
        } else {
            if (window.layout_node.parent_stack.node.prev) |prev_stack_node| {
                const prev_stack: *LayoutStack = @fieldParentPtr("node", prev_stack_node);
                if (prev_stack.nodes.first) |prev_node| {
                    window.state.window_focus(
                        @as(*LayoutNode, @fieldParentPtr("node", prev_node)).window,
                    );
                    focused_window = true;
                }
            } else if (window.layout_node.parent_stack.node.next) |next_stack_node| {
                const next_stack: *LayoutStack = @fieldParentPtr("node", next_stack_node);
                if (next_stack.nodes.first) |next_node| {
                    window.state.window_focus(
                        @as(*LayoutNode, @fieldParentPtr("node", next_node)).window,
                    );
                    focused_window = true;
                }
            }
        }

        if (!focused_window) {
            // clear focus on all seats as there are no more windows
            window.state.window_focus(.invalid);
        }
    }

    window.state.layout.destroy_node(window.state, window.layout_node);

    window.river_window.destroy();
    window.state.window_pool.destroy(window_state_handle.handle);
    window_state_handle.state.window_state_handles.destroy(window_state_handle);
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

            window.layout_node.parent_stack.size.x = @max(
                window.layout_node.size.x,
                window.layout_node.parent_stack.size.x,
            );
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
