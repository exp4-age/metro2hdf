const Channel = @This();

const std = @import("std");
const mem = std.mem;
const Allocator = std.mem.Allocator;

const metro = @import("../metro.zig");
const hdf5 = @import("../hdf5.zig");
const csv = @import("csv.zig");
const hptdc = @import("hptdc.zig");

path: []const u8,
name: []const u8,
format: FileFormat,

pub const FileFormat = enum {
    txt,
    hdf5,
    tdc,
    jpg,

    pub fn parse(ext: []const u8) !FileFormat {
        if (mem.eql(u8, ext, ".txt")) return .txt;
        if (mem.eql(u8, ext, ".tdc")) return .tdc;
        if (mem.eql(u8, ext, ".jpg")) return .jpg;
        if (mem.eql(u8, ext, ".h5")) return .hdf5;
        if (mem.eql(u8, ext, ".hdf5")) return .hdf5;
        return error.UnknownFormat;
    }
};

pub fn parse(
    self: @This(),
    file: *std.Io.File,
    h5f: *hdf5.File,
    io: std.Io,
    gpa: Allocator,
    options: metro.Options,
) !void {
    // Call the parser based on the file format
    switch (self.format) {
        .txt => {
            try csv.parseChannel(self, file, h5f, io, gpa, options);
        },
        .tdc => {
            try hptdc.parseChannel(self, file, h5f, io, gpa, options);
        },
        else => {
            return error.UnknownFormat;
        },
    }
}
