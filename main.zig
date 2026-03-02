const std = @import("std");
const Allocator = std.mem.Allocator;

extern "c" fn patchelf_set_rpath(filename: [*:0]const u8, rpath: [*:0]const u8, force: c_int) c_int;
extern "c" fn patchelf_get_rpath(filename: [*:0]const u8, buf: [*]u8, buf_size: c_int) c_int;

const BUNDLE_DIR_NAME = "bundled";

const excludes = [_][]const u8{
    "libc.so",
    "libm.so",
    "libdl.so",
    "libpthread.so",
    "ld-linux",
    "librt.so",
    "libresolv.so",
    "linux-vdso.so",
};

fn log(comptime fmt: []const u8, args: anytype) void {
    std.debug.print(fmt ++ "\n", args);
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len != 2 or std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "--help")) {
        log("Usage: {s} <absolute-path-to-.venv>", .{args[0]});
        std.process.exit(1);
    }

    const venv_dir = args[1];
    if (!std.fs.path.isAbsolute(venv_dir)) {
        log("ERROR: Path must be absolute: {s}", .{venv_dir});
        std.process.exit(1);
    }

    const bundle_dir = try std.fs.path.join(allocator, &.{ venv_dir, BUNDLE_DIR_NAME });
    defer allocator.free(bundle_dir);

    std.fs.makeDirAbsolute(bundle_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    // Discover all .so files
    var so_files: std.ArrayListUnmanaged([]const u8) = .{};
    defer {
        for (so_files.items) |p| allocator.free(p);
        so_files.deinit(allocator);
    }

    {
        var dir = try std.fs.openDirAbsolute(venv_dir, .{ .iterate = true });
        defer dir.close();
        var walker = try dir.walk(allocator);
        defer walker.deinit();

        while (try walker.next()) |entry| {
            if (entry.kind != .file) continue;
            if (!isSoFile(entry.basename)) continue;

            // Skip files under the bundle dir
            if (std.mem.startsWith(u8, entry.path, BUNDLE_DIR_NAME) and
                (entry.path.len == BUNDLE_DIR_NAME.len or entry.path[BUNDLE_DIR_NAME.len] == '/'))
                continue;

            const full_path = try std.fs.path.join(allocator, &.{ venv_dir, entry.path });
            try so_files.append(allocator, full_path);
        }
    }

    log("INFO: Found {d} .so files in {s}", .{ so_files.items.len, venv_dir });

    // Queue for processing (includes transitive deps)
    var queue: std.ArrayListUnmanaged([]const u8) = .{};
    defer {
        for (queue.items) |p| allocator.free(p);
        queue.deinit(allocator);
    }
    for (so_files.items) |p| {
        try queue.append(allocator, try allocator.dupe(u8, p));
    }

    var copied = std.StringHashMap(void).init(allocator);
    defer {
        var it = copied.keyIterator();
        while (it.next()) |key| allocator.free(key.*);
        copied.deinit();
    }

    var idx: usize = 0;
    while (idx < queue.items.len) : (idx += 1) {
        const current = queue.items[idx];

        if (!isElf(current)) continue;

        const deps = try getDeps(allocator, current);
        defer {
            for (deps) |d| allocator.free(d);
            allocator.free(deps);
        }

        var rpaths = std.StringHashMap(void).init(allocator);
        defer {
            var it = rpaths.keyIterator();
            while (it.next()) |key| allocator.free(key.*);
            rpaths.deinit();
        }

        for (deps) |dep| {
            // Skip deps already inside the venv
            if (std.mem.startsWith(u8, dep, venv_dir) and
                dep.len > venv_dir.len and dep[venv_dir.len] == '/')
                continue;

            // Preserve filesystem layout: /usr/lib/libfoo.so -> bundled/usr/lib/libfoo.so
            const dep_rel = if (dep[0] == '/') dep[1..] else dep;
            const dest = try std.fs.path.join(allocator, &.{ bundle_dir, dep_rel });
            defer allocator.free(dest);

            if (!copied.contains(dest)) {
                // Create parent dirs
                if (std.fs.path.dirnamePosix(dest)) |parent| {
                    std.fs.makeDirAbsolute(parent) catch |err| switch (err) {
                        error.PathAlreadyExists => {},
                        else => {
                            // Try creating all parents
                            try mkdirAll(parent);
                        },
                    };
                }

                copyFile(dep, dest) catch |err| {
                    log("WARNING: copy {s}: {}", .{ dep, err });
                    continue;
                };
                log("INFO: Copied: {s} -> {s}", .{ dep, dest });

                const dest_owned = try allocator.dupe(u8, dest);
                try copied.put(dest_owned, {});
                try queue.append(allocator, try allocator.dupe(u8, dest));
            }

            // Compute $ORIGIN-relative RPATH
            const current_dir = std.fs.path.dirnamePosix(current) orelse ".";
            const dest_dir = std.fs.path.dirnamePosix(dest) orelse ".";
            const rel = try relativePath(allocator, current_dir, dest_dir);
            defer allocator.free(rel);

            const rpath_entry = try std.fmt.allocPrint(allocator, "$ORIGIN/{s}", .{rel});
            if (!rpaths.contains(rpath_entry)) {
                try rpaths.put(rpath_entry, {});
            } else {
                allocator.free(rpath_entry);
            }
        }

        if (rpaths.count() > 0) {
            try patchRpath(allocator, current, &rpaths);
        }
    }

    log("INFO: Done. Bundled {d} external libraries into {s}", .{ copied.count(), bundle_dir });
}

fn patchRpath(allocator: Allocator, binary: []const u8, new_rpaths: *std.StringHashMap(void)) !void {
    const existing = try getRpath(allocator, binary);
    defer allocator.free(existing);

    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();

    var all_rp: std.ArrayListUnmanaged([]const u8) = .{};
    defer all_rp.deinit(allocator);

    // Parse existing RPATH entries
    if (existing.len > 0) {
        var it = std.mem.splitScalar(u8, existing, ':');
        while (it.next()) |rp| {
            if (rp.len > 0 and !seen.contains(rp)) {
                try seen.put(rp, {});
                try all_rp.append(allocator, rp);
            }
        }
    }

    // Collect and sort new entries
    var new_entries: std.ArrayListUnmanaged([]const u8) = .{};
    defer new_entries.deinit(allocator);
    {
        var it = new_rpaths.keyIterator();
        while (it.next()) |key| try new_entries.append(allocator, key.*);
    }
    std.mem.sort([]const u8, new_entries.items, {}, struct {
        fn cmp(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.cmp);

    for (new_entries.items) |rp| {
        if (!seen.contains(rp)) {
            try seen.put(rp, {});
            try all_rp.append(allocator, rp);
        }
    }

    // Join with ':'
    var rpath_buf: std.ArrayListUnmanaged(u8) = .{};
    defer rpath_buf.deinit(allocator);
    for (all_rp.items, 0..) |rp, i| {
        if (i > 0) try rpath_buf.append(allocator, ':');
        try rpath_buf.appendSlice(allocator, rp);
    }

    if (setRpathC(binary, rpath_buf.items)) {
        log("INFO: Patched: {s}  RPATH={s}", .{ std.fs.path.basename(binary), rpath_buf.items });
    } else {
        log("WARNING: patchelf failed on {s}", .{binary});
    }
}

fn setRpathC(filename: []const u8, rpath: []const u8) bool {
    var fname_buf: [4096]u8 = undefined;
    var rpath_buf: [8192]u8 = undefined;

    if (filename.len >= fname_buf.len or rpath.len >= rpath_buf.len) return false;

    @memcpy(fname_buf[0..filename.len], filename);
    fname_buf[filename.len] = 0;
    @memcpy(rpath_buf[0..rpath.len], rpath);
    rpath_buf[rpath.len] = 0;

    return patchelf_set_rpath(@ptrCast(&fname_buf), @ptrCast(&rpath_buf), 1) == 0;
}

fn getRpath(allocator: Allocator, filename: []const u8) ![]u8 {
    var fname_buf: [4096]u8 = undefined;
    if (filename.len >= fname_buf.len) return allocator.dupe(u8, "");

    @memcpy(fname_buf[0..filename.len], filename);
    fname_buf[filename.len] = 0;

    var buf: [8192]u8 = undefined;
    const rc = patchelf_get_rpath(@ptrCast(&fname_buf), &buf, @intCast(buf.len));
    if (rc != 0) return allocator.dupe(u8, "");

    const len = std.mem.indexOfScalar(u8, &buf, 0) orelse buf.len;
    return allocator.dupe(u8, buf[0..len]);
}

fn getDeps(allocator: Allocator, so_path: []const u8) ![][]const u8 {
    const result = std.process.Child.run(.{
        .allocator = allocator,
        .argv = &[_][]const u8{ "ldd", so_path },
    }) catch return &[_][]const u8{};
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    var deps: std.ArrayListUnmanaged([]const u8) = .{};

    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        const arrow_pos = std.mem.indexOf(u8, line, "=>") orelse continue;
        const right = std.mem.trim(u8, line[arrow_pos + 2 ..], " \t");

        // Find the library path (first token)
        const space_pos = std.mem.indexOfScalar(u8, right, ' ') orelse right.len;
        const lib_path = right[0..space_pos];

        if (lib_path.len == 0) continue;
        if (std.mem.eql(u8, lib_path, "not")) {
            // "not found"
            const left = std.mem.trim(u8, line[0..arrow_pos], " \t");
            const name_end = std.mem.indexOfScalar(u8, left, ' ') orelse left.len;
            log("WARNING: {s} not found (needed by {s})", .{ left[0..name_end], std.fs.path.basename(so_path) });
            continue;
        }
        if (lib_path[0] != '/') continue;

        // Check excludes
        const base = std.fs.path.basename(lib_path);
        var excluded = false;
        for (excludes) |ex| {
            if (std.mem.startsWith(u8, base, ex)) {
                excluded = true;
                break;
            }
        }
        if (excluded) continue;

        try deps.append(allocator, try allocator.dupe(u8, lib_path));
    }

    return deps.toOwnedSlice(allocator);
}

fn isElf(path: []const u8) bool {
    const file = std.fs.openFileAbsolute(path, .{}) catch return false;
    defer file.close();
    var magic: [4]u8 = undefined;
    const n = file.read(&magic) catch return false;
    return n == 4 and magic[0] == 0x7f and magic[1] == 'E' and magic[2] == 'L' and magic[3] == 'F';
}

fn isSoFile(name: []const u8) bool {
    // Match .so, .so.1, .so.1.2.3 etc.
    const so_pos = std.mem.indexOf(u8, name, ".so") orelse return false;
    // Make sure ".so" isn't in the middle of a longer extension (e.g. ".socket")
    const rest = name[so_pos + 3 ..];
    return isVersionSuffix(rest);
}

fn isVersionSuffix(s: []const u8) bool {
    if (s.len == 0) return true;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '.') return false;
        i += 1;
        if (i >= s.len or !std.ascii.isDigit(s[i])) return false;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    }
    return true;
}

fn copyFile(src: []const u8, dst: []const u8) !void {
    const src_file = try std.fs.openFileAbsolute(src, .{});
    defer src_file.close();
    const stat = try src_file.stat();

    // Ensure parent directory exists
    if (std.fs.path.dirnamePosix(dst)) |parent| {
        try mkdirAll(parent);
    }

    const dst_file = try std.fs.createFileAbsolute(dst, .{ .mode = stat.mode });
    defer dst_file.close();

    var buf: [8192]u8 = undefined;
    while (true) {
        const n = try src_file.read(&buf);
        if (n == 0) break;
        try dst_file.writeAll(buf[0..n]);
    }
}

fn mkdirAll(path: []const u8) !void {
    std.fs.makeDirAbsolute(path) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        error.FileNotFound => {
            // Parent doesn't exist, recurse
            if (std.fs.path.dirnamePosix(path)) |parent| {
                try mkdirAll(parent);
                std.fs.makeDirAbsolute(path) catch |err2| switch (err2) {
                    error.PathAlreadyExists => return,
                    else => return err2,
                };
            } else {
                return err;
            }
        },
        else => return err,
    };
}

fn relativePath(allocator: Allocator, from: []const u8, to: []const u8) ![]u8 {
    // Find common prefix (split by '/')
    var from_parts: std.ArrayListUnmanaged([]const u8) = .{};
    defer from_parts.deinit(allocator);
    var to_parts: std.ArrayListUnmanaged([]const u8) = .{};
    defer to_parts.deinit(allocator);

    var from_it = std.mem.splitScalar(u8, from, '/');
    while (from_it.next()) |p| {
        if (p.len > 0) try from_parts.append(allocator, p);
    }
    var to_it = std.mem.splitScalar(u8, to, '/');
    while (to_it.next()) |p| {
        if (p.len > 0) try to_parts.append(allocator, p);
    }

    // Find common prefix length
    const min_len = @min(from_parts.items.len, to_parts.items.len);
    var common: usize = 0;
    while (common < min_len and std.mem.eql(u8, from_parts.items[common], to_parts.items[common])) {
        common += 1;
    }

    // Build result
    var result: std.ArrayListUnmanaged(u8) = .{};
    const ups = from_parts.items.len - common;
    for (0..ups) |i| {
        if (i > 0) try result.append(allocator, '/');
        try result.appendSlice(allocator, "..");
    }

    for (to_parts.items[common..]) |part| {
        if (result.items.len > 0) try result.append(allocator, '/');
        try result.appendSlice(allocator, part);
    }

    if (result.items.len == 0) {
        try result.append(allocator, '.');
    }

    return result.toOwnedSlice(allocator);
}
