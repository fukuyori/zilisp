//! FFI の共有ライブラリ（docs/ffi.ja.md §3）。関数のアドレスを使い続けるため、
//! 開いたライブラリは処理系の終了まで閉じない。

const std = @import("std");
const builtin = @import("builtin");

pub const supported = builtin.os.tag == .windows or builtin.link_libc;

pub fn open(name: [:0]const u8) ?usize {
    if (!supported or name.len == 0 or std.mem.findScalar(u8, name, 0) != null) return null;
    if (builtin.os.tag == .windows) return Windows.openLibrary(name);
    const handle = std.c.dlopen(name.ptr, .{ .NOW = true }) orelse return null;
    return @intFromPtr(handle);
}

pub fn lookup(handle: usize, name: [:0]const u8) ?usize {
    if (!supported or handle == 0 or name.len == 0 or std.mem.findScalar(u8, name, 0) != null) return null;
    const address = if (builtin.os.tag == .windows)
        Windows.GetProcAddress(@ptrFromInt(handle), name.ptr)
    else
        std.c.dlsym(@ptrFromInt(handle), name.ptr);
    return @intFromPtr(address orelse return null);
}

const Windows = struct {
    const LOAD_LIBRARY_SEARCH_DEFAULT_DIRS = 0x1000;
    const LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR = 0x100;

    extern "kernel32" fn LoadLibraryExW(name: [*:0]const u16, file: ?*anyopaque, flags: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(handle: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetFullPathNameW(name: [*:0]const u16, size: u32, buf: [*]u16, part: ?*[*]u16) callconv(.winapi) u32;

    fn openLibrary(name: []const u8) ?usize {
        const allocator = std.heap.page_allocator;
        const wide = std.unicode.utf8ToUtf16LeAllocZ(allocator, name) catch return null;
        defer allocator.free(wide);

        // 名前だけならカレントディレクトリを検索しない。パスの指定があれば
        // 絶対パスに直し、依存する DLL の検索にはそのディレクトリも使う。
        if (std.mem.findAny(u8, name, "/\\:") == null) {
            return @intFromPtr(LoadLibraryExW(wide.ptr, null, LOAD_LIBRARY_SEARCH_DEFAULT_DIRS) orelse return null);
        }
        const path = allocator.alloc(u16, std.os.windows.PATH_MAX_WIDE + 1) catch return null;
        defer allocator.free(path);
        const len = GetFullPathNameW(wide.ptr, @intCast(path.len), path.ptr, null);
        if (len == 0 or len >= path.len) return null;
        const flags = LOAD_LIBRARY_SEARCH_DEFAULT_DIRS | LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR;
        return @intFromPtr(LoadLibraryExW(path[0..len :0].ptr, null, flags) orelse return null);
    }
};
