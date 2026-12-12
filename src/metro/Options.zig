const Options = @This();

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
log_file: ?[]const u8 = null,
rebuild_tables: bool = false,
coinc_type: u8 = 'P',
max_coinc: usize = 7,
legacy_names: bool = false,
hit_filter: u8 = (@as(u8, 1) << 7) - 1,
mcp_channel: u3 = 6,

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
    \\  --log-file [file]           write logs to a file in the output
    \\                              directory instead of stderr
    \\
    \\HPTDC Options:
    \\  --rebuild-tables            force rebuild of step tables by
    \\                              searching for scan and step markers
    \\
    \\HPTDC Options (GRPS mode):
    \\  --coinc-type [EP|EI]        type of recorded particles (default: "EP")
    \\  --max-coinc [num]           maximum number of coincident particles
    \\                              of the same type (default: 7)
    \\  --legacy-names              use old event names, e.g. EEEP
    \\
    \\HPTDC Options (HITS mode):
    \\  --hit-filter [mask]         specify a mask filter for the tdc
    \\                              channels (default: "01111111")
    \\  --mcp-channel [num]         tdc channel number of the MCP
    \\                              (default: 6) from 0 to 7
    \\
    \\General Options:
    \\  -h, --help                  print this help and exit
    \\
;

pub fn parse(init: process.Init) !Options {
    const arena = init.arena.allocator();

    // Initialize the args with default values
    var self: Options = .{};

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
        } else if (mem.eql(u8, arg, "--log-file")) {
            if (i + 1 >= args.len) {
                fatal("expected parameter after --log-file", .{});
            }
            i += 1;
            self.log_file = args[i];
        } else if (mem.eql(u8, arg, "--rebuild-tables")) {
            self.rebuild_tables = true;
        } else if (mem.eql(u8, arg, "--coinc-type")) {
            if (i + 1 >= args.len) {
                fatal("expected parameter after --coinc-type", .{});
            }
            i += 1;
            const next_arg = args[i];
            if (mem.eql(u8, next_arg, "EP")) {
                self.coinc_type = 'P';
            } else if (mem.eql(u8, next_arg, "EI")) {
                self.coinc_type = 'I';
            } else {
                fatal("expected [EP|EI] after --coinc-type, found {q}", .{next_arg});
            }
        } else if (mem.eql(u8, arg, "--max-coinc")) {
            if (i + 1 >= args.len) {
                fatal("expected parameter after --max-coinc", .{});
            }
            i += 1;
            const next_arg = args[i];
            self.max_coinc = fmt.parseInt(usize, next_arg, 10) catch {
                fatal("expected [num] after --max-coinc, found {q}", .{next_arg});
            };
        } else if (mem.eql(u8, arg, "--legacy-names")) {
            self.legacy_names = true;
        } else if (mem.eql(u8, arg, "--hit-filter")) {
            if (i + 1 >= args.len) {
                fatal("expected parameter after --hit-filter", .{});
            }
            i += 1;
            const next_arg = args[i];
            if (next_arg.len != 8) {
                fatal("mask filter must be of length 8", .{});
            }
            self.hit_filter = fmt.parseInt(u8, next_arg, 2) catch {
                fatal("expected [mask] after --hit-filter, found {q}", .{next_arg});
            };
        } else if (mem.eql(u8, arg, "--mcp-channel")) {
            if (i + 1 >= args.len) {
                fatal("expected parameter after --mcp-channel", .{});
            }
            i += 1;
            const next_arg = args[i];
            const channel = fmt.parseInt(u64, next_arg, 10) catch {
                fatal("expected [num] after --mcp-channel, found {q}", .{next_arg});
            };
            if (channel > 7) {
                fatal("tdc channels > 7 are not supported", .{});
            }
            self.mcp_channel = @intCast(channel);
        } else {
            fatal("unrecognized parameter: {q}", .{arg});
        }
    }

    return self;
}
