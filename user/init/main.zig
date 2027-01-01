const std = @import("std");
const elf = std.elf;
const tar = std.tar;
const Io = std.Io;
const heap = std.heap;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const libt = @import("libt");
const syscall = libt.syscall;
const service = libt.service;
const Handle = libt.Handle;

pub const os = libt;
pub const std_options_debug_io: std.Io = .failing;
pub const std_options = libt.std_options;

const page_size = heap.pageSize();
const stack_size = 0x10;
const DriverMap = std.StringHashMap([]const u8);
const ServiceMap = std.AutoHashMap(u32, ServiceProvider);

const ServiceProvider = struct {
    process: Handle,
    region: Handle,
};

const Device = struct {
    compatible: []const u8,
    address: usize,
    interrupt: u32,
};

// The devices of the QEMU virt machine that have a driver.
const devices = [_]Device{
    .{ .compatible = "ns16550a", .address = 0x10000000, .interrupt = 0x0a },
    .{ .compatible = "google,goldfish-rtc", .address = 0x101000, .interrupt = 0x0b },
    .{ .compatible = "virtio,mmio", .address = 0x10008000, .interrupt = 0x08 },
};

export fn _start() callconv(.naked) noreturn {
    // Save FDT address.
    // asm volatile ("mv t4, a0");

    // Allocate and map stack, jump to main.
    asm volatile (
        \\li a0, %[allocate_id]
        \\li a1, 0
        \\li a2, %[stack_size]
        \\li a3, %[stack_permissions]
        \\li a4, 0
        \\ecall
        \\bltz a0, 1f
        \\mv sp, %[stack_address]
        \\mv s0, sp
        \\mul a3, a2, %[page_size]
        \\sub a3, sp, a3
        \\mv a2, a0
        \\li a0, %[map_id]
        \\ecall
        \\bltz a0, 1f
        // \\mv a0, t4
        \\jalr %[main]
        \\1:
        \\mv a1, a0
        \\li a0, %[exit_id]
        \\ecall
        :
        : [allocate_id] "I" (@intFromEnum(syscall.Id.region_allocate)),
          [stack_size] "I" (stack_size),
          [stack_permissions] "I" (syscall.RegionPermissions{ .read = true, .write = true }),
          [stack_address] "{t1}" (libt.address_space_end),
          [page_size] "{t2}" (page_size),
          [map_id] "I" (@intFromEnum(syscall.Id.region_map)),
          [main] "{t3}" (&main),
          [exit_id] "I" (@intFromEnum(syscall.Id.exit)),
    );
}

pub fn main() usize {
    var gpa: heap.DebugAllocator(.{
        .thread_safe = false,
        .safety = false,
    }) = .init;
    const allocator = gpa.allocator();

    var driver_map = DriverMap.init(allocator);
    populateDriverMap(&driver_map, allocator) catch return 1;

    var service_map = ServiceMap.init(allocator);

    const serial_elf = driver_map.get("ns16550a") orelse return 2;
    _ = loadElf(serial_elf, &service_map) catch return 3;

    const goldfish_rtc_elf = driver_map.get("goldfish-rtc") orelse return 4;
    _ = loadElf(goldfish_rtc_elf, &service_map) catch return 5;

    const virtio_blk_elf = driver_map.get("virtio-blk") orelse return 6;
    _ = loadElf(virtio_blk_elf, &service_map) catch return 7;

    const file_system_elf = driver_map.get("file-system") orelse return 8;
    _ = loadElf(file_system_elf, &service_map) catch return 9;

    const shell_elf = driver_map.get("shell") orelse return 10;
    _ = loadElf(shell_elf, &service_map) catch return 11;

    libt.sleep(math.maxInt(usize)) catch unreachable;
    unreachable;
}

fn populateDriverMap(driver_map: *DriverMap, allocator: Allocator) !void {
    const driver_archive = @embedFile("driver_archive.tar");

    var reader = Io.Reader.fixed(driver_archive);
    var file_name_buffer: [32]u8 = undefined;
    var link_name_buffer: [32]u8 = undefined;
    var it = tar.Iterator.init(&reader, .{
        .file_name_buffer = &file_name_buffer,
        .link_name_buffer = &link_name_buffer,
    });

    while (try it.next()) |file| {
        const file_data = driver_archive[reader.seek..][0..file.size];
        const file_name = try allocator.dupe(u8, file.name);
        try driver_map.put(file_name, file_data);
    }
}

fn loadElf(elf_bytes: []const u8, service_map: *ServiceMap) !Handle {
    var reader = Io.Reader.fixed(elf_bytes);
    const header = try elf.Header.read(&reader);
    if (header.machine != .RISCV)
        return error.InvalidExecutable;
    if (!header.is_64)
        return error.InvalidExecutable;

    const process = try syscall.processAllocate(.self);
    var handles_buf: [16]Handle = undefined;
    var handles: std.ArrayList(Handle) = .initBuffer(&handles_buf);

    var it = header.iterateProgramHeadersBuffer(elf_bytes);
    while (try it.next()) |program_header| {
        const p_type = @intFromEnum(program_header.type);
        if (program_header.type == .LOAD) {
            try handleLoadSegment(process, program_header, elf_bytes[program_header.offset..][0..program_header.filesz]);
        } else if (p_type == service.handles_header_type) {
            try handleLoadSegment(process, program_header, mem.sliceAsBytes(handles.items));
        } else if (p_type > @intFromEnum(elf.PT.LOOS) and p_type <= @intFromEnum(elf.PT.HIOS)) {
            try handles.appendBounded(try handleServiceSegment(process, program_header, service_map));
        }
    }

    // Allocate a stack for the process.
    const region = try syscall.regionAllocate(process, stack_size, .{ .read = true, .write = true }, null);
    const stack_end: [*]align(page_size) u8 = @ptrFromInt(libt.address_space_end);
    const stack_start: [*]align(page_size) u8 = stack_end - stack_size * page_size;
    _ = try syscall.regionMap(process, region, stack_start);

    return syscall.threadAllocate(.self, process, @ptrFromInt(header.entry), stack_end, 7, 0, 0);
}

fn handleLoadSegment(process: Handle, header: elf.Elf64.Phdr, source: []const u8) !void {
    const start_address = mem.alignBackward(usize, header.vaddr, page_size);
    const end_address = mem.alignForward(usize, header.vaddr + header.memsz, page_size);
    const size = (end_address - start_address) / page_size;
    const permissions: syscall.RegionPermissions = .{
        .read = header.flags.R,
        .write = header.flags.W,
        .execute = header.flags.X,
    };

    const region = try syscall.regionAllocate(.self, size, .{ .read = true, .write = true, .execute = permissions.execute }, null);
    const offset = header.vaddr % page_size;
    try syscall.regionWrite(.self, region, source.ptr, offset, source.len);

    const shared_region = try syscall.regionShare(.self, region, process, permissions);
    try syscall.regionFree(.self, region);
    _ = try syscall.regionMap(process, shared_region, @ptrFromInt(start_address));
}

/// Returns the handle that the process has to the service provider or to the interrupt of the device.
fn handleServiceSegment(process: Handle, header: elf.Elf64.Phdr, service_map: *ServiceMap) !Handle {
    const start_address = mem.alignBackward(usize, header.vaddr, page_size);
    const end_address = mem.alignForward(usize, header.vaddr + header.memsz, page_size);
    const size = (end_address - start_address) / page_size;
    const permissions: syscall.RegionPermissions = .{
        .read = header.flags.R,
        .write = header.flags.W,
        .execute = header.flags.X,
    };
    const p_type = @intFromEnum(header.type);
    const p_flags: u32 = @bitCast(header.flags);

    const region, const handle: Handle = if (p_flags & service.Flags.mask_p != 0) blk: {
        const region = try syscall.regionAllocate(process, size, permissions, null);
        try service_map.put(p_type, .{ .process = process, .region = region });
        break :blk .{ region, .self };
    } else if (findDevice(p_type)) |device| blk: {
        const region = try syscall.regionAllocate(process, size, permissions, @ptrFromInt(device.address));
        break :blk .{ region, try syscall.interruptAllocate(process, device.interrupt) };
    } else blk: {
        const service_provider = service_map.get(p_type) orelse return error.ServiceMissing;
        const provider_handle = try syscall.processShare(.self, service_provider.process, process, .{});
        const region = try syscall.regionShare(service_provider.process, service_provider.region, process, permissions);
        break :blk .{ region, provider_handle };
    };

    _ = try syscall.regionMap(process, region, @ptrFromInt(start_address));
    return handle;
}

fn findDevice(header_type: u32) ?Device {
    for (devices) |device| {
        if (service.hash(device.compatible) == header_type)
            return device;
    }
    return null;
}
