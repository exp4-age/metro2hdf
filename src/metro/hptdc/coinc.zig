const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;

const metro = @import("../../metro.zig");
const hdf5 = @import("../../hdf5.zig");
const ScanTable = @import("ScanTable.zig");

const Word = packed struct {
    word1: u32,
    word2: u32,

    pub const scan_marker = Word{
        .word1 = 0,
        .word2 = 160,
    };

    pub const step_marker = Word{
        .word1 = 0,
        .word2 = 176,
    };
};

const DecodedWord = struct {
    type: Type = .@"??",
    arg1: i8 = 0,
    arg2: i8 = 0,
    arg3: i32 = 0,

    const Type = enum {
        FL,
        RS,
        ER,
        GR,
        RL,
        LV,
        @"??",
    };

    pub fn decode(word: u32) !DecodedWord {
        // FL: type_len=2, type_val=2 (top 2 bits == 0b10)
        if ((word >> 30) == 2) {
            return .{
                .type = .FL,
                .arg1 = extractInt(i8, word, 29, 24),
                .arg3 = extractInt(i32, word, 23, 0),
            };
        }

        // RS: type_len=2, type_val=3 (top 2 bits == 0b11)
        if ((word >> 30) == 3) {
            return .{
                .type = .RS,
                .arg1 = extractInt(i8, word, 29, 24),
                .arg3 = extractInt(i32, word, 23, 0),
            };
        }

        // ER: type_len=2, type_val=1 (top 2 bits == 0b01)
        if ((word >> 30) == 1) {
            return .{
                .type = .ER,
                .arg1 = extractInt(i8, word, 29, 24),
                .arg2 = extractInt(i8, word, 23, 16),
                .arg3 = extractInt(i32, word, 15, 0),
            };
        }

        // GR: type_len=4, type_val=0 (top 4 bits == 0b0000)
        if ((word >> 28) == 0) {
            return .{
                .type = .GR,
                .arg1 = extractInt(i8, word, 27, 24),
                .arg3 = extractInt(i32, word, 23, 0),
            };
        }

        // RL: type_len=8, type_val=16 (top 8 bits == 0b00010000)
        if ((word >> 24) == 16) {
            return .{
                .type = .RL,
                .arg3 = extractInt(i32, word, 23, 0),
            };
        }

        // LV: type_len=5, type_val=3 (top 5 bits == 0b00011)
        if ((word >> 27) == 3) {
            return .{
                .type = .LV,
                .arg1 = extractInt(i8, word, 26, 21),
                .arg3 = extractInt(i32, word, 20, 0),
            };
        }

        return .{};
    }

    fn extractInt(comptime T: type, word: u32, comptime high: u5, comptime low: u5) T {
        const width: u5 = high - low;
        comptime {
            const info = @typeInfo(T);
            if (info != .int) @compileError("T must be an integer type");
            if (high <= low) @compileError("high must be > low");
            const bitwidth = if (info.int.signedness == .unsigned) info.int.bits else info.int.bits - 1;
            if (width > bitwidth) @compileError("T is too narrow for given width");
        }
        const mask: u32 = @intCast((@as(u64, 1) << width) - 1);
        const value: u32 = (word >> low) & mask;
        return @intCast(value);
    }
};

const Events = struct {
    data: []hdf5.BufferedDset(i32),
    seen: []bool,
    max_count: usize,
    chunk_length: usize,
    event_type: u8,
    legacy_names: bool,
    file: *hdf5.File,
    scan_idx: usize,
    step_idx: usize,
    row_buffer: []i32,

    gpa: Allocator,
    arena: ArenaAllocator,

    const Self = @This();

    fn getIndex(self: Self, e_count: usize, p_count: usize) !usize {
        if (e_count > self.max_count or p_count > self.max_count) return error.OutOfBounds;
        const index = e_count + (self.max_count + 1) * p_count;
        return index;
    }

    fn init(
        gpa: Allocator,
        max_count: usize,
        chunk_size: usize,
        event_type: u8,
        legacy_names: bool,
        file: *hdf5.File,
        scan_idx: usize,
        step_idx: usize,
    ) !Events {
        var arena_instance: ArenaAllocator = .init(gpa);
        errdefer arena_instance.deinit();
        const arena = arena_instance.allocator();

        const max_index = (max_count + 1) * (max_count + 1);
        const seen = try arena.alloc(bool, max_index);
        @memset(seen, false);

        return .{
            .data = try arena.alloc(hdf5.BufferedDset(i32), max_index),
            .seen = seen,
            .max_count = max_count,
            .chunk_length = try std.math.divFloor(usize, chunk_size, @sizeOf(i32)),
            .event_type = event_type,
            .legacy_names = legacy_names,
            .file = file,
            .scan_idx = scan_idx,
            .step_idx = step_idx,
            .row_buffer = try arena.alloc(i32, max_count * 2),
            .gpa = gpa,
            .arena = arena_instance,
        };
    }

    fn deinit(self: *Self) void {
        for (self.seen, 0..) |exists, i| {
            if (exists) {
                self.data[i].close();
            }
        }
        self.arena.deinit();
    }

    fn initDset(self: *Self, e_count: usize, p_count: usize) !void {
        const index = try self.getIndex(e_count, p_count);
        const count = e_count + p_count;

        if (self.seen[index]) return error.AlreadyExists;
        if (count == 0) return error.EmptyEventCategory;

        const arena = self.arena.allocator();

        // Generate the event category name
        var name: []u8 = undefined;
        if (self.legacy_names) {
            name = try arena.alloc(u8, count);
            for (0..e_count) |i| name[i] = 'E';
            for (0..p_count) |i| name[e_count..][i] = self.event_type;
        } else if (p_count == 0) {
            name = try arena.print("{d}E", .{e_count});
        } else if (e_count == 0) {
            name = try arena.print("{d}{c}", .{ p_count, self.event_type });
        } else {
            name = try arena.print("{d}E{d}{c}", .{ e_count, p_count, self.event_type });
        }

        const fmt = "{d}/by_idx/{d}/{s}";
        const path = try arena.printSentinel(fmt, .{ self.scan_idx, self.step_idx, name }, 0);

        if (self.chunk_length > 0) {
            const buf = try arena.alloc(i32, self.chunk_length);
            self.data[index] = try .chunked(buf, path, count, self.file.id);
        } else {
            self.data[index] = .allocating(self.gpa, path, count, self.file.id);
        }

        self.seen[index] = true;
    }

    fn appendRow(self: *Self, e_buf: []const i32, p_buf: []const i32) !void {
        const e_count = e_buf.len;
        const p_count = p_buf.len;
        const index = self.getIndex(e_count, p_count) catch return;

        // Initialize the dataset if it doesn't exist
        if (!self.seen[index]) {
            try self.initDset(e_count, p_count);
        }

        for (0..e_count) |i| self.row_buffer[i] = e_buf[i];
        for (0..p_count) |i| self.row_buffer[e_count..][i] = p_buf[i];

        try self.data[index].appendRow(self.row_buffer[0 .. e_count + p_count]);
    }

    fn flush(self: *Self) !void {
        for (self.seen, 0..) |exists, i| {
            if (exists) {
                try self.data[i].flush();
            }
        }
    }

    fn writeAttr(self: *Self, h5a: *hdf5.AttrList) !void {
        for (self.seen, 0..) |exists, i| {
            if (exists) {
                const id = self.data[i].id();
                try h5a.write(id);
            }
        }
    }

    fn createLink(self: *Self, step_val: []const u8) !void {
        const arena = self.arena.allocator();
        const target = try arena.printSentinel("{d}/by_idx/{d}", .{ self.scan_idx, self.step_idx }, 0);
        const link = try arena.printSentinel("{d}/{s}", .{ self.scan_idx, step_val }, 0);
        try self.file.createLink(target, link);
    }
};

pub fn sortEvents(
    file_reader: *std.Io.File.Reader,
    h5f: *hdf5.File,
    scan_table: *ScanTable,
    h5a: *hdf5.AttrList,
    gpa: Allocator,
    options: metro.Options,
) !void {
    // Parse or rebuild the scan table
    try scan_table.parseOrRebuild(Word, u32, file_reader);
    var reader = &file_reader.interface;

    // HPTDC channel numbers (currently only one configuration supported)
    const electron_channel: i8 = 1;
    const photon_channel: i8 = 2;

    // Maximum number of coincident particles of the same type
    const max_coinc = options.max_coinc;

    // Buffers for the event times
    var e_buf: []i32 = try gpa.alloc(i32, max_coinc);
    defer gpa.free(e_buf);
    var p_buf: []i32 = try gpa.alloc(i32, max_coinc);
    defer gpa.free(p_buf);

    for (scan_table.scans.items, 0..) |step_table, scan_idx| {
        for (step_table.steps.items, 0..) |step, step_idx| {
            // Go to the step data
            try file_reader.seekTo(@intCast(step.data_offset));

            // Check if we are at a step marker
            if (try reader.takeInt(u32, .little) != 0) return error.MissingMarkerStep;
            if (try reader.takeInt(u32, .little) != 176) return error.MissingMarkerStep;

            // Skip if there is no data
            if (step.data_size < 4 or @mod(step.data_size, 4) != 0) continue;

            var events: Events = try .init(
                gpa,
                options.max_coinc,
                options.chunk_size,
                options.coinc_type,
                options.legacy_names,
                h5f,
                scan_idx,
                step_idx,
            );
            defer events.deinit();

            // Counters for the electron and photon events per bunch
            var e_count: usize = 0;
            var p_count: usize = 0;

            // Decode the words and sort by event category
            const n: usize = @intCast(@divExact(step.data_size, 4));
            for (0..n) |_| {
                const word = try DecodedWord.decode(try reader.takeInt(u32, .little));
                switch (word.type) {
                    .RL => {
                        // Start of new bunch: process last event
                        // Skip the last event if no particles were found
                        if (e_count == 0 and p_count == 0) continue;

                        // Append row to the dataset of the event category
                        if (e_count <= max_coinc and p_count <= max_coinc) {
                            try events.appendRow(e_buf[0..e_count], p_buf[0..p_count]);
                        }

                        // Reset counters for the next bunch
                        e_count = 0;
                        p_count = 0;
                    },
                    .FL => {
                        // Detected a particle: switch on which tdc channel
                        switch (word.arg1) {
                            electron_channel => {
                                if (e_count < max_coinc) e_buf[e_count] = word.arg3;
                                e_count += 1;
                            },
                            photon_channel => {
                                if (p_count < max_coinc) p_buf[p_count] = word.arg3;
                                p_count += 1;
                            },
                            else => {},
                        }
                    },
                    .RS, .ER, .GR, .LV, .@"??" => {},
                }
            }

            // Process the last event
            if (e_count <= max_coinc and p_count <= max_coinc) {
                if (e_count != 0 or p_count != 0) {
                    try events.appendRow(e_buf[0..e_count], p_buf[0..p_count]);
                }
            }

            try events.flush();

            events.writeAttr(h5a) catch {};
            if (step.value) |step_val| events.createLink(step_val) catch {};
        }
    }
}
