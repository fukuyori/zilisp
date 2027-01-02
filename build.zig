//! Zilisp のビルド定義。
//!
//!   zig build                 実行ファイルを zig-out/bin/ に出力する
//!   zig build run -- ARGS     実行する
//!   zig build test            単体テストを実行する
//!   zig build bench           ベンチマークを ReleaseFast で実行する（詳細設計 §13.2）
//!   zig build lang-test       言語試験（VM）
//!   zig build eval-check      教材のブロックを VM と SBCL で実行して比べる（-Dsbcl=SBCL のパス）
//!   zig build chain-check     教材を章ごとに続けて実行し、フォームごとに SBCL と比べる
//!   zig build native-test     言語試験をネイティブバックエンドで実行し、VM と同じ結果かを確かめる（-Doptimize で最適化を指定）
//!
//! 2段階ビルド（標準ライブラリのネイティブ化。詳細設計 §11.3）は Phase 12 で追加する。

const std = @import("std");

// Linux の GNU ABI だけ glibc に動的リンクする。ほかの対象は Zig の既定に従う。
fn linkLibC(target: std.Build.ResolvedTarget) ?bool {
    return if (target.result.os.tag == .linux and target.result.abi.isGnu()) true else null;
}

// x86_64 Linux の Debug でもコールバック入口のインラインアセンブリを使う。
fn ffiLlvm(target: std.Build.ResolvedTarget) ?bool {
    return if (target.result.cpu.arch == .x86_64 and (linkLibC(target) orelse false)) true else null;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "zilisp",
        .use_llvm = ffiLlvm(target),
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .link_libc = linkLibC(target),
            .optimize = optimize,
        }),
    });
    const stack_size = @import("src/runtime/stack.zig").stack_size;
    exe.stack_size = stack_size;
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run zilisp");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{ .root_module = exe.root_module, .use_llvm = ffiLlvm(target) });
    unit_tests.stack_size = stack_size;
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);

    // ベンチマークは常に ReleaseFast でビルドする（速度最優先。基本設計 §17）
    const zilisp_lib_fast = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .link_libc = linkLibC(target),
        .optimize = .ReleaseFast,
    });
    const bench_exe = b.addExecutable(.{
        .name = "zilisp-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/bench/main.zig"),
            .target = target,
            .link_libc = linkLibC(target),
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "zilisp", .module = zilisp_lib_fast }},
        }),
    });
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.addPassthruArgs();
    const bench_step = b.step("bench", "Run benchmarks (ReleaseFast)");
    bench_step.dependOn(&run_bench.step);

    // FFI 試験の共有ライブラリは実行器のホストではなく、本体と同じ対象で作る。
    // 通常のインストールには含めず、両方の言語試験で zig-out/ffi/ を参照する。
    const ffi_lib = b.addLibrary(.{
        .name = "zilisp_ffi_test",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    ffi_lib.root_module.addCSourceFile(.{ .file = b.path("tests/ffi/calls.c") });
    const install_ffi = b.addInstallFile(ffi_lib.getEmittedBin(), b.fmt("ffi/{s}", .{ffi_lib.out_filename}));
    b.step("ffi-test-lib", "Build the shared library for FFI tests").dependOn(&install_ffi.step);

    // run-program の子も本体と同じ対象で作り、シェルや外部コマンドに依存せずに試験する。
    const os_child = b.addExecutable(.{
        .name = "zilisp_os_child",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/os/child.zig"),
            .target = target,
            .link_libc = linkLibC(target),
            .optimize = optimize,
        }),
    });
    const install_child = b.addInstallFile(os_child.getEmittedBin(), b.fmt("ffi/{s}", .{os_child.out_filename}));
    b.step("os-test-child", "Build the child executable for run-program tests").dependOn(&install_child.step);

    // 言語試験：tests/language/*.lisp を zilisp で実行し、*.expected と比べる
    const lang_test_exe = b.addExecutable(.{
        .name = "zilisp-lang-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/lang_test/main.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const run_lang_test = b.addRunArtifact(lang_test_exe);
    run_lang_test.step.dependOn(&install_ffi.step);
    run_lang_test.step.dependOn(&install_child.step);
    run_lang_test.addArtifactArg(exe);
    run_lang_test.addArg("tests/language");
    run_lang_test.has_side_effects = true;
    const lang_test_step = b.step("lang-test", "Run language tests (tests/language)");
    lang_test_step.dependOn(&run_lang_test.step);

    // 処理系の本体を道具から使うためのモジュール（src/ を根にする。Reader は src/unicode/ の表も使う）
    const zilisp_lib_host = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = b.graph.host,
        .link_libc = linkLibC(b.graph.host),
    });

    // ネイティブバックエンドの試験（Phase 12。詳細設計 §5.1「意味論の一致は、全言語試験を VM とネイティブの両方で
    // 実行して確認する」）：tests/language/eval/*.lisp を zilisp --emit-zig で Zig のソースにし、ランタイムと一緒に
    // コンパイルして実行する。標準出力を *.expected（VM の言語試験と同じ期待値）と、終了コードを *.exit と比べる。
    // ディレクトリは実行器が実行時に読む（build.zig の構成はキャッシュされ、ファイルを足しても作り直されないため）
    const native_test_exe = b.addExecutable(.{
        .name = "zilisp-native-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/native_test/main.zig"),
            .imports = &.{.{ .name = "zilisp", .module = zilisp_lib_host }},
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const run_native_test = b.addRunArtifact(native_test_exe);
    run_native_test.step.dependOn(&install_ffi.step);
    run_native_test.step.dependOn(&install_child.step);
    run_native_test.addArtifactArg(exe);
    run_native_test.addArg(b.graph.zig_exe);
    run_native_test.addArg("tests/language/eval");
    run_native_test.addArg("src/lib.zig");
    run_native_test.addArg(".zig-cache/native-test");
    run_native_test.addArg(@tagName(optimize));
    // -Dcpu だけを指定したときも、対象はネイティブのままにする。
    const q = target.query;
    const native = q.cpu_arch == null and q.isNativeOs() and q.isNativeAbi();
    run_native_test.addArg(if (native) "-" else q.zigTriple(b.allocator) catch @panic("OOM"));
    run_native_test.addArg(if (q.isNativeCpu()) "-" else q.serializeCpuAlloc(b.allocator) catch @panic("OOM"));
    run_native_test.addArg(if (linkLibC(target) orelse false) "libc" else "default");
    run_native_test.has_side_effects = true;
    const native_step = b.step("native-test", "Compile tests/language/eval with the native backend and compare with the VM results");
    native_step.dependOn(&run_native_test.step);

    const sbcl_path = b.option([]const u8, "sbcl", "Path to the SBCL executable (eval-check, chain-check)") orelse "sbcl";
    const curriculum = b.createModule(.{ .root_source_file = b.path("tools/curriculum.zig"), .target = b.graph.host });
    inline for (.{
        .{ "eval", "Run curriculum blocks with the Zilisp VM and compare with SBCL" },
        .{ "chain", "Run each chapter in sequence and compare forms with SBCL" },
    }) |check| {
        const name = check[0];
        const tool = b.addExecutable(.{
            .name = "zilisp-" ++ name ++ "-check",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/" ++ name ++ "_check/main.zig"),
                .target = b.graph.host,
                .optimize = .Debug,
                .imports = &.{.{ .name = "curriculum", .module = curriculum }},
            }),
        });
        const run = b.addRunArtifact(tool);
        run.addArtifactArg(exe);
        run.addArgs(&.{ sbcl_path, ".work/samples", ".zig-cache/" ++ name ++ "-check", "compatibility/" ++ name ++ "-status.md" });
        run.has_side_effects = true;
        b.step(name ++ "-check", check[1]).dependOn(&run.step);
    }

    // 教材のコードブロックの抽出（詳細設計 §12）：zig build extract-samples -- <教材> <出力先>
    const extract_exe = b.addExecutable(.{
        .name = "zilisp-extract-samples",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/extract_samples/main.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const run_extract = b.addRunArtifact(extract_exe);
    run_extract.addPassthruArgs();
    run_extract.has_side_effects = true;
    const extract_step = b.step("extract-samples", "Extract Lisp code blocks from the curriculum Markdown");
    extract_step.dependOn(&run_extract.step);

    // 教材のブロックを Reader で読み、SBCL の結果と比べる：zig build reader-check -- .work/samples
    const reader_check_exe = b.addExecutable(.{
        .name = "zilisp-reader-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/reader_check/main.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .imports = &.{.{ .name = "zilisp", .module = zilisp_lib_host }},
        }),
    });
    const run_reader_check = b.addRunArtifact(reader_check_exe);
    run_reader_check.addPassthruArgs();
    run_reader_check.has_side_effects = true;
    const reader_check_step = b.step("reader-check", "Read curriculum blocks with the Zilisp reader and compare with SBCL");
    reader_check_step.dependOn(&run_reader_check.step);

    // Unicode の文字の表（Phase 21.5。詳細設計 §11.2）：data/unicode/ の UCD から src/unicode/tables.zig を作る。
    // 表はコミットしておく（ネイティブバックエンドが src/lib.zig を直接コンパイルするため、ビルドの途中で作る表は使えない）。
    //   zig build gen-unicode    作り直す
    //   zig build test           表が UCD から作ったものと同じかを確かめる（--check）
    const gen_unicode_exe = b.addExecutable(.{
        .name = "zilisp-gen-unicode",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/gen_unicode/main.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const ucd_args = [_][]const u8{ "data/unicode/UnicodeData.txt", "data/unicode/SpecialCasing.txt", "src/unicode/tables.zig" };
    const run_gen_unicode = b.addRunArtifact(gen_unicode_exe);
    run_gen_unicode.addArgs(&ucd_args);
    run_gen_unicode.has_side_effects = true;
    const gen_unicode_step = b.step("gen-unicode", "Generate src/unicode/tables.zig from the UCD in data/unicode");
    gen_unicode_step.dependOn(&run_gen_unicode.step);
    const check_unicode = b.addRunArtifact(gen_unicode_exe);
    check_unicode.addArgs(&ucd_args);
    check_unicode.addArg("--check");
    check_unicode.has_side_effects = true;
    test_step.dependOn(&check_unicode.step);

    // 道具の単体テストも test に含める
    for ([_][]const u8{ "tools/extract_samples/main.zig", "tools/lang_test/main.zig", "tools/native_test/main.zig", "tools/eval_check/main.zig", "tools/chain_check/main.zig", "tools/curriculum.zig", "tools/gen_unicode/main.zig", "tests/bench/main.zig" }) |path| {
        const t = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = b.graph.host,
            .imports = &.{.{ .name = "zilisp", .module = zilisp_lib_host }},
        }) });
        t.root_module.addImport("curriculum", curriculum);
        t.stack_size = stack_size;
        test_step.dependOn(&b.addRunArtifact(t).step);
    }
}
