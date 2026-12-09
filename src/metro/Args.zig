const Args = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

glob: [:0]const u8 = "*",
exclude: std.ArrayList([:0]const u8) = .empty,
include: std.ArrayList([:0]const u8) = .empty,
output_dir: [:0]const u8 = ".",
short_names: bool = false,
replace: bool = false,
chunk_size: usize = 0,
hptdc_rebuild_tables: bool = false,
hptdc_event_type: u8 = 'P',
legacy_event_names: bool = false,
hptdc_hit_filter: u8 = (@as(u8, 1) << 7) - 1,
hptdc_hit_mcp: u3 = 6,

const usage =
    \\Usage: metro2hdf [OPTIONS]...
    \\
    \\      --glob GLOB                 glob string for selecting metro run
    \\                                  files from a recursive walk over the
    \\                                  current working directory
    \\                                  (default: "*")
    \\  -e, --exclude CHANNEL           exclude matching channels from
    \\                                  processing (can be a glob string)
    \\  -i, --include CHANNEL           include only matching channels in
    \\                                  the processing
    \\      --help                      show this help and exit
    \\
    \\OUTPUT OPTIONS
    \\  -o, --output-dir DIR            write hdf5 files into the specified
    \\                                  directory (default: ".")
    \\      --short-names               shorten the output names to num.h5
    \\                                  (if there are multiple runs with
    \\                                  the same run number, only the first
    \\                                  one is processed)
    \\      --replace                   overwrite existing files
    \\      --chunk-size BYTES          write datasets in chunks with given
    \\                                  size, e.g. 100KiB
    \\
    \\HPTDC OPTIONS
    \\      --hptdc-rebuild-tables      force rebuild of step tables by
    \\                                  searching for scan and step markers
    \\
    \\HPTDC OPTIONS (GRPS mode)
    \\      --hptdc-event-type {EP,EI}  type of recorded particles
    \\                                  (default: "EP")
    \\      --legacy-event-names        use old event names, e.g. EEEP
    \\
    \\HPTDC OPTIONS (HITS mode)
    \\      --hptdc-hit-filter FILTER   specify a filter for the tdc
    \\                                  channels (default: "01111111")
    \\      --hptdc-hit-mcp NUM         tdc channel number of the MCP
    \\                                  (default: 6) from 0 to 7
    \\
;

pub fn parse(allocator: Allocator, args: std.process.Args, writer: *Io.Writer) !?Args {
    var self: Args = .{};

    self.glob = try allocator.dupeSentinel(u8, self.glob, 0);
    // self.glob needs to be free'd in case the allocation of self.output_dir fails
    // but will be handled by self.deinit at any later failures
    var alloc_success: bool = false;
    errdefer if (!alloc_success) allocator.free(self.glob);
    self.output_dir = try allocator.dupeSentinel(u8, self.output_dir, 0);
    alloc_success = true;
    errdefer self.deinit(allocator);

    var it = try args.iterateAllocator(allocator);
    defer it.deinit();
    _ = it.next();

    while (it.next()) |argv| {
        var arg: []const u8 = argv;
        var val: [:0]const u8 = "";

        // Parse arguments without value
        if (std.mem.eql(u8, argv, "--help")) {
            try writer.writeAll(usage);
            try writer.flush();
            self.deinit(allocator);
            return null;
        } else if (std.mem.eql(u8, argv, "--short-names")) {
            self.short_names = true;
            continue;
        } else if (std.mem.eql(u8, argv, "--replace")) {
            self.replace = true;
            continue;
        } else if (std.mem.eql(u8, argv, "--hptdc-rebuild-tables")) {
            self.hptdc_rebuild_tables = true;
            continue;
        } else if (std.mem.eql(u8, argv, "--legacy-event-names")) {
            self.legacy_event_names = true;
            continue;
        }

        // Split into argument and value
        if (std.mem.findScalar(u8, argv, '=')) |idx| {
            arg = argv[0 .. idx];
            val = argv[idx + 1 ..];
        } else {
            arg = argv;
            val = it.next() orelse "";
        }

        if (std.mem.eql(u8, arg, "--glob")) {
            if (val.len == 0) {
                std.debug.print("{s}", .{usage});
                return error.MissingGlobString;
            }
            const glob = try allocator.dupeSentinel(u8, val, 0);
            allocator.free(self.glob);
            self.glob = glob;
        } else if (std.mem.eql(u8, arg, "--output-dir") or std.mem.eql(u8, arg, "-o")) {
            if (val.len == 0) {
                std.debug.print("{s}", .{usage});
                return error.MissingOutputDir;
            }
            const output_dir = try allocator.dupeSentinel(u8, val , 0);
            allocator.free(self.output_dir);
            self.output_dir = output_dir;
        } else if (std.mem.eql(u8, arg, "--exclude") or std.mem.eql(u8, arg, "-e")) {
            if (val.len == 0) {
                std.debug.print("{s}", .{usage});
                return error.MissingExcludeString;
            }
            const exclude: [:0]const u8 = try allocator.dupeSentinel(u8, val, 0);
            errdefer allocator.free(exclude);
            try self.exclude.append(allocator, exclude);
        } else if (std.mem.eql(u8, arg, "--include") or std.mem.eql(u8, arg, "-i")) {
            if (val.len == 0) {
                std.debug.print("{s}", .{usage});
                return error.MissingIncludeString;
            }
            const include: [:0]const u8 = try allocator.dupeSentinel(u8, val, 0);
            errdefer allocator.free(include);
            try self.include.append(allocator, include);
        } else if (std.mem.eql(u8, arg, "--chunk-size")) {
            self.chunk_size = std.fmt.parseIntSizeSuffix(val, 10) catch |err| {
                std.debug.print("{s}", .{usage});
                return err;
            };
            if (self.chunk_size <= 1000) {
                std.log.err("chunk size must be > {s}", .{ "1kB" });
                std.debug.print("{s}", .{usage});
                return error.ChunkSizeTooSmall;
            }
        } else if (std.mem.eql(u8, arg, "--hptdc-event-type")) {
            if (std.mem.eql(u8, val, "EP")) {
                self.hptdc_event_type = 'P';
            } else if (std.mem.eql(u8, val, "EI")) {
                self.hptdc_event_type = 'I';
            } else {
                std.debug.print("{s}", .{usage});
                return error.UnknownEventType;
            }
        } else if (std.mem.eql(u8, arg, "--hptdc-hit-filter")) {
            if (val.len != 8) {
                std.debug.print("{s}", .{usage});
                return error.InvalidMask;
            }
            self.hptdc_hit_filter = std.fmt.parseInt(u8, val, 2) catch |err| {
                std.debug.print("{s}", .{usage});
                return err;
            };
        } else if (std.mem.eql(u8, arg, "--hptdc-hit-mcp")) {
            const channel = std.fmt.parseInt(u64, val, 10) catch |err| {
                std.debug.print("{s}", .{usage});
                return err;
            };
            if (channel > 7) {
                std.log.err("tdc channels > 7 are not supported", .{});
                return error.UnsupportedTdcChannel;
            }
            self.hptdc_hit_mcp = @intCast(channel);
        } else {
            std.debug.print("{s}", .{usage});
            return error.UnknownArgument;
        }
    }

    return self;
}

pub fn deinit(self: *Args, allocator: Allocator) void {
    allocator.free(self.glob);
    for (self.exclude.items) |item| allocator.free(item);
    self.exclude.deinit(allocator);
    for (self.include.items) |item| allocator.free(item);
    self.include.deinit(allocator);
    allocator.free(self.output_dir);
}
