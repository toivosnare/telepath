const std = @import("std");
const mem = std.mem;
const log = std.log.scoped(.@"proc.interrupt");
const Wyhash = std.hash.Wyhash;
const libt = @import("libt");
const Spinlock = libt.sync.Spinlock;
const trap = @import("../trap.zig");
const proc = @import("../proc.zig");
const Hart = proc.Hart;
const Thread = proc.Thread;
const WaitNode = Thread.WaitNode;

const Bucket = struct {
    lock: Spinlock,
    head: ?*WaitNode,
};

const bucket_count = 32;
var buckets: [bucket_count]Bucket = undefined;

pub fn init() void {
    log.info("Initializing interrupt subsystem", .{});
    for (&buckets) |*bucket| {
        bucket.lock = .{};
        bucket.head = null;
    }
}

pub fn wait(wait_node: *WaitNode, source: u32, hart_index: Hart.Index) void {
    const bucket = bucketOf(source);
    defer bucket.lock.unlock();

    var prev: ?*WaitNode = null;
    var curr: ?*WaitNode = bucket.head;
    while (curr) |c| {
        prev = c;
        curr = c.payload.interrupt.next;
    }
    if (prev) |p| {
        p.payload.interrupt.next = wait_node;
    } else {
        bucket.head = wait_node;
    }

    const hart_id = proc.harts[hart_index].id;
    trap.plic.setPriority(source, 1);
    trap.plic.enable(hart_id, source);

    // FIXME: This is pretty bad. Force PLIC to re-evaluate.
    // Needed in case this interrupt was pending before enabling.
    trap.plic.setTreshold(hart_id, 0);
}

pub fn check(thread: ?*Thread, idle_hart_index: Hart.Index) noreturn {
    const hart_index = if (thread) |t| t.context.hart_index else idle_hart_index;
    const hart_id = proc.harts[hart_index].id;
    const source = trap.plic.claim(hart_id);

    // The waiter was removed before the interrupt was claimed.
    if (source == 0)
        proc.scheduler.scheduleNext(thread, hart_index);

    const bucket = bucketOf(source);

    outer: while (true) {
        var curr: ?*WaitNode = bucket.head;
        while (curr) |c| {
            const owner = proc.threadFromWaitNode(c);
            if (!owner.lock.tryLock()) {
                bucket.lock.unlock();
                // Add some delay.
                for (0..10) |i|
                    mem.doNotOptimizeAway(i);
                bucket.lock.lock();
                continue :outer;
            }

            if (c.payload.interrupt.source != source) {
                curr = c.payload.interrupt.next;
                owner.lock.unlock();
                continue;
            }

            log.debug("Thread id={d} received interrupt source=0x{x}", .{ owner.id, source });
            unlink(bucket, c);
            owner.unacked_interrupt = .{ .source = source, .hart_index = hart_index };
            bucket.lock.unlock();

            owner.waitComplete(c, 0);
            proc.scheduler.schedule(thread, owner, hart_index);
        }

        // The waiter was removed after the interrupt was claimed. Complete it so
        // that it can be received again.
        trap.plic.complete(hart_id, source);
        bucket.lock.unlock();
        proc.scheduler.scheduleNext(thread, hart_index);
    }
}

pub fn complete(thread: *Thread, source: u32, hart_index: Hart.Index) void {
    log.debug("Thread id={d} completed interrupt source=0x{x} on hart index={d}", .{ thread.id, source, hart_index });
    const hart_id = proc.harts[hart_index].id;
    trap.plic.complete(hart_id, source);
}

pub fn remove(wait_node: *WaitNode) void {
    const source = wait_node.payload.interrupt.source;
    log.debug("Thread id={d} removing itself from interrupt source=0x{x}", .{ proc.threadFromWaitNode(wait_node).id, source });
    const bucket = bucketOf(source);
    defer bucket.lock.unlock();
    unlink(bucket, wait_node);
}

fn unlink(bucket: *Bucket, wait_node: *WaitNode) void {
    const source = wait_node.payload.interrupt.source;
    const hart_index = proc.threadFromWaitNode(wait_node).context.hart_index;

    // Keep the source enabled if another thread waits for it on the same hart.
    var keep_enabled = false;
    var link = &bucket.head;
    while (link.*) |c| {
        const interrupt = &c.payload.interrupt;
        if (c == wait_node) {
            link.* = interrupt.next;
            continue;
        }
        if (interrupt.source == source and proc.threadFromWaitNode(c).context.hart_index == hart_index)
            keep_enabled = true;
        link = &interrupt.next;
    }
    if (!keep_enabled)
        trap.plic.disable(proc.harts[hart_index].id, source);
}

fn bucketOf(source: u32) *Bucket {
    const hash = Wyhash.hash(0, mem.asBytes(&source));
    const bucket = &buckets[hash % bucket_count];
    bucket.lock.lock();
    return bucket;
}
