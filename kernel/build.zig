const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{ .cpu_arch = .riscv64, .os_tag = .freestanding, .abi = .none });
    const optimize = b.standardOptimizeOption(.{});

    const devicetree = b.dependency("devicetree", .{});
    const libt = b.dependency("libt", .{});
    const @"zig-sbi" = b.dependency("zig-sbi", .{});

    const entry = @import("entry.zig");
    const entry_header = b.addConfigHeader(.{
        .include_path = "entry.h",
    }, .{
        .KERNEL_STACK_SIZE_PER_HART = @as(i64, @intCast(entry.kernel_stack_size_per_hart)),
    });

    const kernel_module = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .pic = true,
        .code_model = .medium,
        .strip = false,
    });
    kernel_module.addAssemblyFile(b.path("entry.S"));
    kernel_module.addConfigHeader(entry_header);
    kernel_module.addImport("DeviceTree", devicetree.module("DeviceTree"));
    kernel_module.addImport("libt", libt.module("libt"));
    kernel_module.addImport("sbi", @"zig-sbi".module("sbi"));

    const kernel = b.addExecutable(.{
        .name = "kernel",
        .root_module = kernel_module,
    });
    kernel.linker_script = b.path("kernel.ld");
    kernel.entry = .{ .symbol_name = "bootHartEntry" };
    b.installArtifact(kernel);
}
