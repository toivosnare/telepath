const std = @import("std");
const assert = std.debug.assert;
const log = std.log.scoped(.@"proc.scheduler");
const mem = std.mem;
const sbi = @import("sbi");
const libt = @import("libt");
const Spinlock = libt.sync.Spinlock;
const entry = @import("../entry.zig");
const riscv = @import("../riscv.zig");
const mm = @import("../mm.zig");
const PhysicalPageNumber = mm.PhysicalPageNumber;
const proc = @import("../proc.zig");
const Hart = proc.Hart;
const Process = proc.Process;
const Thread = proc.Thread;

const quantum_us: usize = 50_000;
// const quantum_us: usize = 1_000_000;
const priority_level_count = 8;

pub const Priority = std.math.IntFittingRange(0, priority_level_count - 1);
pub const max_priority: Priority = priority_level_count - 1;

const Queue = struct {
    head: ?*Thread = null,
    tail: ?*Thread = null,
};

var lock: Spinlock = .{};
var queues: [priority_level_count]Queue = [_]Queue{.{}} ** priority_level_count;

pub fn startTimer(hart_index: Hart.Index, next_timeout: u64) void {
    const now = riscv.time.read();
    const quantum_end = proc.harts[hart_index].quantum_end;
    sbi.time.setTimer(@min(next_timeout, if (quantum_end > now) quantum_end else now + proc.ticks_per_us * quantum_us));
}

pub fn schedule(current_thread: ?*Thread, next_thread: *Thread, hart_index: Hart.Index) noreturn {
    log.debug("Scheduling Thread id={d} on hart index={d}", .{ next_thread.id, hart_index });
    proc.harts[hart_index].idling = false;
    switchContext(current_thread, next_thread, hart_index);
    if (current_thread == null)
        riscv.sstatus.clear(.spp);
    returnToUserspace(&next_thread.context);
}

pub fn scheduleNext(current_thread: ?*Thread, hart_index: Hart.Index) noreturn {
    // Threads of the same priority can run only after the current thread has used its quantum.
    const quantum_left = riscv.time.read() < proc.harts[hart_index].quantum_end;
    const min_priority = if (current_thread) |ct| @as(usize, ct.priority) + @intFromBool(quantum_left) else 0;
    var priority: usize = priority_level_count;
    lock.lock();

    const next_thread = while (priority > min_priority) {
        priority -= 1;
        const queue = &queues[priority];
        if (queue.head) |head| {
            if (!head.lock.tryLock()) {
                lock.unlock();
                // Add some delay.
                for (0..10) |i| mem.doNotOptimizeAway(i);
                priority = priority_level_count;
                lock.lock();
                continue;
            }
            queue.head = head.scheduler_next;
            head.scheduler_next = null;
            if (head == queue.tail) {
                assert(queue.head == null);
                queue.tail = null;
            }
            proc.harts[hart_index].idling = false;
            lock.unlock();
            switchContext(current_thread, head, hart_index);
            break head;
        }
    } else blk: {
        proc.harts[hart_index].idling = current_thread == null;
        lock.unlock();
        break :blk current_thread;
    };

    if (next_thread) |nt| {
        riscv.sstatus.clear(.spp);
        returnToUserspace(&nt.context);
    } else {
        const old_process = switchPageTable(&proc.process_table[0].process, hart_index);
        old_process.unref(null);
        idle(@intFromPtr(&mm.kernel_stack) + (hart_index + 1) * entry.kernel_stack_size_per_hart, hart_index);
    }
}

pub fn scheduleCurrent(current_thread: *Thread) noreturn {
    current_thread.lock.unlock();
    log.debug("Continuing with Thread id={d} on hart index={d}", .{ current_thread.id, current_thread.context.hart_index });
    returnToUserspace(&current_thread.context);
}

// next_process.lock must be held but not current_process.lock?
fn switchContext(current_thread: ?*Thread, next_thread: *Thread, hart_index: Hart.Index) void {
    assert(current_thread != next_thread);
    log.debug("Switching context to Thread id={d} on hart index={d}", .{ next_thread.id, hart_index });
    next_thread.state = .running;
    next_thread.context.hart_index = hart_index;
    proc.harts[hart_index].quantum_end = riscv.time.read() + proc.ticks_per_us * quantum_us;

    const old_process = if (current_thread == null or current_thread.?.process != next_thread.process)
        switchPageTable(next_thread.process, hart_index)
    else
        null;
    next_thread.waitCopyResult();

    next_thread.lock.unlock();

    if (old_process) |op|
        op.unref(null);

    if (current_thread) |current| {
        current.lock.lock();
        if (current.checkAlive()) {
            enqueue(current);
            current.lock.unlock();
            wakeHarts(1);
        }
    }
}

/// Returns the previous process. The caller must release the reference to it.
fn switchPageTable(process: *Process, hart_index: Hart.Index) *Process {
    process.ref();
    riscv.satp.write(.{
        .ppn = @bitCast(PhysicalPageNumber.fromPageTable(process.page_table)),
        .asid = @intCast(process.id),
        .mode = .sv39,
    });
    riscv.@"sfence.vma"(null, null);

    const hart = &proc.harts[hart_index];
    defer hart.process = process;
    return hart.process;
}

extern fn returnToUserspace(context: *Thread.Context) noreturn;
extern fn idle(stack_pointer: usize, hart_index: Hart.Index) noreturn;

// Thread lock must be held, i think?
pub fn enqueue(thread: *Thread) void {
    log.debug("Adding Thread id={d} to the scheduling queue", .{thread.id});
    lock.lock();
    defer lock.unlock();

    const queue = &queues[thread.priority];
    if (queue.tail) |t| {
        t.scheduler_next = thread;
    } else {
        queue.head = thread;
    }
    queue.tail = thread;

    thread.scheduler_next = null;
    thread.state = .ready;
}

pub fn wakeHarts(max_amount: usize) void {
    lock.lock();
    defer lock.unlock();

    var amount: usize = 0;
    var hart_mask: usize = 0;
    for (proc.harts) |*hart| {
        if (amount == max_amount)
            break;
        if (hart.idling) {
            hart.idling = false;
            hart_mask |= @as(usize, 1) << @intCast(hart.id);
            amount += 1;
        }
    }
    if (amount != 0)
        Thread.sendIPI(hart_mask);
}

pub fn remove(thread: *Thread) void {
    log.debug("Removing Thread id={d} from the process queue", .{thread.id});
    lock.lock();
    defer lock.unlock();

    const queue = &queues[thread.priority];

    var prev: ?*Thread = null;
    var current: ?*Thread = queue.head;
    while (current) |c| {
        if (c == thread) {
            if (prev) |p| {
                p.scheduler_next = thread.scheduler_next;
            } else {
                queue.head = thread.scheduler_next;
            }
            if (thread == queue.tail)
                queue.tail = prev;
            break;
        }
        prev = current;
        current = c.scheduler_next;
    }
}

pub fn onAddressTranslationEnabled() void {
    queues[max_priority].head = mm.kernelVirtualFromPhysical(queues[max_priority].head.?);
    queues[max_priority].tail = mm.kernelVirtualFromPhysical(queues[max_priority].tail.?);
}
