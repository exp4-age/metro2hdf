const StepTable = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

steps: std.ArrayList(StepEntry) = .empty,
gpa: Allocator,

pub const StepEntry = struct {
    value: ?[:0]const u8,
    data_offset: i64,
    data_size: i64,
};

pub fn append(
    self: *@This(),
    step_val: ?[]const u8,
    data_offset: i64,
    data_size: i64,
) !void {
    if (step_val) |val| {
        const value = try self.gpa.dupeSentinel(u8, std.mem.trim(u8, val, &.{0}), 0);
        errdefer self.gpa.free(value);
        try self.steps.append(
            self.gpa,
            .{
                .value = value,
                .data_offset = data_offset,
                .data_size = data_size,
            },
        );
    } else {
        try self.steps.append(
            self.gpa,
            .{
                .value = null,
                .data_offset = data_offset,
                .data_size = data_size,
            },
        );
    }
}

pub fn deinit(self: *@This()) void {
    for (self.steps.items) |*step| {
        if (step.value != null) self.gpa.free(step.value.?);
    }
    self.steps.deinit(self.gpa);
}
