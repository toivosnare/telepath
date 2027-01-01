const std = @import("std");
const atomic = std.atomic;
const log = std.log.scoped(.@"proc.Process");
const assert = std.debug.assert;
const mem = std.mem;
const sbi = @import("sbi");
const libt = @import("libt");
const Spinlock = libt.sync.Spinlock;
const Handle = libt.Handle;
const riscv = @import("../riscv.zig");
const mm = @import("../mm.zig");
const Region = mm.Region;
const PhysicalAddress = mm.PhysicalAddress;
const VirtualAddress = mm.VirtualAddress;
const UserVirtualAddress = mm.UserVirtualAddress;
const Page = mm.Page;
const ConstPagePtr = mm.ConstPagePtr;
const ConstPageFramePtr = mm.ConstPageFramePtr;
const PageTable = mm.PageTable;
const trap = @import("../trap.zig");
const proc = @import("../proc.zig");
const scheduler = proc.scheduler;
const Thread = proc.Thread;
const Capability = proc.Capability;
const Process = @This();

lock: Spinlock,
id: Id,
ref_count: atomic.Value(usize),
page_table: PageTable.Ptr,
process_caps_head: ?*Capability,
unmapped_region_caps_head: ?*Capability,
mapped_region_caps_head: ?*Capability,
thread_caps_head: ?*Capability,
interrupt_caps_head: ?*Capability,

pub const Id = usize;

pub fn ref(self: *Process) void {
    _ = self.ref_count.fetchAdd(1, .monotonic);
}

/// Must be called with only the lock of the current thread held, or with no
/// locks held if current_thread is null.
pub fn unref(self: *Process, current_thread: ?*Thread) void {
    if (self.ref_count.fetchSub(1, .acq_rel) != 1)
        return;

    for ([_]?*Capability{
        self.process_caps_head,
        self.unmapped_region_caps_head,
        self.mapped_region_caps_head,
        self.thread_caps_head,
        self.interrupt_caps_head,
    }) |head| {
        var curr = head;
        while (curr) |capability| {
            switch (capability.object) {
                .process => |process| process.unref(current_thread),
                .region => |region| region.unref(),
                .thread => |thread| thread.unrefHandle(current_thread),
                .interrupt => {},
                .none, .self => unreachable,
            }
            curr = capability.next;
            capability.free();
        }
    }
    proc.freeProcess(self);
}

pub fn allocateProcess(self: *Process) !Handle {
    self.lock.lock();
    defer self.lock.unlock();

    const process = try proc.allocateProcess();
    errdefer proc.freeProcess(process);

    const capability = try Capability.allocate();
    capability.owner = self;
    capability.permissions = .{ .control = true };
    capability.object = .{ .process = process };
    capability.start_address = null;

    // Prepend to process capability list.
    capability.next = self.process_caps_head;
    self.process_caps_head = capability;

    return capability.toHandle();
}

pub fn freeProcess(self: *Process, target_process_handle: Handle, current_thread: *Thread) !void {
    const target_process = try self.removeProcess(target_process_handle);
    target_process.unref(current_thread);
}

fn removeProcess(self: *Process, target_process_handle: Handle) !*Process {
    self.lock.lock();
    defer self.lock.unlock();

    const target_process_capability = try Capability.get(target_process_handle, self);
    const target_process = try target_process_capability.process(self);

    if (target_process == self)
        return error.InvalidParameter;

    // Remove from process capability list.
    var prev: ?*Capability = null;
    var curr: ?*Capability = self.process_caps_head;
    while (curr) |c| {
        if (c == target_process_capability) {
            if (prev) |p| {
                p.next = target_process_capability.next;
            } else {
                self.process_caps_head = target_process_capability.next;
            }
            break;
        }

        prev = c;
        curr = c.next;
    } else @panic("process capability not in list");

    target_process_capability.free();
    return target_process;
}

pub fn shareProcess(
    self: *Process,
    target_process_handle: Handle,
    recipient_process: *Process,
    permissions: libt.syscall.ProcessPermissions,
    current_thread: *Thread,
) !Handle {
    const target_process: *Process = blk: {
        self.lock.lock();
        defer self.lock.unlock();

        if (recipient_process == self)
            return error.InvalidParameter;

        const target_process_capability = try Capability.get(target_process_handle, self);
        if (permissions.control and !target_process_capability.permissions.control)
            return error.NoPermission;

        const process = try target_process_capability.process(self);
        process.ref();
        break :blk process;
    };
    defer target_process.unref(current_thread);
    return recipient_process.receiveProcess(target_process, permissions);
}

fn receiveProcess(
    self: *Process,
    target_process: *Process,
    permissions: libt.syscall.ProcessPermissions,
) !Handle {
    self.lock.lock();
    defer self.lock.unlock();

    if (self.hasProcess(target_process)) |old_capability| {
        const old_permissions = &old_capability.permissions;
        old_permissions.* = .{
            .control = old_permissions.control or permissions.control,
        };

        return old_capability.toHandle();
    } else {
        const new_capability = try Capability.allocate();
        new_capability.owner = self;
        new_capability.permissions = .{
            .control = permissions.control,
        };
        new_capability.object = .{ .process = target_process };
        new_capability.start_address = null;
        target_process.ref();

        // Prepend to process capability list.
        new_capability.next = self.process_caps_head;
        self.process_caps_head = new_capability;

        return new_capability.toHandle();
    }
}

fn hasProcess(self: *Process, other: *Process) ?*Capability {
    var cap: ?*Capability = self.process_caps_head;
    while (cap) |c| : (cap = c.next) {
        if (c.object.process == other)
            return c;
    }
    return null;
}

pub fn translate(self: *Process, virtual_address: UserVirtualAddress) !PhysicalAddress {
    self.lock.lock();
    defer self.lock.unlock();

    var cap: ?*Capability = self.mapped_region_caps_head;
    while (cap) |c| : (cap = c.next) {
        // if (cap.start_address >= virtual_address)
        //     break;
        if (c.contains(virtual_address)) |physical_address| {
            return physical_address;
        } else |err| {
            switch (err) {
                error.No => continue,
                error.InvalidType => @panic(""),
            }
        }
    }
    return error.NotMapped;
}

pub fn allocateRegion(
    self: *Process,
    size: usize,
    permissions: libt.syscall.RegionPermissions,
    physical_address: PhysicalAddress,
) !Handle {
    // RISC-V has no write-only pages.
    if (permissions.write and !permissions.read)
        return error.InvalidParameter;

    self.lock.lock();
    defer self.lock.unlock();

    const region = try Region.allocate(size, physical_address);
    errdefer region.unref();

    const capability = try Capability.allocate();
    capability.owner = self;
    capability.permissions = .{
        .read = permissions.read,
        .write = permissions.write,
        .execute = permissions.execute,
    };
    capability.object = .{ .region = region };
    capability.start_address = null;

    // Prepend to unmapped region capability list.
    capability.next = self.unmapped_region_caps_head;
    self.unmapped_region_caps_head = capability;

    return capability.toHandle();
}

pub fn freeRegion(self: *Process, target_region_handle: Handle) !void {
    const target_region = try self.removeRegion(target_region_handle);
    target_region.unref();
}

fn removeRegion(self: *Process, target_region_handle: Handle) !*Region {
    self.lock.lock();
    defer self.lock.unlock();

    const target_region_capability = try Capability.get(target_region_handle, self);
    const target_region = try target_region_capability.region();
    if (target_region_capability.start_address != null)
        return error.Mapped;

    // Remove from unmapped region capability list.
    var prev: ?*Capability = null;
    var curr: ?*Capability = self.unmapped_region_caps_head;
    while (curr) |c| {
        if (c == target_region_capability) {
            if (prev) |p| {
                p.next = target_region_capability.next;
            } else {
                self.unmapped_region_caps_head = target_region_capability.next;
            }
            break;
        }

        prev = c;
        curr = c.next;
    } else @panic("region capability not in list");

    target_region_capability.free();
    return target_region;
}

pub fn shareRegion(
    self: *Process,
    target_region_handle: Handle,
    recipient_process: *Process,
    permissions: libt.syscall.RegionPermissions,
) !Handle {
    if (permissions.write and !permissions.read)
        return error.InvalidParameter;

    const target_region: *Region = blk: {
        self.lock.lock();
        defer self.lock.unlock();

        if (recipient_process == self)
            return error.InvalidParameter;

        const target_region_capability = try Capability.get(target_region_handle, self);
        if (permissions.read and !target_region_capability.permissions.read)
            return error.NoPermission;
        if (permissions.write and !target_region_capability.permissions.write)
            return error.NoPermission;
        if (permissions.execute and !target_region_capability.permissions.execute)
            return error.NoPermission;

        const region = try target_region_capability.region();
        region.ref();
        break :blk region;
    };
    defer target_region.unref();
    return recipient_process.receiveRegion(target_region, permissions);
}

fn receiveRegion(
    self: *Process,
    target_region: *Region,
    permissions: libt.syscall.RegionPermissions,
) !Handle {
    self.lock.lock();
    defer self.lock.unlock();

    if (self.hasRegion(target_region)) |old_capability| {
        const old_permissions = &old_capability.permissions;
        old_permissions.* = .{
            .read = old_permissions.read or permissions.read,
            .write = old_permissions.write or permissions.write,
            .execute = old_permissions.execute or permissions.execute,
        };

        return old_capability.toHandle();
    } else {
        const new_capability = try Capability.allocate();
        new_capability.owner = self;
        new_capability.permissions = .{
            .read = permissions.read,
            .write = permissions.write,
            .execute = permissions.execute,
        };
        new_capability.object = .{ .region = target_region };
        new_capability.start_address = null;
        target_region.ref();

        // Prepend to unmapped region capability list.
        new_capability.next = self.unmapped_region_caps_head;
        self.unmapped_region_caps_head = new_capability;

        return new_capability.toHandle();
    }
}

fn hasRegion(self: *Process, other: *Region) ?*Capability {
    var cap: ?*Capability = self.unmapped_region_caps_head;
    while (cap) |c| : (cap = c.next) {
        if (c.object.region == other)
            return c;
    }

    cap = self.mapped_region_caps_head;
    while (cap) |c| : (cap = c.next) {
        if (c.object.region == other)
            return c;
    }

    return null;
}

pub fn mapRegion(self: *Process, target_region_handle: Handle, virtual_address: UserVirtualAddress) !UserVirtualAddress {
    self.lock.lock();
    defer self.lock.unlock();

    const target_region_capability = try Capability.get(target_region_handle, self);
    if (target_region_capability.object != .region)
        return error.InvalidType;
    if (target_region_capability.start_address != null)
        return error.Mapped;
    if (!mem.isAligned(virtual_address, @sizeOf(Page)))
        return error.InvalidParameter;

    const next = target_region_capability.next;

    const result = try if (virtual_address == 0)
        self.mapRegionWherever(target_region_capability)
    else
        self.mapRegionAt(target_region_capability, virtual_address);

    // Remove from unmapped regions caps list.
    var prev: ?*Capability = null;
    var curr: ?*Capability = self.unmapped_region_caps_head;
    while (curr) |c| {
        if (c == target_region_capability)
            break;
        prev = c;
        curr = c.next;
    } else @panic("");

    if (prev) |p| {
        p.next = next;
    } else {
        self.unmapped_region_caps_head = next;
    }

    return result;
}

/// Find the first large enough free space in the process address space that can hold the new region.
fn mapRegionWherever(self: *Process, region_capability: *Capability) !UserVirtualAddress {
    const region = region_capability.object.region;
    const region_size = region.sizeInBytes();

    // Skip the first page to avoid null pointer dereference problems.
    var candidate_address: UserVirtualAddress = @sizeOf(Page);
    var prev_cap: ?*Capability = null;
    var next_cap: ?*Capability = self.mapped_region_caps_head;
    while (next_cap) |nc| {
        if (nc.start_address.? - candidate_address >= region_size)
            break;
        candidate_address = nc.start_address.? + nc.object.region.sizeInBytes();
        prev_cap = nc;
        next_cap = nc.next;
    }
    if (candidate_address + region_size > mm.user_virtual_end) {
        log.warn("Process id={d} map failed because address space is reserved", .{self.id});
        return error.Reserved;
    }

    // Update the mapped region capability list.
    region_capability.next = next_cap;
    if (prev_cap) |pc| {
        pc.next = region_capability;
    } else {
        self.mapped_region_caps_head = region_capability;
    }

    region_capability.start_address = candidate_address;
    return candidate_address;
}

fn mapRegionAt(self: *Process, region_capability: *Capability, address: UserVirtualAddress) !UserVirtualAddress {
    // Find region capabilities that are mapped before (prev_cap) and after (next_cap) the new region.
    var addr: UserVirtualAddress = 0;
    var prev_cap: ?*Capability = null;
    var prev_size: usize = undefined;
    var next_cap: ?*Capability = self.mapped_region_caps_head;
    while (next_cap) |nc| {
        if (nc.start_address.? >= address)
            break;
        prev_size = nc.object.region.sizeInBytes();
        addr = nc.start_address.? + prev_size;
        prev_cap = nc;
        next_cap = nc.next;
    }

    // Check that the region mapping fits between the prev_cap and next_cap.
    const region = region_capability.object.region;
    const region_end = address +| region.sizeInBytes();
    if (prev_cap) |pc| {
        if (pc.start_address.? + prev_size > address) {
            log.warn("Process id={d} map failed because address space is reserved", .{self.id});
            return error.Reserved;
        }
    }
    if (next_cap) |nc| {
        if (region_end > nc.start_address.?) {
            log.warn("Process id={d} map failed because address space is reserved", .{self.id});
            return error.Reserved;
        }
    }

    // Check that the region mapping would not go past the user virtual address space end.
    if (region_end > mm.user_virtual_end) {
        log.warn("Process id={d} map failed because address space is reserved", .{self.id});
        return error.Reserved;
    }

    // Update the mapped region capabilities list.
    if (prev_cap) |pc| {
        pc.next = region_capability;
    } else {
        self.mapped_region_caps_head = region_capability;
    }
    region_capability.next = next_cap;

    region_capability.start_address = address;
    return address;
}

pub fn unmapRegion(self: *Process, virtual_address: UserVirtualAddress) !Handle {
    self.lock.lock();
    defer self.lock.unlock();

    // log.debug("Process id={d} is unmapping RegionEntry for Region index={d}", .{ self.id, region_entry.region.?.index() });
    var prev_cap: ?*Capability = null;
    var curr_cap: ?*Capability = self.mapped_region_caps_head;
    const region_capability: *Capability = while (curr_cap) |cc| {
        if (cc.start_address.? == virtual_address)
            break cc;
        if (cc.start_address.? > virtual_address)
            return error.InvalidParameter;

        prev_cap = cc;
        curr_cap = cc.next;
    } else return error.InvalidParameter;

    // Remove the region capability form the mapped region capabilities list.
    if (prev_cap) |pc| {
        pc.next = region_capability.next;
    } else {
        self.mapped_region_caps_head = region_capability.next;
    }

    // Prepend to unmapped region capability list.
    region_capability.next = self.unmapped_region_caps_head;
    self.unmapped_region_caps_head = region_capability;

    const virtual_slice = region_capability.virtualSlice() catch unreachable;
    self.page_table.unmapRange(virtual_slice);
    region_capability.start_address = null;
    sbi.rfence.remoteSFenceVMA(.all, @intFromPtr(virtual_slice.ptr), mem.sliceAsBytes(virtual_slice).len) catch @panic("remote TLB flush failed");
    return region_capability.toHandle();
}

pub fn readRegion(self: *Process, target_region_handle: Handle, current_process: *Process, to: UserVirtualAddress, offset: usize, length: usize) !void {
    const target_region = try self.refRegion(target_region_handle, .load);
    defer target_region.unref();
    try current_process.copyToUser(to, try target_region.slice(offset, length));
}

pub fn writeRegion(self: *Process, target_region_handle: Handle, current_process: *Process, from: UserVirtualAddress, offset: usize, length: usize) !void {
    const target_region = try self.refRegion(target_region_handle, .store);
    defer target_region.unref();
    try current_process.copyFromUser(try target_region.slice(offset, length), from);
}

fn refRegion(self: *Process, region_handle: Handle, kind: AccessKind) !*Region {
    self.lock.lock();
    defer self.lock.unlock();

    const region_capability = try Capability.get(region_handle, self);
    const region = try region_capability.region();
    if (!region_capability.allows(kind))
        return error.NoPermission;
    region.ref();
    return region;
}

pub fn refCountRegion(self: *Process, target_region_handle: Handle) !usize {
    self.lock.lock();
    defer self.lock.unlock();

    const target_region_capability = try Capability.get(target_region_handle, self);
    const target_region = try target_region_capability.region();
    return target_region.refCount();
}

pub fn sizeRegion(self: *Process, target_region_handle: Handle) !usize {
    self.lock.lock();
    defer self.lock.unlock();

    const target_region_capability = try Capability.get(target_region_handle, self);
    const target_region = try target_region_capability.region();
    return target_region.size;
}

pub fn allocateThread(
    self: *Process,
    target_process_handle: Handle,
    instruction_pointer: UserVirtualAddress,
    stack_pointer: UserVirtualAddress,
    priority: scheduler.Priority,
    a0: usize,
    a1: usize,
) !Handle {
    self.lock.lock();
    defer self.lock.unlock();

    const target_process_capability = try Capability.get(target_process_handle, self);
    const target_process = try target_process_capability.process(self);
    if (!target_process_capability.permissions.control)
        return error.NoPermission;

    const thread = try proc.allocateThread();
    errdefer proc.freeThread(thread);

    const capability = try Capability.allocate();
    capability.owner = self;
    capability.permissions = .{ .wait = true, .kill = true };
    capability.object = .{ .thread = thread };
    capability.start_address = null;

    // Prepend to thread capability list.
    capability.next = self.thread_caps_head;
    self.thread_caps_head = capability;

    thread.process = target_process;
    target_process.ref();
    thread.context.pc = instruction_pointer;
    thread.context.sp = stack_pointer;
    thread.context.a0 = a0;
    thread.context.a1 = a1;
    thread.priority = priority;
    scheduler.enqueue(thread);
    scheduler.wakeHarts(1);

    return capability.toHandle();
}

pub fn freeThread(self: *Process, target_thread_handle: Handle, current_thread: *Thread) !void {
    const target_thread = try self.removeThread(target_thread_handle);
    target_thread.unrefHandle(current_thread);
}

fn removeThread(self: *Process, target_thread_handle: Handle) !*Thread {
    self.lock.lock();
    defer self.lock.unlock();

    const target_thread_capability = try Capability.get(target_thread_handle, self);
    const target_thread = try target_thread_capability.thread();

    // Remove from thread capability list.
    var prev: ?*Capability = null;
    var curr: ?*Capability = self.thread_caps_head;
    while (curr) |c| {
        if (c == target_thread_capability) {
            if (prev) |p| {
                p.next = target_thread_capability.next;
            } else {
                self.thread_caps_head = target_thread_capability.next;
            }
            break;
        }

        prev = c;
        curr = c.next;
    } else @panic("thread capability not in list");

    target_thread_capability.free();
    return target_thread;
}

pub fn shareThread(
    self: *Process,
    target_thread_handle: Handle,
    recipient_process: *Process,
    permissions: libt.syscall.ThreadPermissions,
) !Handle {
    const target_thread: *Thread = blk: {
        self.lock.lock();
        defer self.lock.unlock();

        if (recipient_process == self)
            return error.InvalidParameter;

        const target_thread_capability = try Capability.get(target_thread_handle, self);
        if (permissions.wait and !target_thread_capability.permissions.wait)
            return error.NoPermission;
        if (permissions.kill and !target_thread_capability.permissions.kill)
            return error.NoPermission;

        const thread = try target_thread_capability.thread();
        thread.ref();
        break :blk thread;
    };
    defer target_thread.unref();
    return recipient_process.receiveThread(target_thread, permissions);
}

fn receiveThread(
    self: *Process,
    target_thread: *Thread,
    permissions: libt.syscall.ThreadPermissions,
) !Handle {
    self.lock.lock();
    defer self.lock.unlock();

    if (self.hasThread(target_thread)) |old_capability| {
        const old_permissions = &old_capability.permissions;
        old_permissions.* = .{
            .wait = old_permissions.wait or permissions.wait,
            .kill = old_permissions.kill or permissions.kill,
        };

        return old_capability.toHandle();
    } else {
        const new_capability = try Capability.allocate();
        new_capability.owner = self;
        new_capability.permissions = .{
            .wait = permissions.wait,
            .kill = permissions.kill,
        };
        new_capability.object = .{ .thread = target_thread };
        new_capability.start_address = null;
        target_thread.refHandle();

        // Prepend to thread capability list.
        new_capability.next = self.thread_caps_head;
        self.thread_caps_head = new_capability;

        return new_capability.toHandle();
    }
}

fn hasThread(self: *Process, thread: *Thread) ?*Capability {
    var cap: ?*Capability = self.thread_caps_head;
    while (cap) |c| : (cap = c.next) {
        if (c.object.thread == thread)
            return c;
    }
    return null;
}

pub fn killThread(self: *Process, target_thread_handle: Handle, current_thread: *Thread, exit_code: usize) !void {
    const target_thread = blk: {
        self.lock.lock();
        defer self.lock.unlock();

        const target_thread_capability = try Capability.get(target_thread_handle, self);
        const thread = try target_thread_capability.thread();
        if (!target_thread_capability.permissions.kill)
            return error.NoPermission;
        thread.ref();
        break :blk thread;
    };
    defer target_thread.unref();

    target_thread.kill(current_thread, exit_code);
}

pub const AccessKind = enum { load, store, execute };

pub fn handlePageFault(self: *Process, faulting_address: VirtualAddress, kind: AccessKind) bool {
    self.lock.lock();
    defer self.lock.unlock();

    log.debug("Process id={d} handling page fault for address 0x{x}", .{ self.id, faulting_address });

    const region_cap = self.findRegion(faulting_address, kind) orelse return false;
    const corresponding_address = region_cap.contains(faulting_address) catch unreachable;
    const virtual: ConstPagePtr = @ptrFromInt(mem.alignBackward(UserVirtualAddress, faulting_address, @sizeOf(Page)));
    const physical: ConstPageFramePtr = @ptrFromInt(mem.alignBackward(PhysicalAddress, corresponding_address, @sizeOf(Page)));

    if (region_cap.permissions.execute)
        sbi.rfence.remoteFenceI(.all) catch @panic("remote instruction cache flush failed");

    self.page_table.map(virtual, physical, .{
        .valid = true,
        .readable = region_cap.permissions.read,
        .writable = region_cap.permissions.write,
        .executable = region_cap.permissions.execute,
        .user = true,
        .global = false,
    }) catch {
        log.warn("Process id={d} ran out of memory while handling a page fault", .{self.id});
        return false;
    };
    riscv.@"sfence.vma"(faulting_address, null);
    return true;
}

pub fn copyFromUser(self: *Process, to: []u8, from: UserVirtualAddress) !void {
    self.lock.lock();
    defer self.lock.unlock();

    var copied: usize = 0;
    while (copied < to.len) {
        const source = try self.userMemory(from +| copied, .load);
        const length = @min(source.len, to.len - copied);
        _ = memmove(to[copied..].ptr, source.ptr, length);
        copied += length;
    }
}

pub fn copyToUser(self: *Process, to: UserVirtualAddress, from: []const u8) !void {
    self.lock.lock();
    defer self.lock.unlock();

    var copied: usize = 0;
    while (copied < from.len) {
        const dest = try self.userMemory(to +| copied, .store);
        const length = @min(dest.len, from.len - copied);
        _ = memmove(dest.ptr, from[copied..].ptr, length);
        copied += length;
    }
}

// From compiler_rt. The buffers can overlap if a process copies a region to its
// own mapping of it, which @memcpy does not allow.
extern fn memmove(dest: [*]u8, source: [*]const u8, length: usize) [*]u8;

/// Returns the memory from the address to the end of its region, as mapped in
/// the kernel. The process lock must be held while using it.
pub fn userMemory(self: *Process, address: UserVirtualAddress, kind: AccessKind) ![]u8 {
    const region_cap = self.findRegion(address, kind) orelse return error.InvalidParameter;
    const region = region_cap.object.region;
    const offset = address - region_cap.start_address.?;
    return region.slice(offset, region.sizeInBytes() - offset);
}

/// Finds the mapped region that contains the address and allows the access.
fn findRegion(self: *Process, address: VirtualAddress, kind: AccessKind) ?*Capability {
    var region_cap: ?*Capability = self.mapped_region_caps_head;
    while (region_cap) |rc| : (region_cap = rc.next) {
        _ = rc.contains(address) catch continue;
        if (rc.allows(kind))
            return rc;
        log.warn("Process id={d} has no {s} permission for address 0x{x}", .{ self.id, @tagName(kind), address });
        return null;
    }
    log.warn("Process id={d} tried to access unmapped address 0x{x}", .{ self.id, address });
    return null;
}

pub fn allocateInterrupt(self: *Process, source: u32) !Handle {
    if (!trap.Plic.isValidSource(source))
        return error.InvalidParameter;

    self.lock.lock();
    defer self.lock.unlock();

    const capability = try Capability.allocate();
    capability.owner = self;
    capability.permissions = .{};
    capability.object = .{ .interrupt = source };
    capability.start_address = null;

    // Prepend to interrupt capability list.
    capability.next = self.interrupt_caps_head;
    self.interrupt_caps_head = capability;

    return capability.toHandle();
}

pub fn interruptSource(self: *Process, interrupt_handle: Handle) !u32 {
    self.lock.lock();
    defer self.lock.unlock();

    const capability = try Capability.get(interrupt_handle, self);
    return capability.interrupt();
}
