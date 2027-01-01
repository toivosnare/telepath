const std = @import("std");
const math = std.math;
const atomic = std.atomic;
const assert = std.debug.assert;
const Io = std.Io;
const Keccak = std.crypto.hash.sha3.Keccak(1600, 32, 0x06, 24);
const libt = @import("root.zig");
const Mutex = libt.sync.Mutex;
const Condvar = libt.sync.Condvar;
const Spinlock = libt.sync.Spinlock;
const Handle = libt.Handle;
const syscall = libt.syscall;

pub const SerialDriver = @import("service/serial_driver.zig").SerialDriver;
pub const RtcDriver = @import("service/rtc_driver.zig").RtcDriver;
pub const BlockDriver = @import("service/block_driver.zig").BlockDriver;
pub const Directory = @import("service/directory.zig").Directory;
pub const File = @import("service/file.zig").File;

pub fn hash(name: []const u8) u32 {
    var result: u32 = undefined;
    Keccak.hash(name, @ptrCast(&result), .{});
    result &= ~(@as(u32, 0b1111) << 28);
    result |= @as(u32, 0b0110) << 28;
    return result;
}

/// Program header type of the segment that has a handle for each service of the program.
pub const handles_header_type: u32 = @intFromEnum(std.elf.PT.LOOS);

pub const Flags = packed struct(u4) {
    executable: bool,
    writable: bool,
    readable: bool,
    provide: bool,

    pub const mask_p = 1 << @bitOffsetOf(Flags, "provide");
    pub const mask_r = 1 << @bitOffsetOf(Flags, "readable");
    pub const mask_w = 1 << @bitOffsetOf(Flags, "writable");
    pub const mask_x = 1 << @bitOffsetOf(Flags, "executable");
};

pub fn Channel(comptime T: type, comptime c: usize, comptime direction: enum { receive, transmit, bidirectional }) type {
    return extern struct {
        buffer: [capacity]T = undefined,
        length: usize = 0,
        read_index: usize = 0,
        write_index: usize = 0,
        mutex: Mutex = .{},
        empty: Condvar = .{},
        full: Condvar = .{},

        pub const capacity: usize = c;
        const Self = @This();

        pub fn init(self: *Self) void {
            self.* = .{
                .mutex = .{},
                .empty = .{},
                .full = .{},
                .length = 0,
                .read_index = 0,
                .write_index = 0,
                .buffer = undefined,
            };
        }

        pub fn isEmpty(self: Self) bool {
            return self.length == 0;
        }

        pub fn isFull(self: Self) bool {
            return self.length == capacity;
        }

        pub fn freeLength(self: Self) usize {
            return capacity - self.length;
        }

        pub fn read(self: *Self) T {
            self.mutex.lock();
            defer self.mutex.unlock();

            while (self.isEmpty())
                self.empty.wait(&self.mutex);

            const result = self.readLockedAssumeCapacity();

            self.full.notify(.one);
            return result;
        }

        pub fn readLockedAssumeCapacity(self: *Self) T {
            if (direction == .transmit)
                @compileError("Cannot read from transmit channel.");

            assert(!self.isEmpty());
            const result = self.buffer[self.read_index];
            self.read_index = (self.read_index + 1) % capacity;
            self.length -= 1;
            return result;
        }

        pub fn readSliceShort(self: *Self, result: []T) usize {
            if (direction == .transmit)
                @compileError("Cannot read from transmit channel.");
            if (result.len == 0)
                return 0;

            self.mutex.lock();
            defer self.mutex.unlock();

            while (self.isEmpty())
                self.empty.wait(&self.mutex);

            const n = @min(self.length, result.len);
            self.readSliceLockedAssumeCapacity(result[0..n]);
            self.full.notify(.one);
            return n;
        }

        pub fn readSlice(self: *Self, result: []T) void {
            var bytes_read: usize = 0;
            while (bytes_read < result.len) {
                bytes_read += self.readSliceShort(result[bytes_read..]);
            }
        }

        pub fn readSliceLockedAssumeCapacity(self: *Self, result: []T) void {
            if (direction == .transmit)
                @compileError("Cannot read from transmit channel.");

            assert(self.length >= result.len);
            const unread_slice = self.unreadSlice();
            unread_slice.readAssumeCapacity(result);
            self.read_index = (self.read_index + result.len) % capacity;
            self.length -= result.len;
        }

        pub fn write(self: *Self, item: T) void {
            self.mutex.lock();
            defer self.mutex.unlock();

            while (self.isFull())
                self.full.wait(&self.mutex);

            self.writeLockedAssumeCapacity(item);

            self.empty.notify(.one);
        }

        pub fn writeLockedAssumeCapacity(self: *Self, item: T) void {
            if (direction == .receive)
                @compileError("Cannot write to receive channel.");

            assert(!self.isFull());
            self.buffer[self.write_index] = item;
            self.write_index = (self.write_index + 1) % capacity;
            self.length += 1;
        }

        pub fn writeSlice(self: *Self, slice: []const T) void {
            if (slice.len == 0)
                return;

            self.mutex.lock();
            defer self.mutex.unlock();

            self.writeSliceLocked(slice);
            self.empty.notify(.one);
        }

        fn writeSliceLocked(self: *Self, slice: []const T) void {
            var remaining = slice;
            while (remaining.len > 0) {
                while (self.isFull()) {
                    self.empty.notify(.one);
                    self.full.wait(&self.mutex);
                }

                const n = @min(self.freeLength(), remaining.len);
                self.writeSliceLockedAssumeCapacity(remaining[0..n]);
                remaining = remaining[n..];
            }
        }

        pub fn writeSliceLockedAssumeCapacity(self: *Self, slice: []const T) void {
            if (direction == .receive)
                @compileError("Cannot write to receive channel.");

            assert(self.freeLength() >= slice.len);
            var free_slice = self.freeSlice();
            free_slice.writeAssumeCapacity(slice);
            self.write_index = (self.write_index + slice.len) % capacity;
            self.length += slice.len;
        }

        pub fn unreadSlice(self: *Self) Slice {
            return self.sliceAt(self.read_index, self.length);
        }

        pub fn freeSlice(self: *Self) Slice {
            return self.sliceAt(self.write_index, self.freeLength());
        }

        pub fn sliceAt(self: *Self, index: usize, length: usize) Slice {
            assert(length <= capacity);
            const first_start = index % capacity;
            const first_end = @min(self.buffer.len, first_start + length);
            const first = self.buffer[first_start..first_end];
            const second = self.buffer[0 .. length - first.len];
            return .{
                .first = first,
                .second = second,
            };
        }

        pub const Slice = struct {
            first: []T,
            second: []T,

            pub fn length(self: Slice) usize {
                return self.first.len + self.second.len;
            }

            pub fn writeAssumeCapacity(self: *Slice, slice: []const T) void {
                assert(self.length() >= slice.len);
                const first_length = @min(self.first.len, slice.len);
                const second_length = slice.len - first_length;
                @memcpy(self.first.ptr, slice[0..first_length]);
                @memcpy(self.second.ptr, slice[first_length..][0..second_length]);
            }

            pub fn readAssumeCapacity(self: *const Slice, result: []T) void {
                assert(self.length() >= result.len);
                const first_length = @min(self.first.len, result.len);
                const second_length = result.len - first_length;
                @memcpy(result.ptr, self.first[0..first_length]);
                @memcpy(result[first_length..].ptr, self.second[0..second_length]);
            }

            pub fn iterator(self: *const Slice) Iterator {
                return .{
                    .slice = self,
                    .pos = 0,
                };
            }

            pub const Iterator = struct {
                slice: *const Slice,
                pos: usize,

                pub fn next(self: *Iterator) ?T {
                    defer self.pos += 1;
                    if (self.pos < self.slice.first.len) {
                        return self.slice.first[self.pos];
                    } else if (self.pos < self.slice.length()) {
                        return self.slice.second[self.pos - self.slice.first.len];
                    }
                    return null;
                }
            };
        };

        pub const Writer = struct {
            channel: *Self,
            interface: Io.Writer,

            fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
                const self: *Writer = @fieldParentPtr("interface", w);
                self.channel.mutex.lock();
                defer self.channel.mutex.unlock();

                const buffered = w.buffered();
                if (buffered.len > 0) {
                    self.channel.writeSliceLocked(buffered);
                    w.end = 0;
                }
                var total: usize = 0;
                for (data[0 .. data.len - 1]) |slice| {
                    self.channel.writeSliceLocked(slice);
                    total += slice.len;
                }
                const pattern = data[data.len - 1];
                for (0..splat) |_| {
                    self.channel.writeSliceLocked(pattern);
                    total += pattern.len;
                }
                if (buffered.len > 0 or total > 0)
                    self.channel.empty.notify(.one);
                return total;
            }
        };

        pub fn writer(self: *Self, buffer: []u8) Writer {
            if (T != u8)
                @compileError("Writer only supported for u8 Element type.");
            return .{
                .channel = self,
                .interface = .{
                    .vtable = &.{ .drain = Writer.drain },
                    .buffer = buffer,
                },
            };
        }

        pub const Reader = struct {
            channel: *Self,
            interface: Io.Reader,

            fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
                const self: *Reader = @fieldParentPtr("interface", r);
                const dest = limit.slice(try w.writableSliceGreedy(1));
                const n = self.channel.readSliceShort(dest);
                w.advance(n);
                return n;
            }
        };

        pub fn reader(self: *Self, buffer: []u8) Reader {
            if (T != u8)
                @compileError("Reader only supported for u8 Element type.");
            return .{
                .channel = self,
                .interface = .{
                    .vtable = &.{ .stream = Reader.stream },
                    .buffer = buffer,
                    .seek = 0,
                    .end = 0,
                },
            };
        }
    };
}

pub fn Fifo(
    comptime T: type,
    comptime cap: comptime_int,
    comptime mw: bool,
    comptime mr: bool,
    comptime dir: enum { write_only, read_only, read_write },
) type {
    if (!math.isPowerOfTwo(cap))
        @compileError("Fifo capacity must be a power of two");

    return extern struct {
        write_index: atomic.Value(u32),
        read_index: atomic.Value(u32),
        buffer: [capacity]Element,
        write_lock: if (multi_writer) Spinlock else void,
        read_lock: if (multi_reader) Spinlock else void,

        pub const Element = T;
        pub const capacity = cap;
        pub const multi_writer = mw;
        pub const multi_reader = mr;
        pub const direction = dir;
        const Self = @This();

        pub fn length(self: *Self) u32 {
            const w = self.write_index.load(.acquire);
            const r = self.read_index.load(.acquire);
            return w -% r;
        }

        pub fn freeLength(self: *Self) u32 {
            return capacity - self.length();
        }

        pub fn tryWrite(self: *Self, e: Element) bool {
            if (direction == .read_only)
                @compileError("Cannot write to read only Fifo.");

            if (multi_writer) self.write_lock.lock();
            defer if (multi_writer) self.write_lock.unlock();

            const w = self.write_index.load(.acquire);
            const r = self.read_index.load(.acquire);
            const len = w -% r;

            if (len == capacity)
                return false;

            self.buffer[w % capacity] = e;
            self.write_index.store(w +% 1, .release);
            _ = libt.wake(&self.write_index, 1) catch unreachable;
            return true;
        }

        pub fn write(self: *Self, e: Element) void {
            if (direction == .read_only)
                @compileError("Cannot write to read only Fifo.");

            if (multi_writer) self.write_lock.lock();
            defer if (multi_writer) self.write_lock.unlock();

            while (true) {
                const w = self.write_index.load(.acquire);
                const r = self.read_index.load(.acquire);
                const len = w -% r;

                if (len < capacity) {
                    self.buffer[w % capacity] = e;
                    self.write_index.store(w +% 1, .release);
                    _ = libt.wake(&self.write_index, 1) catch unreachable;
                    break;
                }

                if (multi_writer) self.write_lock.unlock();
                libt.waitFutex(&self.read_index, r, null) catch |err| switch (err) {
                    error.WouldBlock => {},
                    else => unreachable,
                };
                if (multi_writer) self.write_lock.lock();
            }
        }

        pub fn writeSlice(self: *Self, e: []const Element) void {
            if (direction == .read_only)
                @compileError("Cannot write to read only Fifo.");
            if (e.len == 0)
                return;

            if (multi_writer) self.write_lock.lock();
            defer if (multi_writer) self.write_lock.unlock();

            self.writeSliceLocked(e);
            _ = libt.wake(&self.write_index, 1) catch unreachable;
        }

        fn writeSliceLocked(self: *Self, slice: []const Element) void {
            var remaining = slice;
            while (remaining.len > 0) {
                const w = self.write_index.load(.acquire);
                const r = self.read_index.load(.acquire);
                const free_len = capacity - (w -% r);
                if (free_len == 0) {
                    _ = libt.wake(&self.write_index, 1) catch unreachable;
                    if (multi_writer) self.write_lock.unlock();
                    libt.waitFutex(&self.read_index, r, null) catch |err| switch (err) {
                        error.WouldBlock => {},
                        else => unreachable,
                    };
                    if (multi_writer) self.write_lock.lock();
                    continue;
                }

                const n = @min(remaining.len, free_len);
                const to_end_len = capacity - (w % capacity);
                const first_part_len = @min(to_end_len, n);
                const second_part_len = n - first_part_len;

                @memcpy(self.buffer[w % capacity ..][0..first_part_len], remaining[0..first_part_len]);
                @memcpy(self.buffer[0..second_part_len], remaining[first_part_len..][0..second_part_len]);

                self.write_index.store(w +% @as(u32, @intCast(n)), .release);
                remaining = remaining[n..];
            }
        }

        pub fn tryRead(self: *Self, e: *Element) bool {
            if (direction == .write_only)
                @compileError("Cannot read from write only Fifo.");

            if (multi_reader) self.read_lock.lock();
            defer if (multi_reader) self.read_lock.unlock();

            const w = self.write_index.load(.acquire);
            const r = self.read_index.load(.acquire);
            const len = w -% r;

            if (len == 0)
                return false;

            e.* = self.buffer[r % capacity];
            self.read_index.store(r +% 1, .release);
            _ = libt.wake(&self.read_index, 1) catch unreachable;
            return true;
        }

        pub fn read(self: *Self, e: *Element) void {
            if (direction == .write_only)
                @compileError("Cannot read from write only Fifo.");

            if (multi_reader) self.read_lock.lock();
            defer if (multi_reader) self.read_lock.unlock();

            while (true) {
                const w = self.write_index.load(.acquire);
                const r = self.read_index.load(.acquire);
                const len = w -% r;

                if (len > 0) {
                    e.* = self.buffer[r % capacity];
                    self.read_index.store(r +% 1, .release);
                    _ = libt.wake(&self.read_index, 1) catch unreachable;
                    break;
                }

                if (multi_reader) self.read_lock.unlock();
                libt.waitFutex(&self.write_index, w, null) catch |err| switch (err) {
                    error.WouldBlock => {},
                    else => unreachable,
                };
                if (multi_reader) self.read_lock.lock();
            }
        }

        pub fn readSliceShort(self: *Self, e: []Element) usize {
            if (direction == .write_only)
                @compileError("Cannot read from write only Fifo.");
            if (e.len == 0)
                return 0;

            if (multi_reader) self.read_lock.lock();
            defer if (multi_reader) self.read_lock.unlock();

            while (true) {
                const w = self.write_index.load(.acquire);
                const r = self.read_index.load(.acquire);
                const len = w -% r;

                if (len > 0) {
                    const n = @min(e.len, len);
                    const to_end_len = capacity - (r % capacity);
                    const first_part_len = @min(to_end_len, n);
                    const second_part_len = n - first_part_len;

                    @memcpy(e[0..first_part_len], self.buffer[r % capacity ..][0..first_part_len]);
                    @memcpy(e[first_part_len..][0..second_part_len], self.buffer[0..second_part_len]);

                    self.read_index.store(r +% n, .release);
                    _ = libt.wake(&self.read_index, 1) catch unreachable;
                    return n;
                }

                if (multi_reader) self.read_lock.unlock();
                libt.waitFutex(&self.write_index, w, null) catch |err| switch (err) {
                    error.WouldBlock => {},
                    else => unreachable,
                };
                if (multi_reader) self.read_lock.lock();
            }
        }

        pub fn readSlice(self: *Self, e: []Element) void {
            var bytes_read: usize = 0;
            while (bytes_read < e.len) {
                bytes_read += self.readSliceShort(e[bytes_read..]);
            }
        }

        pub fn getNextWriteElement(self: *Self) ?*Element {
            const w = self.write_index.load(.acquire);
            const r = self.read_index.load(.acquire);
            const len = w -% r;
            if (len == capacity)
                return null;
            return &self.buffer[w % capacity];
        }

        pub fn getNextReadElement(self: *Self) ?*Element {
            const w = self.write_index.load(.acquire);
            const r = self.read_index.load(.acquire);
            const len = w -% r;
            if (len == 0)
                return null;
            return &self.buffer[r % capacity];
        }

        pub fn getReadSlice(self: *Self) Slice {
            const w = self.write_index.load(.acquire);
            const r = self.read_index.load(.acquire);
            const len = w -% r;
            return self.getSliceAt(r, len);
        }

        pub fn getWriteSlice(self: *Self) Slice {
            const w = self.write_index.load(.acquire);
            const r = self.read_index.load(.acquire);
            const len = w -% r;
            const free_len = capacity - len;
            return self.getSliceAt(w, free_len);
        }

        pub fn advanceWrite(self: *Self, len: u32) void {
            const w = self.write_index.load(.acquire);
            self.write_index.store(w +% len, .release);
            _ = libt.wake(&self.write_index, 1) catch unreachable;
        }

        pub fn advanceRead(self: *Self, len: u32) void {
            const r = self.read_index.load(.acquire);
            self.read_index.store(r +% len, .release);
            _ = libt.wake(&self.read_index, 1) catch unreachable;
        }

        pub fn getSliceAt(self: *Self, index: u32, len: u32) Slice {
            assert(len <= capacity);
            const first_part_start = index % capacity;
            const first_part_end = @min(self.buffer.len, first_part_start + len);
            const first_part = self.buffer[first_part_start..first_part_end];
            const second_part = self.buffer[0 .. len - first_part.len];
            return .{
                .first_part = first_part,
                .second_part = second_part,
            };
        }

        pub const Slice = struct {
            first_part: []Element,
            second_part: []Element,

            pub fn length(self: Slice) u32 {
                return @intCast(self.first_part.len + self.second_part.len);
            }

            pub fn writeAssumeCapacity(self: *Slice, e: []const Element) void {
                assert(self.length() >= e.len);
                const first_part_len = @min(self.first_part.len, e.len);
                const second_part_len = e.len - first_part_len;
                @memcpy(self.first_part.ptr, e[0..first_part_len]);
                @memcpy(self.second_part.ptr, e[first_part_len..][0..second_part_len]);
            }

            pub fn readAssumeCapacity(self: *const Slice, e: []Element) void {
                assert(self.length() >= e.len);
                const first_part_len = @min(self.first_part.len, e.len);
                const second_part_len = e.len - first_part_len;
                @memcpy(e.ptr, self.first_part[0..first_part_len]);
                @memcpy(e[first_part_len..].ptr, self.second_part[0..second_part_len]);
            }

            pub fn iterator(self: *const Slice) Iterator {
                return .{
                    .slice = self,
                    .pos = 0,
                };
            }

            pub const Iterator = struct {
                slice: *const Slice,
                pos: usize,

                pub fn next(self: *Iterator) ?Element {
                    defer self.pos += 1;
                    if (self.pos < self.slice.first_part.len) {
                        return self.slice.first_part[self.pos];
                    } else if (self.pos < self.slice.length()) {
                        return self.slice.second_part[self.pos - self.slice.first_part.len];
                    }
                    return null;
                }
            };
        };

        pub const Writer = struct {
            fifo: *Self,
            interface: Io.Writer,

            fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
                const self: *Writer = @fieldParentPtr("interface", w);
                if (direction == .read_only)
                    @compileError("Cannot write to read only Fifo.");

                if (multi_writer) self.fifo.write_lock.lock();
                defer if (multi_writer) self.fifo.write_lock.unlock();

                const buffered = w.buffered();
                if (buffered.len > 0) {
                    self.fifo.writeSliceLocked(buffered);
                    w.end = 0;
                }
                var total: usize = 0;
                for (data[0 .. data.len - 1]) |slice| {
                    self.fifo.writeSliceLocked(slice);
                    total += slice.len;
                }
                const pattern = data[data.len - 1];
                for (0..splat) |_| {
                    self.fifo.writeSliceLocked(pattern);
                    total += pattern.len;
                }

                if (buffered.len > 0 or total > 0)
                    _ = libt.wake(&self.fifo.write_index, 1) catch unreachable;
                return total;
            }
        };

        pub fn writer(self: *Self, buffer: []u8) Writer {
            if (Element != u8)
                @compileError("Writer only supported for u8 Element type.");
            return .{
                .fifo = self,
                .interface = .{
                    .vtable = &.{ .drain = Writer.drain },
                    .buffer = buffer,
                },
            };
        }

        pub const Reader = struct {
            fifo: *Self,
            interface: Io.Reader,

            fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
                const self: *Reader = @fieldParentPtr("interface", r);
                const dest = limit.slice(try w.writableSliceGreedy(1));
                const n = self.fifo.readSliceShort(dest);
                w.advance(n);
                return n;
            }
        };

        pub fn reader(self: *Self, buffer: []u8) Reader {
            if (Element != u8)
                @compileError("Reader only supported for u8 Element type.");
            return .{
                .fifo = self,
                .interface = .{
                    .vtable = &.{ .stream = Reader.stream },
                    .buffer = buffer,
                    .seek = 0,
                    .end = 0,
                },
            };
        }
    };
}

pub const SpinConfig = union(enum) {
    constant: usize,
    adaptive: struct {
        spin_max: isize,
        spin_estimate_initial: isize,
        spin_estimate_refinement_rate: isize = 8,
    },

    pub const none: SpinConfig = .{ .constant = 0 };
};
pub fn Rpc(Req: type, Res: type, spin_config: SpinConfig) type {
    return extern struct {
        turn: atomic.Value(Turn),
        request: Request,
        response: Response,
        spin_estimate: if (spin_config == .adaptive) isize else void,

        pub const Request = Req;
        pub const Response = Res;
        pub const Turn = enum(u32) {
            client = 0,
            server = 1,
        };
        const Self = @This();

        pub fn init(self: *Self) void {
            self.turn.store(.client, .release);
            if (spin_config == .adaptive) {
                self.spin_estimate = spin_config.adaptive.spin_estimate_initial;
            }
        }

        pub fn call(self: *Self) void {
            self.turn.store(.server, .release);

            var spin_count: if (spin_config == .constant) usize else isize = 0;
            const spin_limit = switch (spin_config) {
                .constant => |constant| constant,
                .adaptive => |adaptive| @min(2 * self.spin_estimate, adaptive.spin_max),
            };
            defer {
                if (spin_config == .adaptive)
                    self.spin_estimate += @divTrunc(spin_count - self.spin_estimate, spin_config.adaptive.spin_estimate_refinement_rate);
            }
            while (spin_count < spin_limit) : (spin_count += 1) {
                if (self.turn.load(.acquire) == .client)
                    return;
            }

            while (self.turn.load(.acquire) != .client) {
                libt.call(@ptrCast(&self.turn), @ptrCast(&self.turn), @intFromEnum(Turn.server), null) catch |err| switch (err) {
                    error.WouldBlock => {},
                    else => unreachable,
                };
            }
        }

        pub fn wait(self: *Self) void {
            var turn = self.turn.load(.acquire);
            while (turn != .server) {
                libt.call(@ptrCast(&self.turn), @ptrCast(&self.turn), @intFromEnum(turn), null) catch |err| switch (err) {
                    error.WouldBlock => {},
                    else => unreachable,
                };
                turn = self.turn.load(.acquire);
            }
        }

        pub fn serve(self: *Self, handler: *const fn () bool) void {
            while (true) {
                self.wait();
                if (handler())
                    break;
                self.turn.store(.client, .release);
            }
        }
    };
}
