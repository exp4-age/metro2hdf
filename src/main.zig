const std = @import("std");
const Io = std.Io;
const process = std.process;
const fatal = std.process.fatal;
const glob = @import("glob.zig");
const metro = @import("metro.zig");
const hdf5 = @import("hdf5.zig");

fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (log_file_state) |interface| {
        interface.print(level.asText() ++ ": ", .{}) catch {};
        if (scope != .default) interface.print("({t}): ", .{scope}) catch {};
        interface.print(format ++ "\n", args) catch {};
        interface.flush() catch {};
        return;
    }
    return std.log.defaultLog(level, scope, format, args);
}

var log_file_state: ?*Io.Writer = null;
var log_file_buffer: [4096]u8 align(std.heap.page_size_min) = undefined;

pub const std_options: std.Options = .{
    .logFn = logFn,
};

pub fn main(init: process.Init) !void {
    const io = init.io;

    var stdout_buffer: [4096]u8 align(std.heap.page_size_min) = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout_writer = &stdout_file_writer.interface;

    // c allocator for data processing
    const alloc = std.heap.c_allocator;
    // Arena allocator for the rest of the program
    const arena = init.arena.allocator();

    // Parse command line arguments
    const args: metro.Options = try .parse(init);

    var summary: metro.Summary = .start_timer(io);
    const parent_progress_node = std.Progress.start(io, .{ .root_name = "metro2hdf" });
    errdefer parent_progress_node.end();

    // Get current working directory for glob'ing input files
    const dir = Io.Dir.cwd().openDir(io, ".", .{ .iterate = true }) catch {
        fatal("could not open cwd for glob'ing", .{});
    };
    defer dir.close(io);

    // Try opening output directory
    const out_dir = dir.openDir(io, args.output_dir, .{}) catch {
        fatal("could not open output directory '{s}'", .{args.output_dir});
    };
    defer out_dir.close(io);

    // Open the log file, if requested
    var log_file_writer: Io.File.Writer = undefined;
    if (args.log_file) |filename| {
        const file = out_dir.createFile(io, filename, .{ .truncate = false }) catch |err| {
            fatal("could not open log file '{s}': {t}", .{ filename, err });
        };
        log_file_writer = .initStreaming(file, io, &log_file_buffer);
        log_file_state = &log_file_writer.interface;
    }

    // Build a table of runs and channel files
    var run_table: metro.RunTable = .init(arena);
    defer run_table.deinit();

    var walker = try Io.Dir.walk(dir, arena);
    defer walker.deinit();

    while (true) {
        const next = walker.next(io) catch |err| {
            std.log.warn("skipping directory entry: {t}", .{err});
            continue;
        };
        const entry = next orelse break;

        // Skip non files
        if (entry.kind != .file) continue;

        // Skip if the path does not match the glob pattern
        if (!glob.globMatch(args.glob, entry.path)) continue;

        summary.matching_run_files += 1;

        // Parse the file name and skip if it fails
        run_table.addChannel(entry.path, args.exclude.items, args.include.items) catch |err| {
            if (err != error.ExcludedChannel) {
                std.log.warn("could not parse file name '{s}': {t}", .{ entry.path, err });
            }
            summary.skipped_run_files += 1;
            continue;
        };
    }

    // Sort the run table by num
    run_table.sort();

    // Start processing of runs
    const progress_runs = parent_progress_node.start("runs", run_table.count());
    errdefer progress_runs.end();

    var run_it = run_table.iterator();

    while (run_it.next()) |entry| {
        var run = entry.value_ptr;

        const filename = if (args.short_names)
            try std.fmt.allocPrint(arena, "{s}.h5", .{run.num})
        else
            try std.fmt.allocPrint(arena, "{s}_{s}_{s}_{s}.h5", .{ run.num, run.name, run.date, run.time });
        const filepath = try std.fs.path.resolve(arena, &[_][]const u8{ args.output_dir, filename });

        // Show which file is being written
        progress_runs.setName(filename);

        // Check if the file already exists
        if (out_dir.access(io, filename, .{ .read = true, .write = true })) {
            if (!args.replace) {
                std.log.info("skipping '{s}': file already exists", .{filepath});
                summary.skipped_files += 1;
                continue;
            } else {
                out_dir.deleteFile(io, filename) catch |err| {
                    std.log.warn("could not replace '{s}': {t}", .{ filepath, err });
                    summary.skipped_files += 1;
                    continue;
                };
                summary.replaced_files += 1;
            }
        } else |err| switch (err) {
            error.FileNotFound => {
                summary.new_files += 1;
            },
            else => {
                std.log.warn("could not access '{s}': {t}", .{ filepath, err });
                summary.skipped_files += 1;
                continue;
            },
        }

        // Create the output hdf5 file
        const path = try arena.dupeSentinel(u8, filepath, 0);
        var h5f = hdf5.File.create(path) catch |err| {
            std.log.warn("could not create hdf5 file '{s}': {t}", .{ filepath, err });
            continue;
        };
        defer h5f.close();

        // Write run attributes
        run.writeAttrs(&h5f, alloc) catch |err| {
            std.log.warn("could not write attributes for run {s}: {t}", .{ run.num, err });
        };

        // Iterate over all channels
        const progress_channels = progress_runs.start("channels", run.channels.items.len);
        defer progress_channels.end();

        for (run.channels.items) |ch| {
            progress_channels.setName(ch.name);
            progress_channels.completeOne();

            // Open input file
            var file = dir.openFile(io, ch.path, .{ .mode = .read_only }) catch {
                summary.skipped_channels += 1;
                continue;
            };
            defer file.close(io);

            // Parse data and write to the hdf5 file
            if (ch.parse(&file, &h5f, io, alloc, args)) {
                // Add the size of the parsed file
                if (file.stat(io)) |stat| {
                    summary.input_size += stat.size;
                } else |_| {}
                summary.processed_channels += 1;
            } else |err| switch (err) {
                error.UnknownFormat => {
                    std.log.warn("unsupported format '{}' of channel '{s}' in run '{s}'", .{
                        ch.format,
                        ch.name,
                        run.num,
                    });
                    summary.skipped_channels += 1;
                },
                error.UnsupportedChannel => {
                    std.log.warn("unsupported channel '{s}' in run '{s}'", .{
                        ch.name,
                        run.num,
                    });
                    summary.skipped_channels += 1;
                },
                else => {
                    std.log.warn("failed to parse channel '{s}' in run '{s}': {t}", .{
                        ch.name,
                        run.num,
                        err,
                    });
                    summary.skipped_channels += 1;
                },
            }
        }

        // Try to get the number of written bytes
        summary.output_size += h5f.getSize() catch 0;
    }

    // End progress to clear stderr
    progress_runs.end();
    parent_progress_node.end();

    // Print summary
    summary.write(stdout_writer) catch |err| {
        std.log.warn("could not write stdout summary: {t}", .{err});
    };
}
