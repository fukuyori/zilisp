//! プロセスの環境と作業ディレクトリ、処理系の動く機械と OS（docs/ffi.ja.md §5）。
//! 返す文字列と環境の写しは呼び出し側が解放する。

const std = @import("std");
const builtin = @import("builtin");
const loader = @import("ffi_loader.zig");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const windows = builtin.os.tag == .windows;

// libc のない Linux には環境を変更する OS の API がない。main が受け取った
// Map をそのままプロセスの環境とし、子プロセスの起動にも使う。
var local_map: ?*Environ.Map = null;

pub fn init(map: *Environ.Map) void {
    if (!windows and !builtin.link_libc) local_map = map;
}

pub fn validName(name: []const u8) bool {
    return name.len != 0 and std.mem.findAny(u8, name, "=\x00") == null and std.unicode.utf8ValidateSlice(name);
}

pub fn getenv(gpa: Allocator, name: []const u8) !?[]u8 {
    if (!validName(name)) return error.InvalidEnvironmentName;
    const value = if (windows)
        Windows.environ.getAlloc(gpa, name) catch |err| switch (err) {
            error.EnvironmentVariableMissing => return null,
            else => return err,
        }
    else if (builtin.link_libc) blk: {
        const key = try gpa.dupeSentinel(u8, name, 0);
        defer gpa.free(key);
        break :blk try gpa.dupe(u8, std.mem.span(std.c.getenv(key.ptr) orelse return null));
    } else blk: {
        const map = local_map orelse return null;
        break :blk try gpa.dupe(u8, map.get(name) orelse return null);
    };
    errdefer gpa.free(value);
    if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;
    return value;
}

pub fn setenv(gpa: Allocator, name: []const u8, value: ?[]const u8) !void {
    if (!validName(name)) return error.InvalidEnvironmentName;
    if (value) |v| {
        if (std.mem.findScalar(u8, v, 0) != null) return error.InvalidEnvironmentValue;
    }
    if (windows) return Windows.set(gpa, name, value);
    if (!builtin.link_libc) {
        const map = local_map orelse return error.EnvironmentUnavailable;
        if (value) |v| try map.put(name, v) else _ = map.swapRemove(name);
        return;
    }

    const key = try gpa.dupeSentinel(u8, name, 0);
    defer gpa.free(key);
    if (value) |v| {
        const text = try gpa.dupeSentinel(u8, v, 0);
        defer gpa.free(text);
        if (Posix.setenv(key.ptr, text.ptr, 1) != 0) return error.SetEnvironmentFailed;
    } else if (Posix.unsetenv(key.ptr) != 0) return error.SetEnvironmentFailed;
}

const Posix = struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, replace: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    extern "c" fn _NSGetEnviron() *?[*:null]?[*:0]u8;
};

/// setenv で environ 自体が移動するので、起動時のポインタを保存しない。
pub fn snapshot(gpa: Allocator) !Environ.Map {
    if (windows) return Windows.environ.createMap(gpa);
    if (!builtin.link_libc) return if (local_map) |map| map.clone(gpa) else Environ.Map.init(gpa);
    const block: ?[*:null]?[*:0]u8 = if (builtin.os.tag == .macos) Posix._NSGetEnviron().* else std.c.environ;
    const entries = block orelse return Environ.Map.init(gpa);
    const current: Environ = .{ .block = .{ .slice = std.mem.span(entries) } };
    return current.createMap(gpa);
}

const Windows = struct {
    const environ: Environ = .{ .block = .global };
    extern "kernel32" fn SetEnvironmentVariableW(name: [*:0]const u16, value: ?[*:0]const u16) callconv(.winapi) i32;
    extern "kernel32" fn GetComputerNameW(name: [*]u16, size: *u32) callconv(.winapi) i32;
    extern "kernel32" fn GetModuleHandleW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;

    fn set(gpa: Allocator, name: []const u8, value: ?[]const u8) !void {
        const pair = try std.mem.concat(gpa, u8, &.{ name, "=", value orelse "" });
        defer gpa.free(pair);
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(gpa, pair);
        defer gpa.free(wide);
        // 読み込み済みの CRT はそれぞれ独自に環境を保持している。CRT は
        // 空文字列を削除と扱うため、最後に Windows 自身の環境を確定する。
        inline for (.{ "ucrtbase.dll", "msvcrt.dll" }) |dll| {
            if (GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral(dll))) |handle| {
                if (loader.lookup(@intFromPtr(handle), "_wputenv")) |address| {
                    const put: *const fn ([*:0]const u16) callconv(.c) c_int = @ptrFromInt(address);
                    _ = put(wide.ptr);
                }
            }
        }
        const split = std.mem.findScalar(u16, wide, '=') orelse unreachable;
        wide[split] = 0;
        if (SetEnvironmentVariableW(wide.ptr, if (value != null) wide[split + 1 ..].ptr else null) == 0) {
            if (value == null and std.os.windows.GetLastError() == .ENVVAR_NOT_FOUND) return;
            return error.SetEnvironmentFailed;
        }
    }
};

pub fn currentDirectory(io: std.Io, gpa: Allocator) ![:0]u8 {
    const path = try std.process.currentPathAlloc(io, gpa);
    errdefer gpa.free(path);
    if (!std.unicode.utf8ValidateSlice(path)) return error.InvalidUtf8;
    return path;
}

pub fn setCurrentDirectory(io: std.Io, path: []const u8) !void {
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.BadPathName;
    try std.process.setCurrentPath(io, path);
}

pub fn homeDirectory(gpa: Allocator) !?[]u8 {
    const path = try getenv(gpa, if (windows) "USERPROFILE" else "HOME") orelse return null;
    if (std.fs.path.isAbsolute(path)) return path;
    gpa.free(path);
    return null;
}

pub fn machineType() []const u8 {
    return @tagName(builtin.cpu.arch);
}

pub fn softwareType() []const u8 {
    return switch (builtin.os.tag) {
        .windows => "Windows",
        .linux => "Linux",
        .macos => "Darwin",
        else => @tagName(builtin.os.tag),
    };
}

pub fn machineInstance(gpa: Allocator) !?[]u8 {
    if (windows) {
        var buf: [256]u16 = undefined;
        var len: u32 = buf.len;
        if (Windows.GetComputerNameW(&buf, &len) == 0 or len == 0) return null;
        return try std.unicode.utf16LeToUtf8Alloc(gpa, buf[0..len]);
    }
    const uts = std.posix.uname();
    const name = std.mem.sliceTo(&uts.nodename, 0);
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name)) return null;
    return try gpa.dupe(u8, name);
}

pub fn softwareVersion(gpa: Allocator) !?[]u8 {
    if (windows) {
        var v: std.os.windows.OSVERSIONINFOW = undefined;
        v.dwOSVersionInfoSize = @sizeOf(@TypeOf(v));
        if (std.os.windows.ntdll.RtlGetVersion(&v) != .SUCCESS) return null;
        return try std.fmt.allocPrint(gpa, "{d}.{d}.{d}", .{ v.dwMajorVersion, v.dwMinorVersion, v.dwBuildNumber });
    }
    const uts = std.posix.uname();
    const release = std.mem.sliceTo(&uts.release, 0);
    if (release.len == 0 or !std.unicode.utf8ValidateSlice(release)) return null;
    return try gpa.dupe(u8, release);
}

test "OS environment: 作業ディレクトリと OS の情報" {
    const gpa = std.testing.allocator;
    const path = try currentDirectory(std.testing.io, gpa);
    defer gpa.free(path);
    try std.testing.expect(std.fs.path.isAbsolute(path));
    try setCurrentDirectory(std.testing.io, path);
    try std.testing.expectError(error.BadPathName, setCurrentDirectory(std.testing.io, ".\x00"));
    if (try homeDirectory(gpa)) |home| gpa.free(home);
    if (try machineInstance(gpa)) |instance| gpa.free(instance);
    if (try softwareVersion(gpa)) |version| gpa.free(version);
    try std.testing.expect(machineType().len > 0 and softwareType().len > 0);
}

test "OS environment: 変更・子に渡す環境の写し・削除" {
    const gpa = std.testing.allocator;
    var map = Environ.Map.init(gpa);
    defer map.deinit();
    const saved = local_map;
    init(&map);
    defer local_map = saved;
    const key = "ZILISP_TEST_ENV_4598";
    const old = try getenv(gpa, key);
    defer if (old) |text| gpa.free(text);
    defer setenv(gpa, key, old) catch unreachable;
    for ([_][]const u8{ "", "=", "=abc", "a=b", "a\x00b" }) |bad| {
        try std.testing.expectError(error.InvalidEnvironmentName, getenv(gpa, bad));
        try std.testing.expectError(error.InvalidEnvironmentName, setenv(gpa, bad, ""));
    }
    try std.testing.expectError(error.InvalidEnvironmentValue, setenv(gpa, key, "a\x00b"));
    for ([_][]const u8{ "日本語", "" }) |value| {
        try setenv(gpa, key, value);
        const actual = (try getenv(gpa, if (windows) "zilisp_test_env_4598" else key)).?;
        defer gpa.free(actual);
        try std.testing.expectEqualStrings(value, actual);
        if (!windows and builtin.link_libc) try std.testing.expectEqualStrings(value, std.mem.span(std.c.getenv(key).?));
        var child = try snapshot(gpa);
        defer child.deinit();
        try setenv(gpa, key, null);
        try std.testing.expect(try getenv(gpa, key) == null);
        try std.testing.expectEqualStrings(value, child.get(key).?);
    }
}

test "OS environment: Windows で先に読み込んだ CRT からも変更が見える" {
    if (!windows) return;
    const gpa = std.testing.allocator;
    const key = "ZILISP_TEST_CRT_4598";
    const old = try getenv(gpa, key);
    defer if (old) |text| gpa.free(text);
    defer setenv(gpa, key, old) catch unreachable;
    for ([_][:0]const u8{ "ucrtbase.dll", "msvcrt.dll" }) |dll| {
        const handle = loader.open(dll) orelse return error.LibraryNotFound;
        const get: *const fn ([*:0]const u8) callconv(.c) ?[*:0]const u8 =
            @ptrFromInt(loader.lookup(handle, "getenv") orelse return error.SymbolNotFound);
        const getWide: *const fn ([*:0]const u16) callconv(.c) ?[*:0]const u16 =
            @ptrFromInt(loader.lookup(handle, "_wgetenv") orelse return error.SymbolNotFound);
        const key_w = std.unicode.utf8ToUtf16LeStringLiteral(key);
        _ = get(key);
        _ = getWide(key_w);
        try setenv(gpa, key, "changed");
        try std.testing.expectEqualStrings("changed", std.mem.span(get(key) orelse return error.MissingValue));
        try setenv(gpa, key, "日本語");
        const actual = std.mem.span(getWide(key_w) orelse return error.MissingValue);
        try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("日本語"), actual);
        try setenv(gpa, key, null);
        try std.testing.expect(get(key) == null);
        try std.testing.expect(getWide(key_w) == null);
    }
}
