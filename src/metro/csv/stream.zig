const std = @import("std");
const mem = std.mem;
const Allocator = std.mem.Allocator;
const fmt = std.fmt;
const metro = @import("../../metro.zig");
const hdf5 = @import("../../hdf5.zig");

pub fn parse(
    reader: *std.Io.Reader,
    h5f: *hdf5.File,
    shape: usize,
    name: []const u8,
    h5a: *hdf5.AttrList,
    gpa: Allocator,
    options: metro.Options,
) !void {
    const col_num: usize = if (shape == 0) 1 else shape;
    const chunk_size = options.chunk_size;

    // Allocate a row buffer
    const row_buf = try gpa.alloc(f64, col_num);
    defer gpa.free(row_buf);

    // Allocate one reusable chunk buffer when chunking is enabled
    var chunk_buf: ?[]f64 = null;
    if (chunk_size != 0) {
        const chunk_len = @divFloor(chunk_size, @sizeOf(f64));
        chunk_buf = try gpa.alloc(f64, chunk_len);
    }
    defer if (chunk_buf) |buf| gpa.free(buf);

    while (try reader.takeDelimiter('\n')) |scan_marker| {
        // Search for a scan marker and parse the index
        if (scan_marker.len < 8 or !mem.startsWith(u8, scan_marker, "# SCAN ")) continue;
        const scan_idx = fmt.parseInt(usize, scan_marker[7..], 10) catch continue;

        while (reader.peekDelimiterInclusive('\n')) |step_marker| {
            // Go back to main loop if a scan marker was found without
            // advancing seek position
            if (mem.startsWith(u8, step_marker, "# SCAN ")) break;
            reader.toss(step_marker.len);

            // Search for a step marker and parse the index and value
            if (step_marker.len < 8 or !mem.startsWith(u8, step_marker, "# STEP ")) continue;
            const step = step_marker[7 .. step_marker.len - 1];
            const sep = mem.findScalar(u8, step, ':') orelse continue;
            if (step.len < sep + 3) continue;
            const step_idx = fmt.parseInt(usize, step[0..sep], 10) catch continue;
            const step_val = try gpa.dupeSentinel(u8, step[sep + 2 ..], 0);
            defer gpa.free(step_val);

            const path = try gpa.printSentinel("{d}/by_idx/{d}/{s}", .{ scan_idx, step_idx, name }, 0);
            defer gpa.free(path);
            var h5d: hdf5.BufferedDset(f64) =
                if (chunk_buf) |buf|
                    try .chunked(buf, path, shape, h5f.id)
                else
                    .allocating(gpa, path, shape, h5f.id);
            defer h5d.close();

            while (reader.peekDelimiterInclusive('\n')) |line| {
                var it = mem.splitScalar(u8, line[0 .. line.len - 1], '\t');
                var col_count: usize = 0;
                while (it.next()) |col| : (col_count += 1) {
                    const val = fmt.parseFloat(f64, col) catch break;
                    if (col_count < col_num) row_buf[col_count] = val;
                }

                // Check if the line matched the expected shape
                if (col_count == col_num) {
                    // Append data and continue to next line
                    try h5d.appendRow(row_buf);
                } else {
                    if (mem.startsWith(u8, line, "# SCAN ")) break;
                    if (mem.startsWith(u8, line, "# STEP ")) break;
                }

                reader.toss(line.len);
            } else |_| {}

            // Write the buffered data to the hdf5 file
            try h5d.flush();
            if (!h5d.exists()) continue;
            // Write attributes to the dataset
            h5a.write(h5d.id()) catch {};
            // Create a shortcut link scan_idx/step_val pointing to scan_idx/by_idx/step_idx
            const target = try gpa.printSentinel("{d}/by_idx/{d}", .{ scan_idx, step_idx }, 0);
            defer gpa.free(target);
            const link = try gpa.printSentinel("{d}/{s}", .{ scan_idx, step_val }, 0);
            defer gpa.free(link);
            h5f.createLink(target, link) catch {};
        } else |_| {}
    }
}
