# Design of the Zilisp FFI, external memory, OS functions and loading (Phase 31)

[日本語](ffi.ja.md)

| Item | Content |
|---|---|
| Version | 1.1 (2026-12-31; applies the 12 points of the Codex review of 1.0) |
| tque | #324 |
| Parent documents | Basic design v0.4 §5.4, §10.2, §11; detailed design §3.6, §3.8, §6.1 |
| Acceptance | The same Lisp program runs on Windows x86-64, Linux x86-64 and macOS AArch64. Use after free, double free and out-of-range access of external memory become conditions (the extent of the guarantee is in §4.2) |

This document is a design; the implementation follows. The calling conventions of §3.2 are checked on each OS in stage 2 of §7.

## 1. Decisions (approved by Lemon on 2026-12-31)

| No. | Decision | Reason |
|---|---|---|
| F1 | The Linux distribution changes from static linking with musl to dynamic linking with glibc (2.28 or later). A static musl build can still be made from source; using the FFI there signals `zilisp:unimplemented` | A static executable cannot use the shared libraries of the OS (§2). The window and sound of Phase 45 need them too |
| F2 | Calls to C functions are implemented in Zilisp itself, without libffi | No new external dependency. Types are limited to integers, pointers and floats |
| F3 | Loading is limited to standard features such as `require` and `provide`, and a minimal `asdf`. The real ASDF is not run. `ql:quickload` comes in Phase 32 or later | The amount of work can be foreseen |

Because of F1, the distribution does not run on Linux systems with a glibc older than 2.28 or without glibc (such as Alpine).

## 2. Basis for F1 (measured on 2026-12-31 on Ubuntu under WSL, glibc 2.43)

- Loading shared libraries: the static build does not find `libm.so.6` by name, and cannot get `pow` even when the library is opened by its absolute path. In the dynamic build `pow(2, 10)` returns 1024, and `libX11.so.6` can be opened too.
- Zilisp itself was built both ways and compared. The range where printing nested lists reaches its limit is the same (50,000 levels succeed, 100,000 end in a `storage-condition`), and the time of a short computation is about the same (17-23 ms and 18-20 ms). The dynamic build requires glibc 2.28.

## 3. Calling C functions

The package is `zilisp-ffi`.

```lisp
(define-foreign-library libm
  (:windows "ucrtbase.dll")
  (:darwin  "libSystem.B.dylib")
  (:linux   "libm.so.6"))

(define-foreign-function (c-pow "pow" :library libm) :double
  (x :double)
  (y :double))

(c-pow 2d0 10d0) ; => 1024.0d0
```

- `define-foreign-library` registers a name per OS. The OS keys are `:windows`, `:darwin` and `:linux`, as in `*features*`. A library is opened on the first call and stays open until Zilisp exits.
- `define-foreign-function` defines a Lisp function. The address of the C function is looked up on the first call and remembered.
- A missing library or function signals `foreign-library-error` or `foreign-function-error` (both subtypes of `error`).
- A library given by name only follows the search rules of the OS. On Windows the current directory is excluded from the search.

### 3.1 Types

| Type | Lisp value | Notes |
|---|---|---|
| `:int8` to `:int64`, `:uint8` to `:uint64` | integer | out of range is a type-error |
| `:int`, `:uint`, `:long`, `:ulong`, `:size` | integer | `:long` is 32 bits on Windows and 64 bits elsewhere |
| `:float`, `:double` | `single-float`, `double-float` | no automatic conversion |
| `:boolean` | `NIL` or anything else | C `int` |
| `:pointer` | pointer object, external memory | NULL is `(null-pointer)` |
| `:string` | string | arguments only. A NUL-terminated UTF-8 copy is passed and freed after the call |
| `:wide-string` | string | arguments only. NUL-terminated UTF-16 (for the Windows API) |
| `:void` | none | return value only |

- A string containing NUL is an error.
- A string returned by C is received as `:pointer` and copied with `(foreign-string pointer &key length encoding)`. It is not converted automatically, because who frees the C memory differs per function.
- Not supported: structures passed by value, functions with variable arguments, `long double` and vector types. They are errors at definition time.

### 3.2 How calls are made

Arguments are converted to a sequence of 64-bit values, placed in integer registers, floating-point registers and the stack, and the function is called through a fixed function type. Up to 16 arguments are supported. A type with the needed amount of stack area (0, 4 or 16 slots) is chosen.

| Target | Registers | Stack |
|---|---|---|
| Linux x86-64 (SysV) | 6 integers and 8 floats, assigned independently (only `pow` with two `double`s was checked) | 8 bytes each |
| Linux AArch64 (AAPCS64) | 8 integers and 8 floats, assigned independently | 8 bytes each |
| macOS AArch64 | Same as above | Positions follow the size and alignment of the type; the whole area is aligned to 16 bytes |
| Windows x86-64 | The first 4 are decided by position. The 16 combinations of integers and floats are generated at compile time | 8 bytes each |

- Integer arguments are extended to 64 bits according to their signedness before they are placed (on macOS the caller must extend to 32 bits, which this satisfies).
- A `:float` is not converted to `double`; its 32 bits are placed in the lower part of the register.
- There are four kinds of return value: integer, `double`, `float` and none. For integers only the width of the type is taken and then extended (the upper bits are not trusted).
- If a test finds a combination that a fixed function type cannot pass correctly, that ABI alone is switched to a small assembly entry.
- `errno` (`GetLastError` on Windows) is saved right after the call and read with `(last-foreign-error)`.
- The VM and native code go through the same function. Calling directly from native code is considered in Phase 43.

### 3.3 Callbacks

```lisp
(define-foreign-callback compare-ints :int ((a :pointer) (b :pointer))
  (- (mem-ref a :int) (mem-ref b :int)))

(callback-pointer 'compare-ints) ; the pointer passed to C
```

**Entry points**
- No executable memory is created. One of 64 registration slots prepared at compile time is assigned; running out is an error.
- The entry is a small piece of assembly per ABI that saves all argument registers and passes them to common code. The common code takes the arguments from the saved area and the stack according to the registered types, and puts the return value in the register for its type.
- Up to 8 arguments.

**Boundary and exits**
- Every call to a C function pushes an "FFI boundary" on the control stack. Each boundary has its own failure record, so nested calls do not mix.
- An exit from the body to outside the boundary (`return-from`, `go`, `throw`, a restart, an unhandled error) is detected before any record of an exit in progress is changed (at the start of `Thread.startTransfer`). `unwind-protect` cleanups inside the boundary run. On reaching the boundary the failure is recorded and a zero of the right type is returned to C. A `control-error` is signaled after the C function returns.
- `exit` runs the cleanups inside the boundary and continues exiting after the C function returns. `:abort t` ends at once.

**Calls that are accepted**
- Only calls made while a C function is being called, from the same thread and on the same stack, are accepted. The boundary is registered in TLS, and the entry looks at TLS before the heap or the registration slots.
- For a call from another thread, a call while no C function is being called, or a call on a switched stack (decided by the stack range), Zilisp writes an explanation to standard error and stops without touching the Lisp heap.
- Saved multiple values, the callback function and arguments being converted are included in the GC roots.

### 3.4 Passing Lisp objects to C

- Addresses are not passed. `(make-handle obj)` returns a pair of table index and generation number as a 64-bit integer. `(handle-value h)` gets the object and `(free-handle h)` releases it. Using a released handle is an error.
- In the current handle table (`src/runtime/roots.zig`) the generation number wraps after a slot is used 2³¹ times, and an old handle becomes valid again. It is changed so that a slot whose generation reaches the limit is never used again. The external memory table follows the same rule.
- `with-borrowed-buffer` of detailed design §3.6 (lending the contents of an array without copying) is made in Phase 42, which introduces the specialized arrays it applies to. Until then, copy to external memory.

## 4. External memory

Only raw data such as numbers is placed outside the GC heap. Lisp objects cannot be stored there.

### 4.1 Operations

```lisp
(with-foreign-memory (buf :uint8 65536)
  (setf (mem-ref buf :uint16 #x100) 42)
  (mem-ref buf :uint16 #x100))
```

| Operation | Content |
|---|---|
| `(alloc-memory type count &key (initial-element 0))` | Allocate. Overflow in the size computation and allocation failure are errors |
| `(free-memory m)` | Free. A double free is an error |
| `(with-foreign-memory (var type count) body…)` | Always frees when the scope is left |
| `(mem-ref m type &optional (byte-offset 0))`, `(setf mem-ref)` | Read and write. Unaligned offsets are allowed |
| `(memory-view m byte-offset byte-count)` | A view of a part. A view of a view must be within the first view. Freeing the owner makes the view unusable too. Freeing a view is an error |
| `(copy-memory to from byte-count)`, `(fill-memory m value)` | Copy (overlap allowed; both ranges are checked) and fill |
| `(memory-size m)`, `(memory-pointer m &optional (byte-offset 0))` | Number of bytes; the pointer to pass to C |
| `(with-lent-memory (m) body…)`, `(lend-memory m)`, `(return-memory m)` | Mark memory as lent when C keeps the pointer after the call |
| `(foreign-memory-statistics)` | Current amount, maximum amount, number not freed |

### 4.2 Checks and the extent of the guarantee

- An external memory object holds a table index, a generation number and a range. Every access checks the generation and the range; a violation signals `foreign-memory-error` (a subtype of `error`). The range is checked before computing an address, in the form "offset <= size" and "length <= size - offset", so that it does not overflow.
- The pointer returned by `memory-pointer` keeps the owner's index, generation and range. Use after free and out-of-range access are checked in `mem-ref` and `foreign-string` in the same way.
- External memory passed to a C function is counted as in use during the call and cannot be freed (freeing it inside a callback is an error too). Lent memory and memory used by sound or screen output (Phase 45) are counted in the same way.
- **Not guaranteed**: a pointer returned by C has an unknown range, so only NULL is checked. Out-of-range access on the C side, and pointers that C keeps without the lent mark, cannot be checked.
- External memory that was not freed is not freed by the GC, because C may still be using it. The statistics show the count.
- The speed of `mem-ref` is improved when type declarations take effect in Phases 41 and 42.

## 5. OS functions

Differences between the OSes are kept in `src/platform/`. The functions are in the `zilisp` package.

| Group | Functions |
|---|---|
| Environment | `getenv`, `(setf getenv)`, `command-line-arguments`, `current-directory`, `(setf current-directory)` |
| Child processes | `run-program` (arguments as a list, no shell; passing standard input and output, exit code, time limit) |
| Standard functions | `machine-type`, `machine-version`, `machine-instance`, `software-type`, `software-version`, `lisp-implementation-type`, `lisp-implementation-version`, `short-site-name`, `long-site-name`, `user-homedir-pathname` |
| Sockets | TCP connect and listen, character and byte streams. Used by stage 4 of the debugger (`debugger-requirements.md` §5) and Phase 32 |

## 6. Loading

### 6.1 Standard features

- `*features*` becomes a variable. The reader reads its current value every time it decides a feature expression and compares symbols by identity (`(pushnew :x *features*)` takes effect from the next form; symbols other than keywords can be used). In native compilation, only values changed under `:compile-toplevel` of `eval-when` affect reading of the same file.
- `*load-pathname*` and `*load-truename*` are bound. `:verbose` and `:print` of `load`, and `*load-verbose*` and `*load-print*`, are supported.
- `provide`, `require` and `*modules*`. When the name is not yet in `*modules*`, `require` loads only the files of the second argument in order if it is given, and otherwise looks for an `asdf` system. Not finding any is an error.
- `compile-file` is outside the scope of this document.

### 6.2 Minimal `asdf`

It is implemented independently, without copying code.

- `defsystem`: `:components` (`:file`, `:module`, `:static-file`), `:depends-on`, `:serial`, `:pathname`, `test-op` of `:in-order-to` and `:perform`, `:version`, `:description`, `:author` and `:license`. Any other option is an error, so that nothing is silently ignored with a different result.
- `load-system`, `compile-system` (same behavior as `load-system`), `test-system`, `find-system`, `component-version`, `system-source-directory` and `system-relative-pathname`. The `system-version` that appears in the curriculum is compared with the ASDF documentation in stage 6 before deciding.
- Search for `.asd`: the directories of `*central-registry*`, then the current directory.
- Circular dependencies are an error. A loaded file is loaded again when its modification time has changed or when a file it depends on was loaded again (so that changes to macros take effect). `test-op` runs every time it is requested.
- `:asdf` is not put in `*features*`, so that programs do not assume the real ASDF. `asdf` counts as provided from startup, so `(require :asdf)` succeeds.

## 7. Implementation stages

| Stage | Content | What is checked |
|---|---|---|
| 1 | Change the Linux distributions (x86-64 and AArch64) to dynamic linking with glibc. The target and libc settings are kept the same in the main build (`build.zig`), the executables made by `native-test` (`tools/native_test/main.zig`), `scripts/build-release.ps1`, `build-installer.ps1`, `test-linux.ps1` and `release.yml` | The three test suites succeed on Linux, including GC stress. The glibc version required by the executables is 2.28 or lower (`dlopen` is in `libdl` before 2.34) |
| 2 | Loading libraries and calling C functions | With a C test library on the three OSes: 16 integers, 16 floats, mixtures, `float`, small negative integers as arguments and return values, no return value |
| 3 | External memory | Use after free (also through pointers), double free, out of range, overflow, views, freeing while in use, the generation limit |
| 4 | Callbacks and handles | Re-entry and nesting, exits from cleanups, other threads, float arguments and return values, GC stress |
| 5 | OS functions (except sockets) | The same tests on the three OSes |
| 6 | Standard loading features and the minimal `asdf` | The `asdf` examples of the curriculum |
| 7 | TCP sockets | Connections within one process |
| 8 | Acceptance | One program that uses the FFI, external memory, OS functions and `asdf` runs on the three OSes |

Stage 3 follows stage 2, and stage 4 follows stage 3. Stages 5 and 6 can proceed independently of stages 1 to 4.
