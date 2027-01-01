const std = @import("std");
const root = @import("root");
const options = @import("options");
const libt = @import("root.zig");
const syscall = libt.syscall;

comptime {
    if (options.include_entry_point)
        @export(&_start, .{ .name = "_start" });
}

fn _start() callconv(.C) noreturn {
    const bad_main_ret = "expected return type of main to be 'void', '!void', 'noreturn', 'usize', or '!usize'";
    const ReturnType = @typeInfo(@TypeOf(root.main)).@"fn".return_type.?;
    const exit_code: usize = switch (@typeInfo(ReturnType)) {
        .noreturn => root.main(),
        .void => blk: {
            root.main();
            break :blk 0;
        },
        .int => blk: {
            if (ReturnType != usize)
                @compileError(bad_main_ret);
            break :blk root.main();
        },
        .error_union => blk: {
            const result = root.main() catch break :blk 1;
            const NormalType = @TypeOf(result);
            switch (@typeInfo(NormalType)) {
                .void => break :blk 0,
                .int => {
                    if (NormalType != usize)
                        @compileError(bad_main_ret);
                    break :blk result;
                },
                else => @compileError(bad_main_ret),
            }
        },
        else => @compileError(bad_main_ret),
    };
    syscall.exit(exit_code);
}
