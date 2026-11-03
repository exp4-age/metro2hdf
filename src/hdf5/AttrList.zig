const AttrList = @This();

const std = @import("std");
const hdf5 = @import("libhdf5");

attrs: std.StringHashMap([:0]const u8),
allocator: std.mem.Allocator,

pub fn init(allocator: std.mem.Allocator) AttrList {
    return .{ .attrs = .init(allocator), .allocator = allocator };
}

pub fn put(self: *AttrList, name: []const u8, value: []const u8) !void {
    // Copy the strings and terminate them because this gets passed to hdf5
    const key = try self.allocator.dupeSentinel(u8, name, 0);
    errdefer self.allocator.free(key);
    const val = try self.allocator.dupeSentinel(u8, value, 0);
    errdefer self.allocator.free(val);

    const gop = try self.attrs.getOrPut(key);
    if (gop.found_existing) {
        self.allocator.free(gop.value_ptr.*);
        gop.value_ptr.* = val;
        self.allocator.free(key);
    } else {
        gop.value_ptr.* = val;
    }
}

pub fn write(self: AttrList, obj: hdf5.hid_t) !void {
    if (obj < 0) return error.H5I_INVALID_HID;

    // Create dataspace for the attributes
    const space_id = hdf5.H5Screate(hdf5.H5S_SCALAR);
    if (space_id < 0) return error.H5I_INVALID_HID;
    defer _ = hdf5.H5Sclose(space_id);

    var it = self.attrs.iterator();
    while (it.next()) |attr| {
        // Create the hdf5 type
        const type_id = hdf5.H5Tcopy(hdf5.ZIG_H5T_C_S1());
        if (type_id < 0) return error.H5I_INVALID_HID;
        defer _ = hdf5.H5Tclose(type_id);
        if (hdf5.H5Tset_size(type_id, attr.value_ptr.len) < 0) return error.H5I_INVALID_HID;
        if (hdf5.H5Tset_cset(type_id, hdf5.H5T_CSET_UTF8) < 0) return error.H5I_INVALID_HID;
        if (hdf5.H5Tset_strpad(type_id, hdf5.H5T_STR_NULLTERM) < 0) return error.H5I_INVALID_HID;

        // Create attribute
        const attr_id = hdf5.H5Acreate2(obj, attr.key_ptr.ptr, type_id, space_id, hdf5.H5P_DEFAULT, hdf5.H5P_DEFAULT);
        if (attr_id < 0) return error.H5I_INVALID_HID;
        defer _ = hdf5.H5Aclose(attr_id);

        // Write attribute
        if (hdf5.H5Awrite(attr_id, type_id, attr.value_ptr.ptr) < 0) return error.H5AwriteError;
    }
}

pub fn deinit(self: *AttrList) void {
    var it = self.attrs.iterator();
    while (it.next()) |entry| {
        self.allocator.free(entry.value_ptr.*);
        const key = entry.key_ptr.*;
        self.allocator.free(key[0..key.len :0]);
    }
    self.attrs.deinit();
}
