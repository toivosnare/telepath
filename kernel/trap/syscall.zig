const std = @import("std");
const log = std.log.scoped(.@"trap.syscall");
const math = std.math;
const mem = std.mem;
const libt = @import("libt");
const syscall = libt.syscall;
const Handle = libt.Handle;
const proc = @import("../proc.zig");
const Process = proc.Process;
const Thread = proc.Thread;
const Capability = proc.Capability;

pub const ProcessAllocateError = syscall.ProcessAllocateError;
pub fn processAllocate(thread: *Thread) ProcessAllocateError!usize {
    log.debug("processAllocate", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const calling_process = thread.process;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    return usizeFromHandle(try owner_process.allocateProcess());
}

pub const ProcessFreeError = syscall.ProcessFreeError;
pub fn processFree(thread: *Thread) ProcessFreeError!usize {
    log.debug("processFree", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const target_process_handle = handleFromUsize(thread.context.a2);
    const calling_process = thread.process;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    try owner_process.freeProcess(target_process_handle, thread);
    return 0;
}

pub const ProcessShareError = syscall.ProcessShareError;
pub fn processShare(thread: *Thread) ProcessShareError!usize {
    log.debug("processShare", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const target_process_handle = handleFromUsize(thread.context.a2);
    const recipient_process_handle = handleFromUsize(thread.context.a3);
    const permissions: libt.syscall.ProcessPermissions = @bitCast(thread.context.a4);
    const calling_process = thread.process;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    const recipient_process = try getRecipientProcess(calling_process, recipient_process_handle);
    defer recipient_process.unref(thread);
    return usizeFromHandle(try owner_process.shareProcess(target_process_handle, recipient_process, permissions, thread));
}

pub const ProcessTranslateError = syscall.ProcessTranslateError;
pub fn processTranslate(thread: *Thread) ProcessTranslateError!usize {
    log.debug("processTranslate", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const virtual_address = thread.context.a2;
    const calling_process = thread.process;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    return owner_process.translate(virtual_address);
}

pub const RegionAllocateError = syscall.RegionAllocateError;
pub fn regionAllocate(thread: *Thread) RegionAllocateError!usize {
    log.debug("regionAllocate", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const size = thread.context.a2;
    const permissions: libt.syscall.RegionPermissions = @bitCast(thread.context.a3);
    const physical_address = thread.context.a4;
    const calling_process = thread.process;

    // Init gives the device memory to the drivers.
    if (physical_address != 0 and calling_process != &proc.process_table[0].process)
        return error.NoPermission;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    return usizeFromHandle(try owner_process.allocateRegion(size, permissions, physical_address));
}

pub const RegionFreeError = syscall.RegionFreeError;
pub fn regionFree(thread: *Thread) RegionFreeError!usize {
    log.debug("regionFree", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const target_region_handle = handleFromUsize(thread.context.a2);
    const calling_process = thread.process;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    try owner_process.freeRegion(target_region_handle);
    return 0;
}

pub const RegionShareError = syscall.RegionShareError;
pub fn regionShare(thread: *Thread) RegionShareError!usize {
    log.debug("regionShare", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const target_region_handle = handleFromUsize(thread.context.a2);
    const recipient_process_handle = handleFromUsize(thread.context.a3);
    const permissions: libt.syscall.RegionPermissions = @bitCast(thread.context.a4);
    const calling_process = thread.process;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    const recipient_process = try getRecipientProcess(calling_process, recipient_process_handle);
    defer recipient_process.unref(thread);
    return usizeFromHandle(try owner_process.shareRegion(target_region_handle, recipient_process, permissions));
}

pub const RegionMapError = syscall.RegionMapError;
pub fn regionMap(thread: *Thread) RegionMapError!usize {
    log.debug("regionMap", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const target_region_handle = handleFromUsize(thread.context.a2);
    const virtual_address = thread.context.a3;
    const calling_process = thread.process;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    return owner_process.mapRegion(target_region_handle, virtual_address);
}

pub const RegionUnmapError = syscall.RegionUnmapError;
pub fn regionUnmap(thread: *Thread) RegionUnmapError!usize {
    log.debug("regionUnmap", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const virtual_address = thread.context.a2;
    const calling_process = thread.process;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    return usizeFromHandle(try owner_process.unmapRegion(virtual_address));
}

pub const RegionReadError = syscall.RegionReadError;
pub fn regionRead(thread: *Thread) RegionReadError!usize {
    log.debug("regionRead", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const target_region_handle = handleFromUsize(thread.context.a2);
    const to = thread.context.a3;
    const offset = thread.context.a4;
    const length = thread.context.a5;
    const calling_process = thread.process;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    try owner_process.readRegion(target_region_handle, calling_process, to, offset, length);
    return 0;
}

pub const RegionWriteError = syscall.RegionWriteError;
pub fn regionWrite(thread: *Thread) RegionWriteError!usize {
    log.debug("regionWrite", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const target_region_handle = handleFromUsize(thread.context.a2);
    const from = thread.context.a3;
    const offset = thread.context.a4;
    const length = thread.context.a5;
    const calling_process = thread.process;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    try owner_process.writeRegion(target_region_handle, calling_process, from, offset, length);
    return 0;
}

pub const RegionRefCountError = syscall.RegionRefCountError;
pub fn regionRefCount(thread: *Thread) RegionRefCountError!usize {
    log.debug("regionRefCount", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const target_region_handle = handleFromUsize(thread.context.a2);
    const calling_process = thread.process;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    return owner_process.refCountRegion(target_region_handle);
}

pub const RegionSizeError = syscall.RegionSizeError;
pub fn regionSize(thread: *Thread) RegionSizeError!usize {
    log.debug("regionSize", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const target_region_handle = handleFromUsize(thread.context.a2);
    const calling_process = thread.process;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    return owner_process.sizeRegion(target_region_handle);
}

pub const ThreadAllocateError = syscall.ThreadAllocateError;
pub fn threadAllocate(thread: *Thread) ThreadAllocateError!usize {
    log.debug("threadAllocate", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const target_process_handle = handleFromUsize(thread.context.a2);
    const instruction_pointer = thread.context.a3;
    const stack_pointer = thread.context.a4;
    const a0 = thread.context.a6;
    const a1 = thread.context.a7;
    const calling_process = thread.process;

    const priority = math.cast(proc.scheduler.Priority, thread.context.a5) orelse return error.InvalidParameter;
    if (priority > thread.priority)
        return error.InvalidParameter;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    return usizeFromHandle(try owner_process.allocateThread(target_process_handle, instruction_pointer, stack_pointer, priority, a0, a1));
}

pub const ThreadFreeError = syscall.ThreadFreeError;
pub fn threadFree(thread: *Thread) ThreadFreeError!usize {
    log.debug("threadFree", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const target_process_handle = handleFromUsize(thread.context.a2);
    const calling_process = thread.process;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    try owner_process.freeThread(target_process_handle, thread);
    return 0;
}

pub const ThreadShareError = syscall.ThreadShareError;
pub fn threadShare(thread: *Thread) ThreadShareError!usize {
    log.debug("threadShare", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const target_thread_handle = handleFromUsize(thread.context.a2);
    const recipient_process_handle = handleFromUsize(thread.context.a3);
    const permissions: libt.syscall.ThreadPermissions = @bitCast(thread.context.a4);
    const calling_process = thread.process;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    const recipient_process = try getRecipientProcess(calling_process, recipient_process_handle);
    defer recipient_process.unref(thread);
    return usizeFromHandle(try owner_process.shareThread(target_thread_handle, recipient_process, permissions));
}

pub const ThreadKillError = syscall.ThreadKillError;
pub fn threadKill(thread: *Thread) ThreadKillError!usize {
    log.debug("threadKill", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const target_thread_handle = handleFromUsize(thread.context.a2);
    const exit_code = thread.context.a3;
    const calling_process = thread.process;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    try owner_process.killThread(target_thread_handle, thread, exit_code);
    return 0;
}

pub fn exit(thread: *Thread) noreturn {
    log.debug("exit", .{});
    const exit_code = thread.context.a1;
    const hart_index = thread.context.hart_index;
    if (thread.process == &proc.process_table[0].process)
        log.warn("Init exited with code {d}", .{exit_code});
    thread.exit(exit_code);
    proc.scheduler.scheduleNext(null, hart_index);
}

pub const SynchronizeError = syscall.SynchronizeError;
pub fn synchronize(thread: *Thread) SynchronizeError!usize {
    log.debug("synchronize", .{});
    const signals_count = thread.context.a1;
    const signals_int = thread.context.a2;
    const events_count = thread.context.a3;
    const events_int = thread.context.a4;
    const timeout_us = thread.context.a5;

    const signals = try userSlice(syscall.WakeSignal, signals_int, signals_count);
    const events = try userSlice(syscall.WaitEvent, events_int, events_count);
    return thread.synchronize(signals, events, timeout_us);
}

pub const AckError = syscall.AckError;
pub fn ack(thread: *Thread) AckError!usize {
    log.debug("ack", .{});
    const interrupt_handle = handleFromUsize(thread.context.a1);
    try thread.ack(interrupt_handle);
    return 0;
}

pub const InterruptAllocateError = syscall.InterruptAllocateError;
pub fn interruptAllocate(thread: *Thread) InterruptAllocateError!usize {
    log.debug("interruptAllocate", .{});
    const owner_process_handle = handleFromUsize(thread.context.a1);
    const source = math.cast(u32, thread.context.a2) orelse return error.InvalidParameter;
    const calling_process = thread.process;

    // Init gives the interrupts to the drivers.
    if (calling_process != &proc.process_table[0].process)
        return error.NoPermission;

    const owner_process = try getProcess(calling_process, owner_process_handle);
    defer owner_process.unref(thread);
    return usizeFromHandle(try owner_process.allocateInterrupt(source));
}

/// The elements must be accessed with Process.copyFromUser and Process.copyToUser.
fn userSlice(comptime T: type, address: usize, len: usize) ![]T {
    if (address == 0)
        return &.{};
    if (!mem.isAligned(address, @alignOf(T)))
        return error.InvalidParameter;
    return @as([*]T, @ptrFromInt(address))[0..len];
}

fn usizeFromHandle(handle: Handle) usize {
    return @intCast(@intFromEnum(handle));
}

fn handleFromUsize(@"usize": usize) Handle {
    return @enumFromInt(@"usize");
}

/// The caller must release the reference to the returned process.
fn getProcess(owner_process: *Process, process_handle: Handle) !*Process {
    owner_process.lock.lock();
    defer owner_process.lock.unlock();

    const process_capability = try Capability.get(process_handle, owner_process);
    const process = try process_capability.process(owner_process);
    if (!process_capability.permissions.control)
        return error.NoPermission;
    process.ref();
    return process;
}

/// Sharing with a process does not require the control permission.
/// The caller must release the reference to the returned process.
fn getRecipientProcess(owner_process: *Process, process_handle: Handle) !*Process {
    owner_process.lock.lock();
    defer owner_process.lock.unlock();

    const process_capability = try Capability.get(process_handle, owner_process);
    const process = try process_capability.process(owner_process);
    process.ref();
    return process;
}
