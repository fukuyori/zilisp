//! RUN-PROGRAM のプロセスとパイプ。子にはシェルを介さずに引数を渡す。

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const File = Io.File;
const posix = std.posix;
const windows = std.os.windows;
const linux = std.os.linux;
const is_windows = builtin.os.tag == .windows;

pub const Input = union(enum) {
    ignore,
    inherit,
    string: []const u8,

    fn mode(self: Input) Output {
        return switch (self) {
            .ignore => .ignore,
            .inherit => .inherit,
            .string => .string,
        };
    }
};
pub const Output = enum { ignore, inherit, string, output };
pub const Options = struct {
    argv: []const []const u8,
    environment: *const std.process.Environ.Map,
    directory: ?[]const u8 = null,
    input: Input = .ignore,
    output: Output = .ignore,
    stderr: Output = .ignore,
    timeout_ns: ?u64 = null,
};

pub const Result = struct {
    code: i64,
    stdout: ?[]u8,
    stderr: ?[]u8,
};

const Child = struct {
    id: ?std.process.Child.Id = null,
    stdin: ?File = null,
    stdout: ?File = null,
    stderr: ?File = null,

    fn terminate(self: *Child) void {
        if (self.id) |id| {
            if (is_windows) {
                _ = windows.ntdll.NtTerminateProcess(id, @fromBackingInt(1));
                _ = windows.ntdll.NtWaitForSingleObject(id, .FALSE, null);
                windows.CloseHandle(id);
            } else {
                // TERM を無視する子も確実に終了させる。
                while (posix.errno(posix.system.kill(id, .KILL)) == .INTR) {}
                var status: i32 = 0;
                while (posix.errno(posix.system.waitpid(id, &status, 0)) == .INTR) {}
            }
            self.id = null;
        }
    }

    fn close(self: *Child, io: Io) void {
        self.terminate();
        if (self.stdin) |f| f.close(io);
        if (self.stdout) |f| f.close(io);
        if (self.stderr) |f| f.close(io);
    }

    fn wait(self: *Child, io: Io, deadline: ?Io.Timestamp) !i64 {
        const id = self.id.?;
        if (is_windows) {
            // NtWaitForSingleObject の負の値は 100 ns を単位とする相対時間。
            const ticks: i64 = if (deadline) |end| blk: {
                const ns = end.nanoseconds - Io.Timestamp.now(io, .awake).nanoseconds;
                break :blk -@as(i64, @intCast(@divTrunc(@max(0, ns) + 99, 100)));
            } else 0;
            switch (windows.ntdll.NtWaitForSingleObject(id, .FALSE, if (deadline != null) &ticks else null)) {
                windows.NTSTATUS.WAIT_0 => {},
                .TIMEOUT => return error.Timeout,
                else => return error.WaitFailed,
            }
            self.id = null;
            defer windows.CloseHandle(id);
            var code: u32 = undefined;
            if (Win.GetExitCodeProcess(id, &code) == .FALSE) return error.WaitFailed;
            return code;
        }
        while (true) {
            var status: i32 = 0;
            const rc = posix.system.waitpid(id, &status, if (deadline != null) posix.W.NOHANG else 0);
            switch (posix.errno(rc)) {
                .INTR => continue,
                .SUCCESS => {},
                .CHILD => {
                    self.id = null;
                    return error.WaitFailed;
                },
                else => return error.WaitFailed,
            }
            if (rc != 0) {
                self.id = null;
                const s: u32 = @bitCast(status);
                if (posix.W.IFEXITED(s)) return posix.W.EXITSTATUS(s);
                if (posix.W.IFSIGNALED(s)) return -@as(i32, @intCast(@backingInt(posix.W.TERMSIG(s))));
                return error.WaitFailed;
            }
            const ns = deadline.?.nanoseconds - Io.Timestamp.now(io, .awake).nanoseconds;
            if (ns <= 0) return error.Timeout;
            try io.sleep(.fromNanoseconds(@min(ns, 5 * std.time.ns_per_ms)), .awake);
        }
    }
};

// 両方の出力を読み進めながら入力を書く。呼び出し側のアリーナは並行して使わない。
const scratch = std.heap.page_allocator;

fn drain(io: Io, f: File, bytes: *std.ArrayList(u8)) anyerror!void {
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = f.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        if (n == 0) return;
        try bytes.appendSlice(scratch, buf[0..n]);
    }
}

fn feed(io: Io, f: File, bytes: []const u8) anyerror!void {
    f.writeStreamingAll(io, bytes) catch |err| switch (err) {
        // 子は入力を最後まで読まずに終了してもよい。
        error.BrokenPipe => {},
        else => return err,
    };
}

fn transfer(io: Io, child: *Child, opts: Options, deadline: ?Io.Timestamp, out: *std.ArrayList(u8), err: *std.ArrayList(u8)) !void {
    const Event = union(enum) { read: anyerror!void, write: anyerror!void, timeout: Io.Cancelable!void };
    var queue: [4]Event = undefined;
    var pending = Io.Select(Event).init(io, &queue);
    defer pending.cancelDiscard();
    // 同期パイプの読み書きで待っていても、先に子を止めれば待機を解除できる。
    errdefer child.terminate();
    var count: usize = 0;
    for ([_]?File{ child.stdout, child.stderr }, [_]*std.ArrayList(u8){ out, err }) |pipe, bytes| {
        if (pipe) |f| {
            try pending.concurrent(.read, drain, .{ io, f, bytes });
            count += 1;
        }
    }
    if (child.stdin) |f| {
        try pending.concurrent(.write, feed, .{ io, f, opts.input.string });
        count += 1;
    }
    if (count == 0) return;
    if (deadline) |end| try pending.concurrent(.timeout, Io.Clock.Timestamp.wait, .{ end.withClock(.awake), io });
    for (0..count) |_| switch (try pending.await()) {
        .read => |r| try r,
        .write => |r| {
            child.stdin.?.close(io);
            child.stdin = null;
            try r;
        },
        .timeout => return error.Timeout,
    };
}

/// 捕捉した stdout と stderr は呼び出し側が gpa.free する。
pub fn run(gpa: Allocator, io: Io, opts: Options) !Result {
    if (opts.argv.len == 0 or opts.argv[0].len == 0) return error.FileNotFound;
    for (opts.argv) |arg| if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidArgument;
    if (opts.directory) |d| if (std.mem.findScalar(u8, d, 0) != null) return error.InvalidArgument;
    var child: Child = .{};
    defer child.close(io);
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        if (is_windows) {
            try Win.spawn(a, &child, opts);
        } else {
            // 子で chdir する前のパスを確定する。argv[0] は書き換えない。
            const name = opts.argv[0];
            const path = if (std.mem.findScalar(u8, name, '/') == null)
                null
            else if (std.fs.path.isAbsolute(name))
                name
            else
                try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(io, a), name });
            if (builtin.os.tag == .linux)
                try Linux.spawn(a, &child, opts, path)
            else
                try spawnPosix(io, &child, opts, path);
        }
    }
    const deadline = if (opts.timeout_ns) |ns| Io.Timestamp.now(io, .awake).addDuration(.fromNanoseconds(ns)) else null;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(scratch);
    var err: std.ArrayList(u8) = .empty;
    defer err.deinit(scratch);
    try transfer(io, &child, opts, deadline, &out, &err);
    const code = try child.wait(io, deadline);
    if (!std.unicode.utf8ValidateSlice(out.items) or !std.unicode.utf8ValidateSlice(err.items)) return error.InvalidUtf8;
    const stdout = if (opts.output == .string) try gpa.dupe(u8, out.items) else null;
    errdefer if (stdout) |s| gpa.free(s);
    return .{ .code = code, .stdout = stdout, .stderr = if (opts.stderr == .string) try gpa.dupe(u8, err.items) else null };
}

fn redirect(mode: Output) std.process.SpawnOptions.StdIo {
    return switch (mode) {
        .inherit => .inherit,
        .ignore => .ignore,
        .string => .pipe,
        // posix_spawn のファイル操作は stdin, stdout, stderr の順。
        .output => .{ .file = .stdout() },
    };
}

fn spawnPosix(io: Io, child: *Child, opts: Options, path: ?[]const u8) !void {
    const p = try std.process.spawn(io, .{
        .exe = if (path) |exe| .{ .explicit = .{ .dir = .cwd(), .path = exe } } else .detect,
        .argv = opts.argv,
        .environ_map = opts.environment,
        .cwd = if (opts.directory) |dir| .{ .path = dir } else .inherit,
        .stdin = redirect(opts.input.mode()),
        .stdout = redirect(opts.output),
        .stderr = redirect(opts.stderr),
    });
    child.* = .{ .id = p.id, .stdin = p.stdin, .stdout = p.stdout, .stderr = p.stderr };
}

// Linux では exec 失敗時にも pid と全パイプを保持し、必ず close と wait を行う。
// fork の前に文字列を組み立て、子側はシステムコールだけで exec まで進める。
const Linux = struct {
    fn pipe() ![2]i32 {
        var fds: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.SystemResources;
        if (fds[0] < 3 or fds[1] < 3) {
            for (fds) |fd| _ = linux.close(fd);
            return error.MissingStandardHandle;
        }
        return fds;
    }

    fn stream(parent: *?File, mode: Output, index: i32) !i32 {
        switch (mode) {
            .output => return 1,
            .inherit => return index,
            .ignore => {
                const fd = linux.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
                if (linux.errno(fd) != .SUCCESS) return error.SystemResources;
                return @intCast(fd);
            },
            .string => {
                const ends = try pipe();
                const parent_end: usize = @intFromBool(index == 0);
                parent.* = .{ .handle = ends[parent_end], .flags = .{ .nonblocking = false } };
                return ends[1 - parent_end];
            },
        }
    }

    fn fail(channel: i32, reason: linux.E) noreturn {
        const byte = [_]u8{@intCast(@backingInt(reason))};
        while (linux.errno(linux.write(channel, &byte, 1)) == .INTR) {}
        linux.exit_group(127);
    }

    fn spawn(a: Allocator, child: *Child, opts: Options, executable_path: ?[]const u8) !void {
        const argv = try a.allocSentinel(?[*:0]const u8, opts.argv.len, null);
        for (argv, opts.argv) |*ptr, arg| ptr.* = try a.dupeSentinel(u8, arg, 0);
        const env = try opts.environment.createPosixBlock(a, .{});
        const cwd = if (opts.directory) |dir| try a.dupeSentinel(u8, dir, 0) else null;
        var names: std.ArrayList([*:0]const u8) = .empty;
        const program = opts.argv[0];
        if (executable_path) |exe| {
            try names.append(a, try a.dupeSentinel(u8, exe, 0));
        } else {
            var path = std.mem.splitScalar(u8, opts.environment.get("PATH") orelse "/usr/bin:/bin", ':');
            while (path.next()) |dir| {
                try names.append(a, if (dir.len == 0) argv[0].? else try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, program }, 0));
            }
        }
        const channel = try pipe();
        defer _ = linux.close(channel[0]);
        {
            defer _ = linux.close(channel[1]);
            var streams = [_]i32{ 0, 1, 2 };
            defer for (streams) |fd| {
                if (fd > 2) _ = linux.close(fd);
            };
            streams[0] = try stream(&child.stdin, opts.input.mode(), 0);
            streams[1] = try stream(&child.stdout, opts.output, 1);
            streams[2] = try stream(&child.stderr, opts.stderr, 2);
            const pid = linux.fork();
            if (linux.errno(pid) != .SUCCESS) return error.SystemResources;
            if (pid == 0) {
                if (cwd) |dir| {
                    const e = linux.errno(linux.chdir(dir));
                    if (e != .SUCCESS) fail(channel[1], e);
                }
                for (streams, 0..) |fd, index| {
                    if (fd == index) continue;
                    const e = linux.errno(linux.dup3(fd, @intCast(index), 0));
                    if (e != .SUCCESS) fail(channel[1], e);
                }
                var reason: linux.E = .NOENT;
                for (names.items) |name| {
                    switch (linux.errno(linux.execve(name, argv.ptr, env.slice.ptr))) {
                        .NOENT, .NOTDIR => {},
                        .ACCES => reason = .ACCES,
                        else => |e| fail(channel[1], e),
                    }
                }
                fail(channel[1], reason);
            }
            child.id = @intCast(pid);
        }
        // exec に成功すれば CLOEXEC で書き手が閉じる。失敗時は errno が届く。
        var byte: [1]u8 = undefined;
        while (true) {
            const n = linux.read(channel[0], &byte, 1);
            if (n == 0) return;
            if (n == 1) return switch (@as(linux.E, @fromBackingInt(byte[0]))) {
                .NOENT, .NOTDIR => error.FileNotFound,
                .ACCES => error.AccessDenied,
                else => error.InvalidExecutable,
            };
            if (linux.errno(n) != .INTR) return error.SpawnFailed;
        }
    }
};

const Win = struct {
    const H = windows.HANDLE;
    const B = windows.BOOL;
    const Startup = extern struct { info: windows.STARTUPINFOW, attributes: *anyopaque };

    extern "kernel32" fn GetExitCodeProcess(H, *u32) callconv(.winapi) B;
    extern "kernel32" fn GetFullPathNameW([*:0]const u16, u32, [*]u16, ?*[*]u16) callconv(.winapi) u32;
    extern "kernel32" fn GetSystemDirectoryW([*]u16, u32) callconv(.winapi) u32;
    extern "kernel32" fn GetFileAttributesW([*:0]const u16) callconv(.winapi) u32;
    extern "kernel32" fn CreatePipe(*H, *H, ?*windows.SECURITY_ATTRIBUTES, u32) callconv(.winapi) B;
    extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*windows.SECURITY_ATTRIBUTES, u32, u32, ?H) callconv(.winapi) H;
    extern "kernel32" fn DuplicateHandle(H, H, H, *H, u32, B, u32) callconv(.winapi) B;
    extern "kernel32" fn InitializeProcThreadAttributeList(?*anyopaque, u32, u32, *usize) callconv(.winapi) B;
    extern "kernel32" fn DeleteProcThreadAttributeList(*anyopaque) callconv(.winapi) void;
    extern "kernel32" fn UpdateProcThreadAttribute(*anyopaque, u32, usize, *anyopaque, usize, ?*anyopaque, ?*usize) callconv(.winapi) B;

    // cmd.exe など独自に引数を読むプログラムのため、必要な引数だけを引用する。
    fn commandLine(a: Allocator, argv: []const []const u8) ![:0]u16 {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(a);
        for (argv, 0..) |arg, i| {
            if (i != 0) try bytes.append(a, ' ');
            if (arg.len != 0 and std.mem.findAny(u8, arg, " \t\r\n\"") == null) {
                try bytes.appendSlice(a, arg);
                continue;
            }
            try bytes.append(a, '"');
            // argv[0] の \ は引用符の直前でもそのまま。名前中の引用符は executableName で拒否済み。
            if (i == 0) {
                try bytes.appendSlice(a, arg);
                try bytes.append(a, '"');
                continue;
            }
            var slash: usize = 0;
            for (arg) |c| {
                if (c == '"') @memset(try bytes.addManyAsSlice(a, slash + 1), '\\');
                try bytes.append(a, c);
                slash = if (c == '\\') slash + 1 else 0;
            }
            @memset(try bytes.addManyAsSlice(a, slash), '\\');
            try bytes.append(a, '"');
        }
        return std.unicode.utf8ToUtf16LeAllocZ(a, bytes.items);
    }

    fn executableName(a: Allocator, name: []const u8) ![]const u8 {
        // PATHEXT を使うと、拡張子を省いたときにも cmd.exe を起動し得る。
        if (std.mem.findScalar(u8, name, '"') != null) return error.InvalidExecutable;
        const clean = std.mem.trimEnd(u8, name, " .");
        if (std.ascii.endsWithIgnoreCase(clean, ".bat") or std.ascii.endsWithIgnoreCase(clean, ".cmd")) return error.BatchFile;
        if (clean.len == 0 or clean.len != name.len) return error.InvalidExecutable;
        if (std.ascii.endsWithIgnoreCase(name, ".exe") or std.ascii.endsWithIgnoreCase(name, ".com")) return name;
        return std.mem.concat(a, u8, &.{ name, ".exe" });
    }

    fn executable(a: Allocator, opts: Options) ![*:0]const u16 {
        const name = try executableName(a, opts.argv[0]);
        const buf = try a.alloc(u16, windows.PATH_MAX_WIDE + 1);
        if (std.mem.findAny(u8, name, "/\\:") != null) {
            const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, name);
            const len = GetFullPathNameW(wide.ptr, @intCast(buf.len), buf.ptr, null);
            if (len == 0) return error.FileNotFound;
            if (len >= buf.len) return error.NameTooLong;
            return @ptrCast(buf.ptr);
        }
        // 暗黙の探索先を持つ SearchPathW は使わない。PATH が空の場合とない場合を区別する。
        const path = opts.environment.get("PATH") orelse blk: {
            const len = GetSystemDirectoryW(buf.ptr, @intCast(buf.len));
            if (len == 0 or len >= buf.len) return error.FileNotFound;
            break :blk try std.unicode.utf16LeToUtf8Alloc(a, buf[0..len]);
        };
        var dirs = std.mem.splitScalar(u8, path, ';');
        while (dirs.next()) |dir| {
            // ドライブを省いたルート相対パスも除く。
            const sep = std.fs.path.isSep;
            if (dir.len < 3 or !((std.ascii.isAlphabetic(dir[0]) and dir[1] == ':' and sep(dir[2])) or
                (sep(dir[0]) and sep(dir[1]) and !sep(dir[2])))) continue;
            const candidate = try std.fs.path.join(a, &.{ dir, name });
            const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, candidate);
            const attrs = GetFileAttributesW(wide.ptr);
            if (attrs != 0xffffffff and attrs & 0x10 == 0) return wide.ptr;
        }
        return error.FileNotFound;
    }

    fn stream(parent: *?File, mode: Output, index: usize) !H {
        var sa: windows.SECURITY_ATTRIBUTES = .{ .nLength = @sizeOf(windows.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = null, .bInheritHandle = .TRUE };
        switch (mode) {
            .output => unreachable,
            .inherit => {
                const file = switch (index) {
                    0 => File.stdin(),
                    1 => File.stdout(),
                    else => File.stderr(),
                };
                const current = windows.GetCurrentProcess();
                var handle: H = undefined;
                const duplicate_same_access = 2;
                if (DuplicateHandle(current, file.handle, current, &handle, 0, .TRUE, duplicate_same_access) == .FALSE) return error.MissingStandardHandle;
                return handle;
            },
            .ignore => {
                const read_write = 0xc0000000;
                const share_read_write = 3;
                const open_existing = 3;
                const nul = CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("NUL"), read_write, share_read_write, &sa, open_existing, 0, null);
                if (nul == windows.INVALID_HANDLE_VALUE) return error.SystemResources;
                return nul;
            },
            .string => {
                var ends: [2]H = undefined;
                if (CreatePipe(&ends[0], &ends[1], &sa, 65536) == .FALSE) return error.SystemResources;
                const parent_end: usize = @intFromBool(index == 0);
                parent.* = .{ .handle = ends[parent_end], .flags = .{ .nonblocking = false } };
                return ends[1 - parent_end];
            },
        }
    }

    fn spawn(a: Allocator, child: *Child, opts: Options) !void {
        const app = try executable(a, opts);
        const line = try commandLine(a, opts.argv);
        const dir = if (opts.directory) |dir| try std.unicode.utf8ToUtf16LeAllocZ(a, dir) else null;
        const env = try opts.environment.createWindowsBlock(a, .{});
        const input = try stream(&child.stdin, opts.input.mode(), 0);
        defer windows.CloseHandle(input);
        const output = try stream(&child.stdout, opts.output, 1);
        defer windows.CloseHandle(output);
        const merge = opts.stderr == .output;
        const err = if (merge) output else try stream(&child.stderr, opts.stderr, 2);
        defer if (!merge) windows.CloseHandle(err);

        // 親側のパイプ端などを継承すると EOF が来ない。継承するハンドルを限定する。
        var handles = [_]H{ input, output, err };
        var size: usize = 0;
        _ = InitializeProcThreadAttributeList(null, 1, 0, &size);
        if (size == 0) return error.SystemResources;
        const attrs = try a.alignedAlloc(u8, .of(usize), size);
        if (InitializeProcThreadAttributeList(attrs.ptr, 1, 0, &size) == .FALSE) return error.SystemResources;
        defer DeleteProcThreadAttributeList(attrs.ptr);
        const handle_list = 0x20002;
        if (UpdateProcThreadAttribute(attrs.ptr, 0, handle_list, &handles, @sizeOf(H) * @as(usize, if (merge) 2 else 3), null, null) == .FALSE) return error.SystemResources;
        var startup: Startup = .{ .info = std.mem.zeroes(windows.STARTUPINFOW), .attributes = attrs.ptr };
        startup.info.cb = @sizeOf(Startup);
        startup.info.dwFlags = windows.STARTF_USESTDHANDLES;
        startup.info.hStdInput = input;
        startup.info.hStdOutput = output;
        startup.info.hStdError = err;
        var p: windows.PROCESS.INFORMATION = undefined;
        const flags: windows.CreateProcessFlags = .{ .extended_startupinfo_present = true, .create_unicode_environment = true };
        if (windows.kernel32.CreateProcessW(app, line.ptr, null, null, .TRUE, flags, env.slice.ptr, if (dir) |d| d.ptr else null, &startup.info, &p) == .FALSE) {
            return switch (windows.GetLastError()) {
                .FILE_NOT_FOUND, .PATH_NOT_FOUND, .DIRECTORY => error.FileNotFound,
                .ACCESS_DENIED => error.AccessDenied,
                else => error.SpawnFailed,
            };
        }
        windows.CloseHandle(p.hThread);
        child.id = p.hProcess;
    }
};

test "run-program: 存在しないプログラムの起動エラー" {
    const t = std.testing;
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    try t.expectError(error.FileNotFound, run(t.allocator, t.io, .{
        .argv = &.{"./zilisp-missing-4598.exe"},
        .environment = &env,
        .input = .{ .string = "x" },
        .output = .string,
        .stderr = .string,
    }));
}

test "run-program: Windows のバッチファイルを起動前に拒否する" {
    for ([_][]const u8{ "a.cmd", "a.BaT", "path/to/xyz.CMD", "a.bat.", "a.cmd ", "a.CmD . ." }) |name| {
        try std.testing.expectError(error.BatchFile, Win.executableName(std.testing.allocator, name));
    }
}

test "run-program: Windows の版番号を含む名前に .exe を補う" {
    const a = std.testing.allocator;
    const name = try Win.executableName(a, "python3.12");
    defer a.free(name);
    try std.testing.expectEqualStrings("python3.12.exe", name);
    try std.testing.expectEqualStrings("a.COM", try Win.executableName(a, "a.COM"));
}

fn expectCommandLine(args: []const []const u8, comptime expected: []const u8) !void {
    const t = std.testing;
    const line = try Win.commandLine(t.allocator, args);
    defer t.allocator.free(line);
    try t.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral(expected), line);
    var it = try std.process.Args.Iterator.Windows.init(t.allocator, line);
    defer it.deinit();
    for (args) |arg| try t.expectEqualStrings(arg, it.next().?);
    try t.expect(it.next() == null);
}

test "run-program: Windows の引用と末尾のバックスラッシュ" {
    try expectCommandLine(&.{ "cmd", "/c", "a\\b\\", "日本語", "&" }, "cmd /c a\\b\\ 日本語 &");
    try expectCommandLine(&.{ "a b\\", "", "a b", "a\tb", "a\nb", "a\rb" }, "\"a b\\\" \"\" \"a b\" \"a\tb\" \"a\nb\" \"a\rb\"");
    try expectCommandLine(&.{ "my app.exe", "a b\\", "a\\\"b", "a\"b" },
        \\"my app.exe" "a b\\" "a\\\"b" "a\"b"
    );
}

test "run-program: Windows の cmd /c exit 5" {
    if (!is_windows) return error.SkipZigTest;
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const result = try run(t.allocator, t.io, .{
        .argv = &.{ "cmd", "/c", "exit", "5" },
        .environment = &env,
    });
    try t.expectEqual(5, result.code);
}
