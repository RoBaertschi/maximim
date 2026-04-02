const std = @import("std");
const assert = std.debug.assert;
const heap = std.heap;
const mem = std.mem;

pub const Handle = struct {
    index: u16,
    generation: u16,

    pub const invalid = Handle{ .index = 0, .generation = 0 };

    const Self = @This();
    pub fn is_invalid(self: *const Self) bool {
        return self.index == 0;
    }
};

pub fn HandleArray(comptime Item: type, comptime capacity: u16, comptime default: Item) type {
    if (capacity <= 1) {
        @compileError("HandleArray: capacity must be larger than 1");
    }

    if (!@hasField(Item, "handle")) {
        @compileError("HandleArray: " ++ @typeName(Item) ++ " must have a handle field");
    }

    if (@FieldType(Item, "handle") != Handle) {
        @compileError("HandleArray: " ++ @typeName(Item) ++ ".handle must be of type " ++ @typeName(Handle));
    }

    return struct {
        items: [capacity]Item = @splat(default),
        generations: [capacity]u16 = @splat(0),
        free_list: [capacity]u16 = free_list_init(),
        free: u16 = 1,

        fn free_list_init() [capacity]u16 {
            var values: [capacity]u16 = undefined;

            comptime {
                // A quota of exactly capacity is not enough, we need one more.
                // I have no Idea why, don't ask me.
                @setEvalBranchQuota(capacity + 1);
            }

            for (&values, 1..) |*value, count| {
                value.* = count;
            }

            return values;
        }

        const Self = @This();

        pub const empty = Self{};

        pub fn create(self: *Self, item: Item) Handle {
            const next_free = self.free;
            assert(self.free != 0); // meaning we are out of handles
            if (self.free != 0) {
                self.free = self.free_list[next_free];
                self.free_list[next_free] = 0;

                self.generations[next_free] += 1;
                self.items[next_free] = item;

                const handle = Handle{
                    .index = next_free,
                    .generation = self.generations[next_free],
                };

                self.items[next_free].handle = handle;
                return handle;
            } else {
                return .invalid;
            }
        }

        pub fn destroy(self: *Self, h: Handle) void {
            // Ignore invalid handles in production, we don't want the window manager to crash
            if (handle_valid(&self.generations, h)) {
                self.generations[h.index] += 1;
                self.free_list[h.index] = self.free;
                self.free = h.index;
            }
        }

        fn handle_valid(generations: []u16, h: Handle) bool {
            var is_handle_valid = true;

            // NOTE(robin): This will probably be optimized away, that would not be good.
            //              I should test that at some point
            assert(h.generation == generations[h.index]);
            if (h.generation != generations[h.index]) {
                is_handle_valid = false;
            }

            assert(h.index < generations.len);

            if (h.index >= generations.len) {
                is_handle_valid = false;
            }

            return is_handle_valid;
        }

        // TODO(robin): a access with get or get_ptr implies that the handle should be valid in all circumstances
        //              if we still detect an invalid handle, we should inform the user of the invalid state
        //              and get some sort of stack trace so that we can somehow debug the issue

        pub fn get(self: *Self, h: Handle) Item {
            if (handle_valid(&self.generations, h)) {
                return self.items[h.index];
            } else {
                return self.items[0];
            }
        }

        // NOTE: `set` should be preferred over this because it allows the
        pub fn get_ptr(self: *Self, h: Handle) *Item {
            if (handle_valid(&self.generations, h)) {
                return &self.items[h.index];
            } else {
                return &self.items[0];
            }
        }

        pub fn get_ptr_optional(self: *Self, h: Handle) ?*Item {
            if (h.index > self.generations.len) {
                return null;
            }

            if (h.generation != self.generations[h.index]) {
                return null;
            }

            if (h.index == 0) {
                // Invalid handle
                return null;
            }

            return &self.items[h.index];
        }

        pub fn set(self: *Self, h: Handle, item: Item) void {
            if (handle_valid(&self.generations, h)) {
                self.items[h.index] = item;
            } else {
                // We don't set anything with an invalid hanlde
            }
        }
    };
}
