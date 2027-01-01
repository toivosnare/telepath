const std = @import("std");
const atomic = std.atomic;
const assert = std.debug.assert;
const log = std.log.scoped(.@"proc.Thread");
const mem = std.mem;
const sbi = @import("sbi");
const libt = @import("libt");
const Spinlock = libt.sync.Spinlock;
const Handle = libt.Handle;
const mm = @import("../mm.zig");
const PhysicalAddress = mm.PhysicalAddress;
const VirtualAddress = mm.VirtualAddress;
const trap = @import("../trap.zig");
const proc = @import("../proc.zig");
const scheduler = proc.scheduler;
const Process = proc.Process;
const Capability = proc.Capability;
const Thread = @This();

lock: Spinlock,
/// One reference for each handle, one for the thread itself until it has exited
/// and one for each temporary user. The thread is freed when this reaches zero.
ref_count: atomic.Value(usize),
/// The thread is killed when this reaches zero.
handle_count: atomic.Value(usize),
id: Id,
process: *Process,
state: State,
context: Context,
priority: scheduler.Priority,
scheduler_next: ?*Thread,
/// Protects waiters_head and the transition to the exited state.
waiters_lock: Spinlock,
waiters_head: ?*WaitNode,
exit_code: usize,
wait_nodes: [max_wait_nodes]WaitNode,
wait_events: []libt.syscall.WaitEvent,
wait_timeout_next: ?*Thread,
wait_timeout_time: u64,
/// Interrupt that has been received but not yet acknowledged.
unacked_interrupt: ?UnackedInterrupt,

pub const UnackedInterrupt = struct {
    source: u32,
    hart_index: proc.Hart.Index,
};

const max_wait_nodes = 16;

pub const Id = usize;

pub const State = enum {
    invalid,
    ready,
    waiting,
    running,
    /// Killed, but still on a hart. That hart will finish the exit.
    killed,
    exited,
};

pub const Context = extern struct {
    pc: usize,
    ra: usize,
    sp: usize,
    gp: usize,
    tp: usize,
    t0: usize,
    t1: usize,
    t2: usize,
    s0: usize,
    s1: usize,
    a0: usize,
    a1: usize,
    a2: usize,
    a3: usize,
    a4: usize,
    a5: usize,
    a6: usize,
    a7: usize,
    s2: usize,
    s3: usize,
    s4: usize,
    s5: usize,
    s6: usize,
    s7: usize,
    s8: usize,
    s9: usize,
    s10: usize,
    s11: usize,
    t3: usize,
    t4: usize,
    t5: usize,
    t6: usize,
    hart_index: proc.Hart.Index,
    f: [32]u64,
    fcsr: usize,

    pub fn thread(self: *Context) *Thread {
        return @fieldParentPtr("context", self);
    }
};

pub const WaitNode = struct {
    result: ?usize,
    payload: union(Tag) {
        none: void,
        futex: struct {
            address: PhysicalAddress,
            next: ?*WaitNode,
        },
        thread: struct {
            thread: *Thread,
            next: ?*WaitNode,
        },
        interrupt: struct {
            source: u32,
            next: ?*WaitNode,
        },
    },

    pub const Tag = enum {
        none,
        futex,
        thread,
        interrupt,
    };
};

pub fn ref(self: *Thread) void {
    _ = self.ref_count.fetchAdd(1, .monotonic);
}

pub fn unref(self: *Thread) void {
    if (self.ref_count.fetchSub(1, .acq_rel) == 1)
        proc.freeThread(self);
}

pub fn refHandle(self: *Thread) void {
    self.ref();
    _ = self.handle_count.fetchAdd(1, .monotonic);
}

/// Must be called with only the lock of the current thread held, or with no
/// locks held if current_thread is null.
pub fn unrefHandle(self: *Thread, current_thread: ?*Thread) void {
    if (self.handle_count.fetchSub(1, .acq_rel) == 1)
        self.kill(current_thread, libt.syscall.packResult(error.Crashed));
    self.unref();
}

/// Must be called with only the lock of the current thread held, or with no
/// locks held if current_thread is null. The caller must have a reference to the
/// thread.
pub fn kill(self: *Thread, current_thread: ?*Thread, exit_code: usize) void {
    if (self != current_thread) {
        // The other thread might be trying to lock the current thread.
        while (!self.lock.tryLock()) {
            if (current_thread) |ct| ct.lock.unlock();
            // Add some delay.
            for (0..10) |i| mem.doNotOptimizeAway(i);
            if (current_thread) |ct| ct.lock.lock();
        }
    }

    const stopped = self.state == .ready or self.state == .waiting;
    switch (self.state) {
        .invalid => unreachable,
        .ready => scheduler.remove(self),
        .waiting => {
            self.waitRemove();
            proc.timeout.remove(self);
        },
        .running => {
            self.state = .killed;
            self.exit_code = exit_code;
            sendIPI(@as(usize, 1) << @intCast(proc.harts[self.context.hart_index].id));
        },
        .killed, .exited => {},
    }
    if (stopped)
        self.finish(exit_code);
    if (self != current_thread)
        self.lock.unlock();
    if (stopped) {
        self.process.unref(current_thread);
        self.unref();
    }
}

/// Must be called by the hart running the thread with the thread lock held.
/// The lock is released and the thread must not be used afterwards.
pub fn exit(self: *Thread, exit_code: usize) void {
    self.finish(exit_code);
    self.lock.unlock();
    self.process.unref(null);
    self.unref();
}

/// Must be called by the hart running the thread with the thread lock held.
/// If the thread has been killed, finishes the exit and returns false.
pub fn checkAlive(self: *Thread) bool {
    if (self.state != .killed)
        return true;
    self.exit(self.exit_code);
    return false;
}

fn finish(self: *Thread, exit_code: usize) void {
    if (self.unacked_interrupt) |unacked| {
        proc.interrupt.complete(self, unacked.source, unacked.hart_index);
        self.unacked_interrupt = null;
    }

    self.waiters_lock.lock();
    self.exit_code = exit_code;
    self.state = .exited;

    while (self.waiters_head) |wait_node| {
        const owner = proc.threadFromWaitNode(wait_node);
        if (!owner.lock.tryLock()) {
            self.waiters_lock.unlock();
            // Add some delay.
            for (0..10) |i| mem.doNotOptimizeAway(i);
            self.waiters_lock.lock();
            continue;
        }
        assert(wait_node.payload.thread.thread == self);
        self.waiters_head = wait_node.payload.thread.next;
        self.waiters_lock.unlock();

        owner.waitComplete(wait_node, exit_code);
        scheduler.enqueue(owner);
        owner.lock.unlock();
        scheduler.wakeHarts(1);
        self.unref();

        self.waiters_lock.lock();
    }
    self.waiters_lock.unlock();
}

pub fn synchronize(self: *Thread, signals: []libt.syscall.WakeSignal, events: []libt.syscall.WaitEvent, timeout_us: usize) !usize {
    if (events.len > max_wait_nodes)
        return error.InvalidParameter;

    var waken_thread_count: usize = 0;
    for (signals) |*user_signal| {
        var signal: libt.syscall.WakeSignal = undefined;
        try self.process.copyFromUser(mem.asBytes(&signal), @intFromPtr(user_signal));
        waken_thread_count += try proc.Futex.wake(self, @intFromPtr(signal.address), signal.count);
    }

    defer {
        self.waitRemove();
        self.waitClear();
        scheduler.wakeHarts(waken_thread_count);
    }

    self.wait_events = events;
    for (0.., self.wait_events, self.waitNodes()) |event_index, *user_event, *node| {
        node.result = null;
        node.payload = .{ .none = {} };

        var event: libt.syscall.WaitEvent = undefined;
        try self.process.copyFromUser(mem.asBytes(&event), @intFromPtr(user_event));
        const result_or_error = switch (event.tag) {
            .futex => blk: {
                const virtual_address = @intFromPtr(event.payload.futex.address);
                const expected_value = event.payload.futex.expected_value;
                break :blk proc.Futex.wait(self, node, virtual_address, expected_value);
            },
            .thread => blk: {
                const thread_handle = event.payload.thread;
                break :blk self.waitThread(node, thread_handle);
            },
            .interrupt => blk: {
                const interrupt_handle = event.payload.interrupt;
                break :blk self.waitInterrupt(node, interrupt_handle);
            },
            else => error.InvalidParameter,
        };
        if (result_or_error) |res| {
            if (res) |r| {
                try self.process.copyToUser(@intFromPtr(&user_event.result), mem.asBytes(&r));
                return event_index;
            }
        } else |err| {
            try self.process.copyToUser(@intFromPtr(&user_event.result), mem.asBytes(&libt.syscall.packResult(err)));
            return event_index;
        }
    }

    if (timeout_us == 0) {
        if (events.len == 0)
            return waken_thread_count;

        return error.Timeout;
    }

    proc.timeout.wait(self, timeout_us);
    self.state = .waiting;
    const hart_index = self.context.hart_index;
    self.lock.unlock();

    // One of the waken threads can be run on this hart so do not wake up an extra hart.
    scheduler.wakeHarts(waken_thread_count -| 1);

    log.debug("Thread id={d} is waiting with {d} events", .{ self.id, events.len });
    scheduler.scheduleNext(null, hart_index);
}

pub fn sendIPI(hart_mask: usize) void {
    sbi.ipi.sendIPI(.{ .mask = .{
        .mask = hart_mask,
        .base = 0,
    } }) catch @panic("sending an IPI failed");
}

fn waitThread(self: *Thread, wait_node: *WaitNode, thread_handle: Handle) !?usize {
    const thread = blk: {
        self.process.lock.lock();
        defer self.process.lock.unlock();

        const thread_capability = try Capability.get(thread_handle, self.process);
        const thread = try thread_capability.thread();
        if (!thread_capability.permissions.wait)
            return error.NoPermission;
        thread.ref();
        break :blk thread;
    };
    log.debug("Thread id={d} is waiting on Thread id={d}", .{ self.id, thread.id });
    thread.waiters_lock.lock();
    if (thread.state == .exited) {
        const exit_code = thread.exit_code;
        thread.waiters_lock.unlock();
        thread.unref();
        return exit_code;
    }

    wait_node.payload = .{ .thread = .{ .thread = thread, .next = thread.waiters_head } };
    thread.waiters_head = wait_node;
    thread.waiters_lock.unlock();
    return null;
}

fn waitInterrupt(self: *Thread, wait_node: *WaitNode, interrupt_handle: Handle) !?usize {
    const source = try self.process.interruptSource(interrupt_handle);
    log.debug("Thread id={d} waiting on interrupt source=0x{x}", .{ self.id, source });
    const hart_index = self.context.hart_index;
    wait_node.payload = .{ .interrupt = .{ .source = source, .next = null } };
    proc.interrupt.wait(wait_node, source, hart_index);
    return null;
}

pub fn waitComplete(self: *Thread, wait_node: *WaitNode, result: usize) void {
    log.debug("WaitNode of Thread id={d} is complete", .{self.id});
    assert(proc.threadFromWaitNode(wait_node) == self);
    wait_node.result = result;
    self.waitRemove();
    proc.timeout.remove(self);
}

fn waitThreadRemove(wait_node: *WaitNode) void {
    const waitee = wait_node.payload.thread.thread;
    waitee.waiters_lock.lock();

    var prev: ?*WaitNode = null;
    var curr: ?*WaitNode = waitee.waiters_head;
    const found = while (curr) |c| {
        if (c == wait_node) {
            if (prev) |p| {
                p.payload.thread.next = wait_node.payload.thread.next;
            } else {
                waitee.waiters_head = wait_node.payload.thread.next;
            }
            break true;
        }
        prev = c;
        curr = c.payload.thread.next;
    } else false;

    waitee.waiters_lock.unlock();
    if (found)
        waitee.unref();
}

pub fn waitRemove(self: *Thread) void {
    log.debug("Thread id={d} clearing WaitNodes", .{self.id});
    for (self.waitNodes()) |*wait_node| {
        if (wait_node.result) |_|
            continue;
        switch (wait_node.payload) {
            .none => {},
            .futex => proc.Futex.remove(self, wait_node.payload.futex.address),
            .thread => waitThreadRemove(wait_node),
            .interrupt => proc.interrupt.remove(wait_node),
        }
        wait_node.payload = .{ .none = {} };
    }
}

pub fn waitCopyResult(self: *Thread) void {
    log.debug("Thread id={d} copying wait result to user", .{self.id});

    for (0.., self.waitNodes(), self.wait_events) |index, *node, *event| {
        if (node.result) |r| {
            self.context.a0 = if (self.process.copyToUser(@intFromPtr(&event.result), mem.asBytes(&r))) index else |err| libt.syscall.packResult(err);
            break;
        }
    }
    self.waitClear();
}

pub fn waitClear(self: *Thread) void {
    log.debug("Thread id={d} clearing wait state", .{self.id});
    for (&self.wait_nodes) |*wait_node| {
        wait_node.result = null;
        wait_node.payload = .{ .none = {} };
    }
    self.wait_events = &.{};
    self.wait_timeout_next = null;
    self.wait_timeout_time = 0;
}

fn waitNodes(self: *Thread) []WaitNode {
    return (&self.wait_nodes)[0..self.wait_events.len];
}

pub fn ack(self: *Thread, interrupt_handle: Handle) !void {
    const source = try self.process.interruptSource(interrupt_handle);
    const unacked = self.unacked_interrupt orelse return error.InvalidParameter;
    if (unacked.source != source)
        return error.InvalidParameter;
    self.unacked_interrupt = null;
    proc.interrupt.complete(self, unacked.source, unacked.hart_index);
}

pub fn handlePageFault(self: *Thread, faulting_address: VirtualAddress, kind: Process.AccessKind) noreturn {
    if (self.process.handlePageFault(faulting_address, kind)) {
        scheduler.scheduleCurrent(self);
    } else {
        const hart_index = self.context.hart_index;
        self.exit(libt.syscall.packResult(error.Crashed));
        scheduler.scheduleNext(null, hart_index);
    }
}
