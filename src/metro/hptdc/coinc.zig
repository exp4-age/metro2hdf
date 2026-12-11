const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const bufPrint = std.fmt.bufPrint;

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
    data: [max_count + 1][max_count + 1]hdf5.BufferedDset(i32) = undefined,
    seen: [max_count + 1][max_count + 1]bool = undefined,
    chunk_length: usize,
    event_type: u8,
    legacy_names: bool,
    file: *hdf5.File,
    scan_idx: usize,
    step_idx: usize,

    gpa: Allocator,
    arena: ArenaAllocator,

    const max_count: usize = 9;

    const Self = @This();

    fn init(
        gpa: Allocator,
        chunk_size: usize,
        event_type: u8,
        legacy_names: bool,
        file: *hdf5.File,
        scan_idx: usize,
        step_idx: usize,
    ) !Events {
        return .{
            .seen = @splat(@splat(false)),
            .chunk_length = try std.math.divFloor(usize, chunk_size, @sizeOf(i32)),
            .event_type = event_type,
            .legacy_names = legacy_names,
            .file = file,
            .scan_idx = scan_idx,
            .step_idx = step_idx,
            .gpa = gpa,
            .arena = .init(gpa),
        };
    }

    fn deinit(self: *Self) void {
        for (0..max_count + 1) |i| {
            for (0..max_count + 1) |j| {
                if (self.seen[i][j]) {
                    self.data[i][j].close();
                }
            }
        }
        self.arena.deinit();
    }

    fn initDset(self: *Self, e_count: usize, p_count: usize) !void {
        const count = e_count + p_count;

        if (e_count > max_count or p_count > max_count) return error.OutOfBounds;
        if (self.seen[e_count][p_count]) return error.AlreadyExists;
        if (count == 0) return error.EmptyEventCategory;

        // Generate the event category name
        var name_buf: [max_count * 2]u8 = undefined;
        var name: []const u8 = undefined;
        if (self.legacy_names) {
            for (0..e_count) |i| name_buf[i] = 'E';
            for (0..p_count) |i| name_buf[e_count..][i] = self.event_type;
            name = name_buf[0..e_count + p_count];
        } else if (p_count == 0) {
            name = bufPrint(&name_buf, "{d}E", .{e_count}) catch unreachable;
        } else if (e_count == 0) {
            name = bufPrint(&name_buf, "{d}{c}", .{ p_count, self.event_type }) catch unreachable;
        } else {
            name = bufPrint(&name_buf, "{d}E{d}{c}", .{ e_count, p_count, self.event_type }) catch unreachable;
        }

        const arena = self.arena.allocator();
        const fmt = "{d}/by_idx/{d}/{s}";
        const path = try arena.printSentinel(fmt, .{ self.scan_idx, self.step_idx, name }, 0);

        if (self.chunk_length > 0) {
            const buf = try arena.alloc(i32, self.chunk_length);
            self.data[e_count][p_count] = try .chunked(buf, path, count, self.file.id);
        } else {
            self.data[e_count][p_count] = .allocating(self.gpa, path, count, self.file.id);
        }

        self.seen[e_count][p_count] = true;
    }

    fn appendRow(self: *Self, e_buf: []const i32, p_buf: []const i32) !void {
        const e_count = e_buf.len;
        const p_count = p_buf.len;

        // Initialize the dataset if it doesn't exist
        if (!self.seen[e_count][p_count]) {
            try self.initDset(e_count, p_count);
        }

        var row_buf: [max_count * 2]i32 = undefined;
        for (0..e_count) |i| row_buf[i] = e_buf[i];
        for (0..p_count) |i| row_buf[e_count..][i] = p_buf[i];

        try self.data[e_count][p_count].appendRow(row_buf[0..e_count + p_count]);
    }

    fn flush(self: *Self) !void {
        for (0..max_count + 1) |i| {
            for (0..max_count + 1) |j| {
                if (self.seen[i][j]) {
                    try self.data[i][j].flush();
                }
            }
        }
    }

    fn writeAttr(self: *Self, h5a: *hdf5.AttrList) !void {
        for (0..max_count + 1) |i| {
            for (0..max_count + 1) |j| {
                if (self.seen[i][j]) {
                    const id = self.data[i][j].id();
                    try h5a.write(id);
                }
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
    allocator: std.mem.Allocator,
    args: metro.Args,
) !void {
    // Parse or rebuild the scan table
    try scan_table.parseOrRebuild(Word, u32, file_reader);
    var reader = &file_reader.interface;

    // HPTDC channel numbers (currently only one configuration supported)
    const electron_channel: i8 = 1;
    const photon_channel: i8 = 2;

    // Maximum number of particles per particle type
    const max_count: usize = 9;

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
                allocator,
                args.chunk_size,
                args.hptdc_event_type,
                args.legacy_event_names,
                h5f,
                scan_idx,
                step_idx,
            );
            defer events.deinit();

            // Counters for the electron and photon events per bunch
            var e_count: usize = 0;
            var p_count: usize = 0;

            // Buffers for the event times
            var e_buf: [max_count]i32 = undefined;
            var p_buf: [max_count]i32 = undefined;

            // Decode the words and sort by event category
            const n: usize = @intCast(@divExact(step.data_size, 4));
            for (0..n) |_| {
                const word = try DecodedWord.decode(try reader.takeInt(u32, .little));
                switch (word.type) {
                    .RL => {
                        // Start of new bunch: process last event
                        // Skip the last event if none or too many were found
                        if (e_count == 0 and p_count == 0) continue;
                        if (e_count > max_count or p_count > max_count) {
                            e_count = 0;
                            p_count = 0;
                            continue;
                        }

                        // Append row to the dataset of the event category
                        try events.appendRow(e_buf[0..e_count], p_buf[0..p_count]);

                        // Reset counters for the next bunch
                        e_count = 0;
                        p_count = 0;
                    },
                    .FL => {
                        // Detected a particle: switch on which tdc channel
                        switch (word.arg1) {
                            electron_channel => {
                                if (e_count < max_count) e_buf[e_count] = word.arg3;
                                e_count += 1;
                            },
                            photon_channel => {
                                if (p_count < max_count) p_buf[p_count] = word.arg3;
                                p_count += 1;
                            },
                            else => {},
                        }
                    },
                    .RS, .ER, .GR, .LV, .@"??" => {},
                }
            }

            // Process the last event
            if (e_count <= max_count and p_count <= max_count) {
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
