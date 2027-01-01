const std = @import("std");
const DeviceTree = @import("DeviceTree");
const proc = @import("proc.zig");
const mm = @import("mm.zig");
const PhysicalAddress = mm.PhysicalAddress;

const ParseResult = struct {
    fdt_size: usize,
    fdt_physical_end: PhysicalAddress,
    initrd_physical_start: PhysicalAddress,
    initrd_size: usize,
    initrd_physical_end: PhysicalAddress,
    ram_physical_start: PhysicalAddress,
    ram_size: usize,
    ram_physical_end: PhysicalAddress,
    plic_physical_start: PhysicalAddress,
    plic_size: usize,
    plic_physical_end: PhysicalAddress,
    clint_physical_start: PhysicalAddress,
    clint_size: usize,
    clint_physical_end: PhysicalAddress,
    timebase_frequency: usize,
};

pub fn parse(fdt_physical_start: PhysicalAddress) ParseResult {
    const dt = DeviceTree.fromPtr(@ptrFromInt(fdt_physical_start)) catch @panic("invalid device tree");

    const root_address_cells = (DeviceTree.Node.root.addressCells(dt) catch @panic("invalid device tree")) orelse 2;
    const root_size_cells = (DeviceTree.Node.root.sizeCells(dt) catch @panic("invalid device tree")) orelse 2;

    // Chosen (initrd).
    const chosen = (dt.nodeFromPath("/chosen") catch @panic("invalid device tree")) orelse @panic("chosen node was not found in the device tree.");
    const initrd_start = readPropertyAddress(dt, chosen.node, "linux,initrd-start") orelse @panic("initrd start address was not found in the device tree.");
    const initrd_end = readPropertyAddress(dt, chosen.node, "linux,initrd-end") orelse @panic("initrd end address was not found in the device tree.");
    if (initrd_end < initrd_start)
        @panic("initrd end address is before start address.");

    // Memory.
    var mem_iter = dt.nodeIterator(.root, .direct_children, .{ .name = "memory" }) catch @panic("invalid device tree");
    const mem_node = (mem_iter.next(dt) catch @panic("invalid device tree")) orelse @panic("memory node was not found in the device tree.");
    const mem_reg = readFirstReg(dt, mem_node.node, root_address_cells, root_size_cells) orelse @panic("memory reg was not found in the device tree.");

    // PLIC.
    const plic_node = findCompatible(dt, &.{ "riscv,plic0", "sifive,plic-1.0.0" }) orelse @panic("PLIC was not found in the device tree.");
    const plic_reg = readNodeReg(dt, plic_node) orelse @panic("PLIC reg was not found in the device tree.");

    // CLINT.
    const clint_node = findCompatible(dt, &.{ "riscv,clint0", "sifive,clint0" }) orelse @panic("CLINT was not found in the device tree.");
    const clint_reg = readNodeReg(dt, clint_node) orelse @panic("CLINT reg was not found in the device tree.");

    // CPUs and timebase frequency.
    const cpus = (dt.nodeFromPath("/cpus") catch @panic("invalid device tree")) orelse @panic("cpus node was not found in the device tree.");
    const timebase_frequency = readPropertyU32(dt, cpus.node, "timebase-frequency") orelse @panic("timebase frequency was not found in the device tree.");

    var hart_count: usize = 1;
    var cpu_iter = dt.nodeIterator(cpus.node, .direct_children, .{ .name = "cpu" }) catch @panic("invalid device tree");
    while (cpu_iter.next(dt) catch @panic("invalid device tree")) |cpu_node| {
        const hart_id = readPropertyU32(dt, cpu_node.node, "reg") orelse continue;
        if (hart_id != proc.hart_array[0].id and hart_count < proc.hart_array.len) {
            proc.hart_array[hart_count].id = hart_id;
            hart_count += 1;
        }
    }
    proc.harts = proc.hart_array[0..hart_count];

    return .{
        .fdt_size = dt.fdt.len,
        .fdt_physical_end = fdt_physical_start + dt.fdt.len,
        .initrd_physical_start = @intCast(initrd_start),
        .initrd_size = @intCast(initrd_end - initrd_start),
        .initrd_physical_end = @intCast(initrd_end),
        .ram_physical_start = @intCast(mem_reg.address),
        .ram_size = @intCast(mem_reg.size),
        .ram_physical_end = @intCast(mem_reg.address + mem_reg.size),
        .plic_physical_start = @intCast(plic_reg.address),
        .plic_size = @intCast(plic_reg.size),
        .plic_physical_end = @intCast(plic_reg.address + plic_reg.size),
        .clint_physical_start = @intCast(clint_reg.address),
        .clint_size = @intCast(clint_reg.size),
        .clint_physical_end = @intCast(clint_reg.address + clint_reg.size),
        .timebase_frequency = @intCast(timebase_frequency),
    };
}

fn findCompatible(dt: DeviceTree, compatibles: []const []const u8) ?DeviceTree.Node {
    for (compatibles) |compat| {
        var iter = dt.nodeCompatibleMatchIterator(.root, .all_children, compat) catch @panic("invalid device tree");
        if (iter.next(dt) catch @panic("invalid device tree")) |match| {
            return match.node.node;
        }
    }
    return null;
}

fn readNodeReg(dt: DeviceTree, node: DeviceTree.Node) ?DeviceTree.Property.Value.RegValue {
    const parent = (node.parent(dt) catch @panic("invalid device tree")) orelse return null;
    const address_cells = (parent.node.addressCells(dt) catch @panic("invalid device tree")) orelse 2;
    const size_cells = (parent.node.sizeCells(dt) catch @panic("invalid device tree")) orelse 2;
    return readFirstReg(dt, node, address_cells, size_cells);
}

fn readFirstReg(dt: DeviceTree, node: DeviceTree.Node, address_cells: u32, size_cells: u32) ?DeviceTree.Property.Value.RegValue {
    var prop_iter = node.propertyIterator(dt, .{ .name = "reg" }) catch @panic("invalid device tree");
    const prop = (prop_iter.next() catch @panic("invalid device tree")) orelse return null;
    var reg_iter = prop.value.regIterator(address_cells, size_cells) catch @panic("invalid device tree");
    return reg_iter.next();
}

fn readPropertyU32(dt: DeviceTree, node: DeviceTree.Node, name: []const u8) ?u32 {
    var prop_iter = node.propertyIterator(dt, .{ .name = name }) catch @panic("invalid device tree");
    const prop = (prop_iter.next() catch @panic("invalid device tree")) orelse return null;
    return prop.value.toU32();
}

fn readPropertyAddress(dt: DeviceTree, node: DeviceTree.Node, name: []const u8) ?u64 {
    var prop_iter = node.propertyIterator(dt, .{ .name = name }) catch @panic("invalid device tree");
    const prop = (prop_iter.next() catch @panic("invalid device tree")) orelse return null;
    return switch (prop.value._raw.len) {
        4 => prop.value.toU32(),
        8 => prop.value.toU64(),
        else => @panic("unexpected device tree integer size"),
    };
}
