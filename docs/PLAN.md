# `hemod` Development Plan

**Project:** `hemod` (Per-Ebuild Ephemeral C++ Header Caching Daemon & Compiler Shim)  
**Target Platform:** Gentoo Linux (Portage `src_compile` lifecycle)  
**Workflow:** Prototype & Formally Verify in **Blood** -> Port Verified Core to **Rust**

---

## 1. Objective & Design Philosophy

`hemod` accelerates source-based C++ builds on Gentoo without sacrificing runtime optimization quality (`-O2`/`-O3` parity with upstream Clang/LLVM). Instead of a long-lived global compiler server—which suffers from cross-package macro pollution, unbounded RAM growth, and `LD_PRELOAD` sandbox conflicts—`hemod` is scoped strictly to a single ebuild's `src_compile` phase.

### Core Architectural Principles
* **Per-Ebuild Isolation:** Spawned on `pre_src_compile` with its Unix domain socket inside `${T}/hemod.sock` and terminated on `post_src_compile`, reclaiming 100% of `/dev/shm` RAM immediately after each package finishes.
* **Zero-Loss Compilation:** Delegates actual C++ parsing and code generation to Clang/LLVM via dynamically generated Precompiled Headers (`.pch`) or Clang Header Modules, preserving exact `-O2` output quality.
* **Fail-Safe Passthrough:** Any invocation that cannot be safely cached (plain C, assembly, dependency generation `-M`/`-MM`, or disk-full errors) falls back immediately to `execve` on `/usr/bin/clang++` or `/usr/bin/gcc`.
* **Verified-First Engineering:** Use Blood's refinement types, `verify.spec` model checker, and `SimDisk` fault injection to prove concurrency and cache-eviction invariants before translating the core daemon to Rust.

---

## 2. Repository & Binary Layout

```text
hemod/
├── bin/
│   ├── hemocc              # C compiler shim (immediate execve passthrough to gcc/clang)
│   └── hemocc++            # C++ compiler shim (queries ${T}/hemod.sock)
├── shim-c/                 # Milestone 1: Zero-overhead C shim (~200 LOC)
│   ├── Makefile
│   └── src/
│       └── main.c
├── blood-spec/             # Milestone 2 & 3: Blood prototype & formal verification
│   ├── blood.toml
│   └── src/
│       ├── protocol.blood  # Zero-copy argv parser (view str + std.simd.u8x32)
│       ├── state.blood     # verify.spec concurrent deduplication state machine
│       └── cache.blood     # Refinement types & SimDisk-tested /dev/shm store
├── rust-daemon/            # Milestone 4: Production Rust port of hemod
│   ├── Cargo.toml
│   └── src/
│       ├── main.rs
│       ├── protocol.rs
│       ├── state.rs
│       └── cache.rs
└── portage/
    ├── bashrc              # pre_src_compile / post_src_compile daemon lifecycle
    └── env/
        └── hemod.conf      # Selective package.env rules for heavy C++ ebuilds
```

---

## 3. Portage Integration Strategy

### Lifecycle Hooks (`/etc/portage/bashrc`)
1. **`pre_src_compile`:** Creates an ephemeral cache directory under `/dev/shm/hemod-${PORTAGE_BUILDDIR_HASH}` and starts `hemod --socket "${T}/hemod.sock" --cache-dir ...` in the background, waiting until the socket accepts connections.
2. **`post_src_compile` (and `die` trap):** Sends `SIGTERM` to the PID recorded in `${T}/hemod.pid`, waits for clean exit, and deletes the `/dev/shm` cache directory.

### Selective Activation (`/etc/portage/package.env`)
Enable `hemod` only on C++-heavy packages where header parsing dominates build time, leaving `sys-libs/glibc`, `sys-kernel/*`, and pure C packages untouched:
* `dev-qt/*`
* `kde-frameworks/*`
* `kde-plasma/*`
* `sys-devel/llvm`
* `media-libs/mesa`
* `app-office/libreoffice`

---

## 4. Development Roadmap

### Milestone 1: Language-Agnostic Boundary & Passthrough Shim
**Goal:** Intercept `CXX` inside Portage's `libsandbox.so` environment with zero build regressions.

* **Tasks:**
  1. Write `shim-c/src/main.c` (`hemocc` and `hemocc++`) to inspect `argv` and connect to `${T}/hemod.sock`.
  2. Implement immediate `execve` passthrough when `${T}/hemod.sock` is absent, when compiling non-C++ inputs (`.c`, `.S`, `.s`), or when preprocessor-only/depfile flags (`-E`, `-M`, `-MM`) are passed without compilation.
  3. Configure `portage/bashrc` and `portage/env/hemod.conf` to override `CXX="hemocc++"` for targeted C++ packages.
  4. Validate against a clean build of `dev-util/cmake` or `media-libs/mesa` to verify `libsandbox.so` compatibility.
* **Exit Criteria:** Full `emerge` completes cleanly with `hemocc++` active in passthrough mode and <1ms overhead per compiler invocation.

---

### Milestone 2: Formal Specification & Verification in Blood
**Goal:** Model and prove the concurrent header-deduplication and cache-eviction state machine before wiring up real `.pch` builds.

* **Tasks:**
  1. **Strict Cache-Key Refinement Types (`cache.blood`):** Encode compiler flags, C++ language standards (`c++17`, `c++20`, `c++23`), `-D` macro defines, and `-I` include paths into validated types so conflicting preprocessor environments never share a cache key.
  2. **Deduplication State Machine (`state.blood`):** Model the states for any requested header (`Missing` -> `Building(owner_worker)` -> `Ready(pch_path)` | `Failed`). When `ninja -j16` requests `<vector>` across 16 workers simultaneously, 1 worker builds the `.pch` while 15 wait and reuse it.
  3. **Model Checking (`verify.spec`):** Run Blood's state-space explorer across interleaved worker requests, cancellations, and build failures to prove:
     * No worker ever reads a partially written `.pch` file.
     * No deadlock occurs if the `owner_worker` crashes or aborts.
  4. **Fault-Injection Testing (`SimDisk` + `SimFs`):** Implement storage operations behind `needs { std.sys.Fs, std.sys.Clock }` and inject `eio_at` / out-of-space faults via `std.sim.Disk.faults`. Verify that `/dev/shm` exhaustion triggers graceful eviction or uncached fallback without failing the build.
* **Exit Criteria:** All `verify.spec` proofs and `SimDisk` fault-injection tests pass in `blood test`.

---

### Milestone 3: Dynamic `.pch` Generation & Benchmarking
**Goal:** Connect the verified Blood daemon to real `clang++` workers and measure end-to-end speedup on Gentoo.

* **Tasks:**
  1. **SIMD Header Scanner (`protocol.blood`):** Use `std.simd.u8x32` and zero-copy `view str` slices to scan top-level `#include` directives and flag lists from incoming `.cpp` compile commands.
  2. **Frequency & Cost Heuristic:** Track `#include` frequency per ebuild; promote headers referenced multiple times (or heavy umbrella/STL headers) to `/dev/shm` `.pch` compilation via `clang++ -x c++-header`.
  3. **Flag Injection:** Return `-include-pch /dev/shm/.../header.pch` to `hemocc++` once the artifact reaches `Ready`.
  4. **Benchmarking & Binary Verification:** Compare clean `emerge` wall-clock times and verify identical object output on `media-libs/mesa` and `kde-frameworks/*`.
* **Exit Criteria:** Measurable 1.5x–3x wall-clock speedup on C++ `src_compile` phases with zero miscompilations.

---

### Milestone 4: Production Rust Port (`rust-daemon`)
**Goal:** Translate the Blood-verified state machine and protocol into a maintainable Rust binary for daily Gentoo usage.

* **Tasks:**
  1. Scaffold `rust-daemon` using `tokio` (Unix domain sockets) and `blake3` (fast cache-key hashing).
  2. Port the verified state transitions (`Missing` / `Building` / `Ready` / `Failed`) and `/dev/shm` LRU eviction rules directly from `blood-spec/src/`.
  3. Swap the daemon binary invoked by `portage/bashrc` from the Blood executable to `rust-daemon/target/release/hemod` while keeping `shim-c` and the socket wire protocol unchanged.
* **Exit Criteria:** Drop-in replacement passes full `emerge` stress tests across multi-package KDE/LLVM updates.

---

## 5. Wire Protocol & Safety Guardrails

### Minimal Unix Socket Protocol (`${T}/hemod.sock`)
* **Request (`hemocc++` -> `hemod`):**
  * Working directory (`cwd`)
  * Source file path (`.cpp`/`.cc`/`.cxx`)
  * Filtered compiler flags (`-std=`, `-D*`, `-I*`, `-isystem*`, `-O*`, `-march=*`)
* **Response (`hemod` -> `hemocc++`):**
  * `PASSTHROUGH`: Execute `/usr/bin/clang++` unmodified.
  * `USE_PCH <path>`: Inject `-include-pch <path>` before `execve` on `/usr/bin/clang++`.

### Operational Guardrails
* **Memory Cap:** Enforce a hard byte ceiling on `/dev/shm/hemod-*` (e.g., 25% of total system RAM) with immediate LRU eviction so large builds never trigger OOM kills.
* **No Cross-Ebuild Persistence:** Never reuse `.pch` files across different ebuilds; each `src_compile` starts with a clean `/dev/shm` namespace to eliminate stale-header bugs.
