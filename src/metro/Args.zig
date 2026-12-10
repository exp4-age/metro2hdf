const Args = @This();

const std = @import("std");
const Io = std.Io;
const fmt = std.fmt;
const mem = std.mem;
const Allocator = mem.Allocator;
const process = std.process;
const fatal = std.process.fatal;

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
    \\Usage: metro2hdf [options]...
    \\
    \\  Reads and processes metro data files and writes the datasets
    \\  into HDF5 files grouped by run.
    \\
    \\Input Options:
    \\  -g, --glob [pattern]        glob string for selecting metro run
    \\                              files from a recursive walk over the
    \\                              current working directory
    \\                              (default: "*")
    \\  -e, --exclude [channel]     exclude matching channels from
    \\                              processing (can be a glob string)
    \\  -i, --include [channel]     include only matching channels in
    \\                              the processing
    \\
    \\Output Options:
    \\  -o, --output-dir [dir]      write hdf5 files into the specified
    \\                              directory (default: ".")
    \\  --short-names               shorten the output names to num.h5
    \\                              (if there are multiple runs with
    \\                              the same run number, only the first
    \\                              one is processed)
    \\  --replace                   overwrite existing files
    \\  --chunk-size [bytes]        write datasets in chunks with given
    \\                              size, e.g. 100KiB
    \\
    \\HPTDC Options:
    \\  --hptdc-rebuild-tables      force rebuild of step tables by
    \\                              searching for scan and step markers
    \\
    \\HPTDC Options (GRPS mode):
    \\  --hptdc-event-type [EP|EI]  type of recorded particles (default: "EP")
    \\  --legacy-event-names        use old event names, e.g. EEEP
    \\
    \\HPTDC Options (HITS mode):
    \\  --hptdc-hit-filter [mask]   specify a mask filter for the tdc
    \\                              channels (default: "01111111")
    \\  --hptdc-hit-mcp [num]       tdc channel number of the MCP
    \\                              (default: 6) from 0 to 7
    \\
    \\General Options:
    \\  -h, --help                  print this help and exit
    \\
;

pub fn parse(init: process.Init) !Args {
    const arena = init.arena.allocator();

    // Initialize the args with default values
    var self: Args = .{};

    const args = try init.minimal.args.toSlice(arena);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!mem.startsWith(u8, arg, "-")) {
            fatal("unexpected parameter {s}", .{arg});
        }
        if (mem.eql(u8, arg, "--help") or mem.eql(u8, arg, "-h")) {
            try Io.File.stdout().writeStreamingAll(init.io, usage);
            process.cleanExit(init.io);
        } else if (mem.eql(u8, arg, "--glob") or mem.eql(u8, arg, "-g")) {
            if (i + 1 >= args.len) {
                fatal("expected parameter after --glob", .{});
            }
            i += 1;
            self.glob = args[i];
        } else if (mem.eql(u8, arg, "--exclude") or mem.eql(u8, arg, "-e")) {
            if (i + 1 >= args.len) {
                fatal("expected parameter after --exclude", .{});
            }
            i += 1;
            const next_arg = args[i];
            try self.exclude.append(arena, next_arg);
        } else if (mem.eql(u8, arg, "--include") or mem.eql(u8, arg, "-i")) {
            if (i + 1 >= args.len) {
                fatal("expected parameter after --include", .{});
            }
            i += 1;
            const next_arg = args[i];
            try self.include.append(arena, next_arg);
        } else if (mem.eql(u8, arg, "--output-dir") or mem.eql(u8, arg, "-o")) {
            if (i + 1 >= args.len) {
                fatal("expected parameter after --output-dir", .{});
            }
            i += 1;
            self.output_dir = args[i];
        } else if (mem.eql(u8, arg, "--short-names")) {
            self.short_names = true;
        } else if (mem.eql(u8, arg, "--replace")) {
            self.replace = true;
        } else if (mem.eql(u8, arg, "--chunk-size")) {
            if (i + 1 >= args.len) {
                fatal("expected parameter after --chunk-size", .{});
            }
            i += 1;
            const next_arg = args[i];
            self.chunk_size = fmt.parseIntSizeSuffix(next_arg, 10) catch {
                fatal("expected [bytes] after --chunk-size, found {q}", .{next_arg});
            };
            if (self.chunk_size <= 1000) {
                fatal("chunk size must be > 1kB", .{});
            }
        } else if (mem.eql(u8, arg, "--hptdc-rebuild-tables")) {
            self.hptdc_rebuild_tables = true;
        } else if (mem.eql(u8, arg, "--hptdc-event-type")) {
            if (i + 1 >= args.len) {
                fatal("expected parameter after --hptdc-event-type", .{});
            }
            i += 1;
            const next_arg = args[i];
            if (mem.eql(u8, next_arg, "EP")) {
                self.hptdc_event_type = 'P';
            } else if (mem.eql(u8, next_arg, "EI")) {
                self.hptdc_event_type = 'I';
            } else {
                fatal("expected [EP|EI] after --hptdc-event-type, found {q}", .{next_arg});
            }
        } else if (mem.eql(u8, arg, "--legacy-event-names")) {
            self.legacy_event_names = true;
        } else if (mem.eql(u8, arg, "--hptdc-hit-filter")) {
            if (i + 1 >= args.len) {
                fatal("expected parameter after --hptdc-hit-filter", .{});
            }
            i += 1;
            const next_arg = args[i];
            if (next_arg.len != 8) {
                fatal("mask filter must be of length 8", .{});
            }
            self.hptdc_hit_filter = fmt.parseInt(u8, next_arg, 2) catch {
                fatal("expected [mask] after --hptdc-hit-filter, found {q}", .{next_arg});
            };
        } else if (mem.eql(u8, arg, "--hptdc-hit-mcp")) {
            if (i + 1 >= args.len) {
                fatal("expected parameter after --hptdc-hit-mcp", .{});
            }
            i += 1;
            const next_arg = args[i];
            const channel = fmt.parseInt(u64, next_arg, 10) catch {
                fatal("expected [num] after --hptdc-hit-mcp, found {q}", .{next_arg});
            };
            if (channel > 7) {
                fatal("tdc channels > 7 are not supported", .{});
            }
            self.hptdc_hit_mcp = @intCast(channel);
        } else {
            fatal("unrecognized parameter: {q}", .{arg});
        }
    }

    return self;
}
