const std = @import("std");
const libt = @import("libt");
const elf = std.elf;
const Io = std.Io;
const process = std.process;
const assert = std.debug.assert;
const tix = libt.tix;

pub fn main(init: process.Init) !void {
    const io = init.io;
    const allocator = init.arena.allocator();

    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;

    var args = try init.minimal.args.iterateAllocator(allocator);
    _ = args.next();
    const input_path = args.next();

    const input_file = if (input_path) |path|
        try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only })
    else
        Io.File.stdin();
    defer if (input_path != null) input_file.close(io);

    var input_buf: [4096]u8 = undefined;
    var input_reader = input_file.reader(io, &input_buf);

    // TIX header.
    const elf_header = try elf.Header.read(&input_reader.interface);
    var it = elf_header.iterateProgramHeaders(&input_reader);
    var region_amount: u32 = 0;
    while (try it.next()) |program_header| {
        if (program_header.type == .LOAD)
            region_amount += 1;
    }
    const tix_header = tix.Header{
        .region_amount = region_amount,
        .entry_point = elf_header.entry,
    };
    try stdout.writeStruct(tix_header, .little);

    // Region headers.
    var offset: u64 = @sizeOf(tix.Header) + region_amount * @sizeOf(tix.RegionHeader);
    it.index = 0;
    while (try it.next()) |program_header| {
        if (program_header.type != .LOAD)
            continue;
        const region_header = tix.RegionHeader{
            .offset = offset,
            .load_address = program_header.vaddr,
            .file_size = program_header.filesz,
            .memory_size = program_header.memsz,
            .flags = .{
                .readable = program_header.flags.R,
                .writable = program_header.flags.W,
                .executable = program_header.flags.X,
            },
        };
        try stdout.writeStruct(region_header, .little);
        offset += program_header.filesz;
    }

    // Data.
    it.index = 0;
    while (try it.next()) |program_header| {
        if (program_header.type != .LOAD)
            continue;
        const buffer = try allocator.alloc(u8, program_header.filesz);
        const bytes_read = try input_file.readPositionalAll(io, buffer, program_header.offset);
        assert(bytes_read == program_header.filesz);
        try stdout.writeAll(buffer);
    }

    try stdout.flush();
}
