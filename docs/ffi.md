# Design of the Zilisp FFI, external memory, OS functions and loading (Phase 31)

[日本語](ffi.ja.md)

| Item | Content |
|---|---|
| Version | 1.1 (2026-12-31; applies the 12 points of the Codex review of 1.0) |
| tque | #324 |
| Parent documents | Basic design v0.4 §5.4, §10.2, §11; detailed design §3.6, §3.8, §6.1 |
| Acceptance | The same Lisp program runs on Windows x86-64, Linux x86-64 and macOS AArch64. Use after free, double free and out-of-range access of external memory become conditions (the extent of the guarantee is in §4.2) |

Sections 3.1 and 3.2 reflect the stage 2 implementation. Section 3.3 onward describes later stages.

## 1. Decisions (approved by Lemon on 2026-12-31)

| No. | Decision | Reason |
|---|---|---|
| F1 | The Linux distribution changes from static linking with musl to dynamic linking with glibc (2.28 or later). A static musl build can still be made from source; using the FFI there signals `zilisp:unimplemented` | A static executable cannot use the shared libraries of the OS (§2). The window and sound of Phase 45 need them too |
| F2 | Calls to C functions are implemented in Zilisp itself, without libffi | No new external dependency. Types are limited to integers, pointers and floats |
| F3 | Loading is limited to standard features such as `require` and `provide`, and a minimal `asdf`. The real ASDF is not run. `ql:quickload` comes in Phase 32 or later | The amount of work can be foreseen |

Because of F1, the distribution does not run on Linux systems with a glibc older than 2.28 or without glibc (such as Alpine).

## 2. Basis for F1 (measured on 2026-12-31 on Ubuntu under WSL, glibc 2.43)

- Loading shared libraries: the static build does not find `libm.so.6` by name, and cannot get `pow` even when the library is opened by its absolute path. In the dynamic build `pow(2, 10)` returns 1024, and `libX11.so.6` can be opened too.
- Zilisp itself was built both ways and compared. The range where printing nested lists reaches its limit is the same (50,000 levels succeed, 100,000 end in a `storage-condition`). The dynamic build requires glibc 2.28.
- Speed was measured again on a real Linux machine after the implementation (2027-01-02, ReleaseFast, glibc 2.43). The dynamic build is 2 to 13% slower in 8 of 9 programs. Startup time is the same. This is accepted as a consequence of F1. A C function call takes about 200 to 2,000 ns and a `mem-ref` about 80 to 190 ns, which we attribute to interpreting the types on every call. This is improved in Phases 41 to 43. The tables and the conditions are in §13.2 of the detailed design.

## 3. Calling C functions

The example assumes `(use-package :zilisp-ffi)`.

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
- Omitting `:library` signals `program-error` at definition time. Libraries are keyed by symbol. Redefinition replaces the function cache, so existing functions resolve their addresses again on the next call. The old library stays open.
- Windows converts paths with a directory component to absolute paths and also searches that directory for dependencies. Linux builds without libc signal `zilisp:unimplemented` when opening a library.

### 3.1 Types

| Type | Lisp value | Notes |
|---|---|---|
| `:int8` to `:int64`, `:uint8` to `:uint64` | integer | out of range is a type-error |
| `:int`, `:uint`, `:long`, `:ulong`, `:size` | integer | `:long` is 32 bits on Windows and 64 bits elsewhere |
| `:float`, `:double` | `single-float`, `double-float` | no automatic conversion |
| `:boolean` | `NIL` or anything else | C `int` |
| `:pointer` | `foreign-pointer` (external memory in stage 3) | NULL is `(null-pointer)` |
| `:string` | string | arguments only. A NUL-terminated UTF-8 copy is passed and freed after the call |
| `:wide-string` | string | arguments only. NUL-terminated UTF-16 (for the Windows API) |
| `:void` | zero values | return value only |

- A string containing NUL is an error.
- A string returned by C is received as `:pointer` and copied with `(foreign-string pointer &key length encoding)`. It is not converted automatically, because who frees the C memory differs per function.
- `:encoding` accepts `:utf-8` (default) or `:utf-16`. Copying stops before NUL unless `:length` specifies an exact number of code units (bytes for UTF-8, 16-bit units for UTF-16). NULL and invalid encodings signal errors. The caller must ensure the range is readable.
- Pointers print as in `#<FOREIGN-POINTER #x0>`. Both `eql` and `equal` compare object identity. Use `pointer-address` for the integer address and `null-pointer-p` to test for NULL.
- A wrong argument count signals `program-error`. Wrong types and out-of-range integers signal `type-error`. Definitions with more than 16 arguments are rejected.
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
- Redefining a name updates the function called through pointers already held by C. Keep the signature consistent with the C declaration.
- Up to 8 arguments. Neither arguments nor results may use `:string` or `:wide-string`. Accept strings as `:pointer` and copy them with `foreign-string`.

**Boundary and exits**
- Every call to a C function pushes an "FFI boundary" on the control stack. Each boundary has its own failure record, so nested calls do not mix.
- An exit from the body to outside the boundary (`return-from`, `go`, `throw`, a restart, an unhandled error) is detected before any record of an exit in progress is changed (at the start of `Thread.startTransfer`). `unwind-protect` cleanups inside the boundary run. On reaching the boundary the failure is recorded and a zero of the right type is returned to C. A `control-error` is signaled after the C function returns.
- Once a failure or exit is recorded, subsequent callbacks within the same C call return zero without running the body.
- `exit` runs the cleanups inside the boundary and continues exiting after the C function returns. `:abort t` ends at once.

**Calls that are accepted**
- Only calls made while a C function is being called, from the same thread and on the same stack, are accepted. The boundary is registered in TLS, and the entry looks at TLS before the heap or the registration slots.
- For a call from another thread, a call while no C function is being called, or a call on a switched stack (decided by the stack range), Zilisp writes an explanation to standard error and stops without touching the Lisp heap.
- Saved multiple values, the callback function and arguments being converted are included in the GC roots.

### 3.4 Passing Lisp objects to C

- Addresses are not passed. `(make-handle obj)` returns a pair of table index and generation number as a 64-bit integer. `(handle-value h)` gets the object and `(free-handle h)` releases it. Using a released handle is an error.
- The GC retains the object until `free-handle`, which returns NIL. Invalid or released handles signal `simple-error`.
- On Linux without libc, callback and handle operations signal `zilisp:unimplemented`.
- Both the handle and external memory tables retire a slot on release when its generation reaches the maximum unsigned 32-bit value.
- `with-borrowed-buffer` of detailed design §3.6 (lending the contents of an array without copying) is made in Phase 42, which introduces the specialized arrays it applies to. Until then, copy to external memory.

## 4. External memory

Only raw data such as numbers is placed outside the GC heap. Lisp objects cannot be stored there. Owners and views have the built-in class `zilisp-ffi:foreign-memory`. Pointers have the built-in class `zilisp-ffi:foreign-pointer`.

### 4.1 Operations

```lisp
(with-foreign-memory (buf :uint8 65536)
  (setf (mem-ref buf :uint16 #x100) 42)
  (mem-ref buf :uint16 #x100))
```

| Operation | Content |
|---|---|
| `(alloc-memory type count &key initial-element)` | Repeat the initial value. Omission clears all bits. A zero count gives an empty region. A negative count, overflow or allocation failure signals `foreign-memory-error` |
| `(free-memory m)` | Free. A double free is an error |
| `(with-foreign-memory (var type count &key initial-element) body…)` | Always frees when the scope is left |
| `(mem-ref m type &optional (byte-offset 0))`, `(setf mem-ref)` | Read and write. Unaligned offsets are allowed |
| `(memory-view m byte-offset byte-count)` | A view of a part. A view of a view must be within the first view. Freeing the owner makes the view unusable too. Freeing a view is an error |
| `(copy-memory to from byte-count)`, `(fill-memory m value)` | Copy after checking both ranges (overlap allowed). Fill with a byte from 0 to 255 |
| `(memory-size m)`, `(memory-pointer m &optional (byte-offset 0))` | Number of bytes; the pointer to pass to C |
| `(with-lent-memory (m) body…)`, `(lend-memory m)`, `(return-memory m)` | Mark memory as lent when C keeps the pointer after the call |
| `(foreign-memory-statistics)` | Return three values in order, current bytes, peak bytes and live allocation count |

### 4.2 Checks and the extent of the guarantee

- Use the fixed-width types in §3.1. Writes and explicit initial values follow the C argument conversion rules. `:string`, `:wide-string` and `:void` are invalid.
- Owners and views can be passed directly as C `:pointer` arguments. Empty ranges and one-past-the-end pointers are rejected. If a range has no terminator, `foreign-string` requires a length.

- An external memory object holds a table index, a generation number and a range. Every access checks the generation and the range; a violation signals `foreign-memory-error` (a subtype of `error`). The range is checked before computing an address, in the form "offset <= size" and "length <= size - offset", so that it does not overflow.
- The pointer returned by `memory-pointer` keeps the owner's index, generation and range. Use after free and out-of-range access are checked in `mem-ref` and `foreign-string` in the same way.
- External memory passed to a C function is counted as in use during the call and cannot be freed (freeing it inside a callback is an error too). Lent memory and memory used by sound or screen output (Phase 45) are counted in the same way.
- **Not guaranteed**: a pointer returned by C has an unknown range, so only NULL is checked. Out-of-range access on the C side, and pointers that C keeps without the lent mark, cannot be checked.
- Storing a `:pointer` writes only its address. Reading it back gives a raw pointer with the same limitations as a pointer returned by C.
- GC leaves allocations intact because C may still use them. Shutdown frees all remaining allocations and the table.
- The speed of `mem-ref` is improved when type declarations take effect in Phases 41 and 42.

## 5. OS functions

OS-specific code lives in `src/platform/`. Standard functions belong to CL. ZILISP exports the environment and process functions and condition. CL-USER imports only `exit` and `quit`. Use qualified names such as `zilisp:getenv` or import them explicitly.

| Group | Functions |
|---|---|
| Environment | `getenv`, `(setf getenv)`, `command-line-arguments`, `current-directory`, `(setf current-directory)` |
| Child processes | `run-program` (arguments as a list, no shell; passing standard input and output, exit code, time limit) |
| Standard functions | `machine-type`, `machine-version`, `machine-instance`, `software-type`, `software-version`, `lisp-implementation-type`, `lisp-implementation-version`, `short-site-name`, `long-site-name`, `user-homedir-pathname` |
| Sockets | TCP connect and listen, character and byte streams. Used by stage 4 of the debugger (`debugger-requirements.md` §5) and Phase 32 |

- `getenv` returns NIL for a missing variable. Setting NIL deletes it. Empty names and names containing `=` or NUL are errors. Windows uses UTF-16 and case-insensitive names. Empty values remain empty in Windows and its child processes, but the Windows CRT treats them as deletions.
- `command-line-arguments` lists the strings after `FILE` or `--script FILE`. Native executables strip the executable name, leading `--gc-stress` options and an optional `--` separator. Other invocation modes return NIL.
- `current-directory` returns the OS working directory as a pathname. Setting it updates the OS and the current binding of `*default-pathname-defaults*`. Changing that binding alone leaves the OS directory intact. Home uses an absolute USERPROFILE on Windows or HOME elsewhere. Machine version and site names return NIL.
- `(run-program program arguments &key input output error directory environment timeout)` launches directly. Relative executable paths become absolute using the parent's working directory. `argv[0]` retains the original string. On Windows, bare names are searched in absolute directories on the child's PATH in order. Only an absent PATH triggers a search of the system directory alone. Windows rejects .bat and .cmd even with trailing spaces or periods and appends .exe to other names unless they end in .exe or .com. `:directory` sets the child's working directory. For `:environment`, `(("name" . "value") ...)` adds or overrides inherited entries. Prepend `:replace` to replace the entire environment.
- NIL (default) supplies empty input or discards output. Use `:inherit` to inherit a stream, a string for input, `:string` to capture either output, or `:error :output` to merge stderr into stdout. Strings use UTF-8. Invalid captured bytes signal an error. The three values are exit code (negative signal number on signal death), stdout and stderr, with NIL for uncaptured streams. `:timeout` takes nonnegative real seconds or NIL for no limit. On expiry, the runtime terminates and reaps the child and signals `zilisp:program-timeout`. Only the direct child is terminated; processes started by that child keep running.
- `(tcp-listen port &key (host "127.0.0.1") (backlog 16) reuse-address)` returns a listener. Port 0 lets the OS choose. `(tcp-local-port x)` returns the local port of a listener or connection. `(tcp-peer-address x)` returns the peer's numeric IP address as a string. Hosts may be `localhost` (127.0.0.1) or numeric IPv4 or IPv6 addresses. Use `close` for listeners too.
- `(tcp-connect host port &key timeout)` and `(tcp-accept listener &key timeout)` return bidirectional streams. The timeout is a nonnegative real number of seconds (NIL means no limit). `socket-error` derives from `error` and has subclasses `connection-refused-error` and `timeout-error`. All these functions and conditions are exported by ZILISP.
- The element type is T. UTF-8 characters and bytes share one input position. Sequence operations use characters for strings and bytes for integer vectors. Output is sent at 64 KiB, on `force-output`, `finish-output` or normal `close`. Waiting for input does not flush output. Closing with `:abort t`, garbage collection and runtime shutdown discard buffered output. Invalid UTF-8 character input signals `stream-error`.
- `(zilisp:tcp-shutdown-output stream)` flushes pending output and shuts down only the sending side. It returns T even on repeated calls and leaves input available. It signals `socket-error` unless the argument is an open TCP connection.
- A stream can send replies after receiving EOF. Even if the peer closed the connection entirely, writes may succeed until the OS reports a send failure. A failed send, all subsequent writes and writes after local output shutdown signal `stream-error`. After a reported send failure, `close` still closes the stream without repeating the error.

## 6. Loading

### 6.1 Standard features

- The reader reads feature expressions in the `KEYWORD` package and compares symbols by identity against the current `*features*`. This supports `#+cl-user::foo`. A non-list signals an error at the point of use. For native compilation, put changes that affect reading the same file in `eval-when` with `:compile-toplevel`.
- `load` binds `*load-pathname*` to the name merged with `*default-pathname-defaults*` and `*load-truename*` to the resolved absolute path. It reads streams from their current position. Both bindings are `nil` for unnamed streams such as standard input and string streams. Nested loads and errors restore the previous bindings. The defaults for `:verbose` and `:print` are `*load-verbose*` and `*load-print*`, both initially `nil`.
- `provide` and `require` convert names to strings and check `*modules*` with `string=`. For an absent module, `require` loads only the specified files in order and leaves registration to `provide` in those files. With no second argument, it loads and registers the corresponding ASDF system or signals an error if none exists.
- `compile-file` is outside the scope of this document.

### 6.2 Minimal `asdf`

This independent Lisp implementation follows the [ASDF manual](https://asdf.common-lisp.dev/asdf.html). The implementation loads on first use. `(require :asdf)` succeeds from startup and `*features*` omits `:asdf`.

- `defsystem` accepts `:components` (`:file`, `:module`, `:static-file`), `:depends-on`, `:serial`, `:pathname`, `test-op` in `:in-order-to` and `:perform`, `:version`, `:description`, `:author` and `:license`. Only system definitions accept `:licence` as an alias for `:license` and ignore the values of `:homepage`, `:bug-tracker`, `:source-control`, `:mailto`, `:maintainer`, `:long-name` and `:long-description`. Other options and dependency cycles signal errors. String names retain their case and symbol names become lowercase. A `:file` gets the default extension `.lisp` even for a pathname object without an extension.
- `find-system` searches `*central-registry*` then the current directory. A second argument of `nil` makes a failed lookup return `nil`. The search for `x/tests` also uses `x.asd`. `load-asd` reads definitions in `ASDF-USER`. A lookup reloads them if the modification time has changed.
- `load-system` and `compile-system` both reload sources when their modification time (in seconds) changes or a dependency has been reloaded. `test-system` runs `test-op` on every request. UIOP provides only `symbol-call`.
- The query functions are `component-name`, `component-version`, `system-source-directory` and `system-relative-pathname`. The manual does not document the curriculum's `system-version` as a public function, so it is omitted.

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
