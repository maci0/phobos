//! Compact 4 KiB-page bucket allocator for shipped builds.
//!
//! Zig 0.17.1's `SmpAllocator` maps 64 KiB–1 MiB slabs per CPU slot per size class
//! and retains freed slabs indefinitely. This allocator packs small allocations
//! (<= 1024 B, 7 power-of-two classes) into shared OS-page slabs, forwards larger
//! allocations directly to `std.heap.page_allocator`, and immediately unmaps empty
//! slabs (retaining at most one spare page globally) and freed large blocks.
const std = @import("std");
const builtin = @import("builtin");

pub const CompactAllocator = struct {
    const min_shift = 4; // 16 B
    const max_shift = 10; // 1024 B
    const class_count = max_shift - min_shift + 1; // 7 classes: 16..1024

    const FreeNode = struct {
        next: ?*FreeNode,
    };

    const Slab = struct {
        prev: ?*Slab = null,
        next: ?*Slab = null,
        free_head: ?*FreeNode = null,
        used: u16 = 0,
        total: u16 = 0,
        bump: u16 = 0,
        class_idx: u8 = 0,
    };

    mutex: std.atomic.Mutex = .unlocked,
    partial: [class_count]?*Slab = @splat(null),
    spare_page: ?[*]align(std.heap.page_size_min) u8 = null,

    pub fn allocator(self: *CompactAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    inline fn pageSize() usize {
        return std.heap.pageSize();
    }

    inline fn isSmall(len: usize, alignment: std.mem.Alignment) bool {
        const eff = @max(len, alignment.toByteUnits());
        return eff <= (1 << max_shift);
    }

    inline fn classIndex(len: usize, alignment: std.mem.Alignment) u8 {
        const eff = @max(@max(len, 1 << min_shift), alignment.toByteUnits());
        const p2 = std.math.ceilPowerOfTwoAssert(usize, eff);
        return @intCast(@ctz(p2) - min_shift);
    }

    inline fn slotSize(idx: u8) usize {
        return @as(usize, 1) << (@as(std.math.Log2Int(usize), @intCast(idx)) + min_shift);
    }

    inline fn dataOffset(slot_size: usize) usize {
        return std.mem.alignForward(usize, @sizeOf(Slab), slot_size);
    }

    fn lock(self: *CompactAllocator) void {
        while (!self.mutex.tryLock()) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *CompactAllocator) void {
        self.mutex.unlock();
    }

    fn linkPartial(self: *CompactAllocator, idx: u8, slab: *Slab) void {
        slab.prev = null;
        slab.next = self.partial[idx];
        if (self.partial[idx]) |head| head.prev = slab;
        self.partial[idx] = slab;
    }

    fn unlinkPartial(self: *CompactAllocator, idx: u8, slab: *Slab) void {
        if (slab.prev) |p| p.next = slab.next else self.partial[idx] = slab.next;
        if (slab.next) |n| n.prev = slab.prev;
        slab.prev = null;
        slab.next = null;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        if (len == 0) return @ptrFromInt(alignment.toByteUnits());
        if (!isSmall(len, alignment)) {
            return std.heap.page_allocator.rawAlloc(len, alignment, ret_addr);
        }
        const self: *CompactAllocator = @ptrCast(@alignCast(ctx));
        const idx = classIndex(len, alignment);
        const slot_size = slotSize(idx);
        const page_bytes = pageSize();

        self.lock();
        defer self.unlock();

        const slab: *Slab = self.partial[idx] orelse blk: {
            const page_ptr: [*]align(std.heap.page_size_min) u8 = if (self.spare_page) |sp| sp_blk: {
                self.spare_page = null;
                break :sp_blk sp;
            } else @alignCast(std.heap.page_allocator.rawAlloc(page_bytes, .fromByteUnits(page_bytes), ret_addr) orelse return null);

            const s: *Slab = @ptrCast(@alignCast(page_ptr));
            const off = dataOffset(slot_size);
            const count = (page_bytes - off) / slot_size;
            s.* = .{
                .used = 0,
                .total = @intCast(count),
                .bump = 0,
                .class_idx = idx,
            };
            self.linkPartial(idx, s);
            break :blk s;
        };

        const slot: [*]u8 = if (slab.free_head) |node| blk: {
            slab.free_head = node.next;
            break :blk @ptrCast(node);
        } else blk: {
            const off = dataOffset(slot_size) + @as(usize, slab.bump) * slot_size;
            slab.bump += 1;
            break :blk @as([*]u8, @ptrCast(slab)) + off;
        };

        slab.used += 1;
        if (slab.used == slab.total) {
            self.unlinkPartial(idx, slab);
        }
        return slot;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = ctx;
        if (memory.len == 0) return new_len == 0;
        const was_small = isSmall(memory.len, alignment);
        const now_small = isSmall(new_len, alignment);
        if (was_small) {
            if (new_len == 0 or !now_small) return false;
            return classIndex(new_len, alignment) == classIndex(memory.len, alignment);
        }
        if (now_small) return false;
        return std.heap.page_allocator.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        if (memory.len == 0) return if (new_len == 0) memory.ptr else null;
        const was_small = isSmall(memory.len, alignment);
        const now_small = isSmall(new_len, alignment);
        if (was_small) {
            return if (resize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
        }
        if (now_small) return null;
        return std.heap.page_allocator.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        if (memory.len == 0) return;
        if (!isSmall(memory.len, alignment)) {
            std.heap.page_allocator.rawFree(memory, alignment, ret_addr);
            return;
        }
        const self: *CompactAllocator = @ptrCast(@alignCast(ctx));
        const page_bytes = pageSize();
        const slab_addr = @intFromPtr(memory.ptr) & ~(page_bytes - 1);
        const slab: *Slab = @ptrFromInt(slab_addr);
        const idx = slab.class_idx;

        var page_to_unmap: ?[*]align(std.heap.page_size_min) u8 = null;
        {
            self.lock();
            defer self.unlock();

            const was_full = slab.used == slab.total;
            const node: *FreeNode = @ptrCast(@alignCast(memory.ptr));
            node.next = slab.free_head;
            slab.free_head = node;
            slab.used -= 1;

            if (slab.used == 0) {
                if (!was_full) self.unlinkPartial(idx, slab);
                const raw_page: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(slab));
                if (self.spare_page == null) {
                    self.spare_page = raw_page;
                } else {
                    page_to_unmap = raw_page;
                }
            } else if (was_full) {
                self.linkPartial(idx, slab);
            }
        }
        if (page_to_unmap) |p| {
            std.heap.page_allocator.rawFree(p[0..page_bytes], .fromByteUnits(page_bytes), ret_addr);
        }
    }
};

var global_compact: CompactAllocator = .{};

/// Shipped general-purpose allocator: uses `CompactAllocator` in release builds
/// (eliminating SmpAllocator's per-CPU 64 KiB–1 MiB slab retention) and
/// `smp_allocator` in unit tests where a non-testing thread-safe allocator is requested.
pub const gpa: std.mem.Allocator = if (builtin.is_test) std.heap.smp_allocator else global_compact.allocator();

/// SQLite `sqlite3_mem_methods` callbacks backed by `CompactAllocator` (16-byte
/// size header for 8-byte+ alignment on all 32-bit and 64-bit targets).
pub const sqlite_mem = struct {
    const header_size = 16;

    pub fn xMalloc(n: c_int) callconv(.c) ?*anyopaque {
        if (n <= 0) return null;
        const payload: usize = @intCast(n);
        const total = std.math.add(usize, payload, header_size) catch return null;
        const raw = global_compact.allocator().rawAlloc(total, .@"16", @returnAddress()) orelse return null;
        @as(*usize, @ptrCast(@alignCast(raw))).* = payload;
        return @ptrCast(raw + header_size);
    }

    pub fn xSize(ptr: ?*anyopaque) callconv(.c) c_int {
        const p = ptr orelse return 0;
        const raw: [*]u8 = @as([*]u8, @ptrCast(p)) - header_size;
        const payload = @as(*const usize, @ptrCast(@alignCast(raw))).*;
        return @intCast(payload);
    }

    pub fn xFree(ptr: ?*anyopaque) callconv(.c) void {
        const p = ptr orelse return;
        const raw: [*]u8 = @as([*]u8, @ptrCast(p)) - header_size;
        const payload = @as(*const usize, @ptrCast(@alignCast(raw))).*;
        global_compact.allocator().rawFree(raw[0 .. payload + header_size], .@"16", @returnAddress());
    }

    pub fn xRealloc(ptr: ?*anyopaque, n: c_int) callconv(.c) ?*anyopaque {
        if (ptr == null) return xMalloc(n);
        if (n <= 0) {
            xFree(ptr);
            return null;
        }
        const old_size: usize = @intCast(xSize(ptr));
        const new_size: usize = @intCast(n);
        const dst = xMalloc(n) orelse return null;
        const copy_len = @min(old_size, new_size);
        @memcpy(@as([*]u8, @ptrCast(dst))[0..copy_len], @as([*]const u8, @ptrCast(ptr.?))[0..copy_len]);
        xFree(ptr);
        return dst;
    }

    pub fn xRoundup(n: c_int) callconv(.c) c_int {
        if (n <= 0) return 8;
        return (n + 7) & ~@as(c_int, 7);
    }

    pub fn xInit(_: ?*anyopaque) callconv(.c) c_int {
        return 0;
    }

    pub fn xShutdown(_: ?*anyopaque) callconv(.c) void {}
};

test "CompactAllocator passes std.heap allocator contract suites" {
    var compact: CompactAllocator = .{};
    const alloc = compact.allocator();
    try std.heap.testAllocator(alloc);
    try std.heap.testAllocatorAligned(alloc);
    try std.heap.testAllocatorLargeAlignment(alloc);
    try std.heap.testAllocatorAlignedShrink(alloc);

    // Verify SQLite mem callbacks round-trip small and large blocks.
    const p1 = sqlite_mem.xMalloc(24).?;
    try std.testing.expectEqual(@as(c_int, 24), sqlite_mem.xSize(p1));
    @memset(@as([*]u8, @ptrCast(p1))[0..24], 0xab);
    const p2 = sqlite_mem.xRealloc(p1, 4096).?;
    try std.testing.expectEqual(@as(c_int, 4096), sqlite_mem.xSize(p2));
    try std.testing.expectEqual(@as(u8, 0xab), @as([*]u8, @ptrCast(p2))[23]);
    sqlite_mem.xFree(p2);
}

test "fuzz CompactAllocator handles mixed alloc, resize, and free sequences" {
    var compact: CompactAllocator = .{};
    const alloc = compact.allocator();
    try std.testing.fuzz(alloc, struct {
        fn run(a: std.mem.Allocator, smith: *std.testing.Smith) !void {
            var slots: [32]?[]u8 = @splat(null);
            defer for (slots) |maybe| if (maybe) |buf| a.free(buf);
            var ops: [96]u8 = undefined;
            smith.bytesWithHash(&ops, 0);
            var i: usize = 0;
            while (i + 2 < ops.len) : (i += 3) {
                const slot = ops[i] % slots.len;
                const action = ops[i + 1] % 3;
                const size: usize = (@as(usize, ops[i + 2]) * 19) % 5000;
                if (action == 0) {
                    if (slots[slot]) |old| a.free(old);
                    slots[slot] = try a.alloc(u8, size);
                    if (size > 0) @memset(slots[slot].?, ops[i]);
                } else if (action == 1) {
                    if (slots[slot]) |old| {
                        if (a.resize(old, size)) {
                            slots[slot] = old.ptr[0..size];
                        }
                    }
                } else {
                    if (slots[slot]) |old| {
                        a.free(old);
                        slots[slot] = null;
                    }
                }
            }
        }
    }.run, .{});
}
