# `hemod` Development Plan

**Project:** `hemod` (per-ebuild precompiled C++ headers for Gentoo: an upfront planner and a stateless compiler wrapper)  
**Target Platform:** Gentoo Linux (Portage `src_compile` lifecycle)  
**Workflow:** Prototype the planner in **Blood** -> measure real packages -> port to **Rust** if needed  
**Status:** Milestone 0 is done (2026-12-29). **Go** for Milestone 1, which has not started.

---

## 1. Objective & Design Philosophy

`hemod` speeds up source-based C++ builds on Gentoo without changing the programs they produce. Before a package compiles, it works out which headers the package's files share, compiles those once into a precompiled header (PCH) in RAM, and lets every matching compile load it.

### Core Principles
* **Plan once, up front:** CMake and Meson packages have a complete list of their compiles when `src_configure` ends. `hemod-plan` reads it once, before compiling starts.
* **Nothing running in the background:** no daemon, sockets or locks. The compiler wrapper only reads files that no longer change.
* **Per-ebuild isolation:** every build has its own directory in `/dev/shm`, deleted when the compile phase ends. PCHs are never shared between ebuilds.
* **Same output:** Clang still does all parsing and code generation. The output matches a normal build only if the safety rules in section 5 are followed, so each package is compared before it is enabled.
* **Fall back when unsure:** anything not in the index goes to the real compiler unchanged.

### Decision: No Daemon
The first version of this plan had a background daemon that counted includes as compiles arrived. It was dropped on 2026-12-29 ([#9](https://github.com/implicitF/hemod/issues/9)): with 32 jobs, many compiles start before a daemon has learned anything, and it would add sockets, lifecycle handling and eviction. Milestone 0 got its whole gain without one.

**Reconsider only if** the Milestone 3 benchmarks show:
* important C++ packages with no build graph up front, or
* so many flag groups that their PCHs don't fit in `/dev/shm`.

---

## 2. Repository & Binary Layout

```text
hemod/
├── bench/
│   └── m0/                 # Milestone 0: benchmark script and raw results
├── shim-c/                 # Milestone 1: hemocc and hemocc++, one small C program
│   ├── Makefile
│   └── src/
│       └── main.c
├── planner-blood/          # Milestone 2: hemod-plan prototype
│   ├── package.blood
│   └── src/
│       ├── graph.blood     # Reads the list of compiles, groups them by flags
│       ├── scan.blood      # Finds #include, #define and #undef lines in sources
│       ├── select.blood    # Picks the headers for each group
│       └── index.blood     # Builds the PCHs, writes the index
├── planner-rust/           # Milestone 4, only if needed
└── portage/
    ├── bashrc              # pre_src_compile / post_src_compile hooks and cleanup
    └── env/
        └── hemod.conf      # package.env settings for enabled packages
```

---

## 3. How It Works

`<ebuild-id>` below is a random name such as `hemod-Xy12Ab34`, made with `mktemp -d`. `/dev/shm` is open to all users, so a predictable name could be taken by someone else first.

### Step 1: Plan (`pre_src_compile`)
The hook in `/etc/portage/bashrc` removes directories left by builds that are gone, creates `/dev/shm/<ebuild-id>/`, exports its path as `HEMOD_DIR`, and runs `hemod-plan`, which:

1. **Lists the compiles** with `ninja -t compdb` in every build directory. This took about 6 ms for `kwidgetsaddons`, so no `build.ninja` parser is needed. `compile_commands.json` is the fallback; Gentoo's CMake setup doesn't write it by default.
2. **Groups them** by exact compiler flags and macros.
3. **Drops files that can't use a PCH** under the safety rules in section 5, such as generated files and files with `#define` or `#undef` before their first include.
4. **Picks the headers** for each large group: the system and framework headers that several of its files include.
5. **Builds one umbrella PCH per group**, in parallel if there are several.
6. **Writes the index**, `/dev/shm/<ebuild-id>/index`, last and in one step. It is read-only from then on. A group whose PCH failed to build isn't in it.

If any of this fails, there is no index and the package builds normally.

### Step 2: Compile (`src_compile`)
`hemocc++` hashes its flags and source path and looks them up in the index:
* **Miss, or no index:** `execve` the real compiler with its arguments unchanged.
* **Hit:** run the real compiler with `-include-pch <path>` added. If that fails, run it once more without the PCH, because a problem with a PCH is a hard error in Clang ([#4](https://github.com/implicitF/hemod/issues/4)).

`hemocc` always passes C compiles through.

### Step 3: Clean Up (`post_src_compile`)
The hook deletes `/dev/shm/<ebuild-id>/` and unsets `HEMOD_DIR`.

* **When a build dies,** `post_src_compile` doesn't run. The same cleanup is therefore registered at the top level of `bashrc`: `[[ ${EBUILD_PHASE} != depend ]] && register_die_hook hemod_cleanup`. Without the guard, every package fails.
* **When a build is killed,** neither may run. `/dev/shm` is the host's even under Portage's sandboxes, so the next build removes the leftovers in step 1.

### Portage Facts Behind This
Checked against Portage 3.0.83 ([#7](https://github.com/implicitF/hemod/issues/7)):
* The three compile hooks run in one shell process, so a variable exported in the first reaches the compiler.
* Portage's sandbox allows writes to `/dev/shm`. The Milestone 0 ebuild runs built the PCH there with the sandbox active.
* `CXX` from `package.env` applies to every phase, and CMake stores it at configure time. The wrapper must work as a normal compiler when there is no index.
* The real compiler's path has to be configured. `/usr/bin/clang++` doesn't exist on the test machine ([#8](https://github.com/implicitF/hemod/issues/8)).

### Which Packages
Enable `hemod` package by package through `/etc/portage/package.env`, after builds with and without it give the same stripped objects. Enabling it also switches a package from GCC to Clang.

**Gentoo turns PCH off on purpose** in its `cmake`, `ecm` and `meson` eclasses. The `meson` one cites "consistent bugginess" in GCC's PCH support. `hemod` uses Clang's, but this is still a choice against the distribution's default, and problems in packages built this way shouldn't be reported to Gentoo ([#14](https://github.com/implicitF/hemod/issues/14)).

Candidates, with only `kwidgetsaddons` measured so far:
* `kde-frameworks/*`, `kde-plasma/*` and `dev-qt/*`
* `net-libs/webkit-gtk`
* `llvm-core/llvm`, which probably spends more of its time optimizing and so gains less. It can have several build directories.

Not suitable, or unclear:
* `app-office/libreoffice` doesn't use Ninja, so it would pass through.
* `media-libs/mesa` is about three quarters C by source lines.
* `dev-qt/qtwebengine` uses GN for part of its build, so its list of compiles may be incomplete.

---

## 4. Development Roadmap

### Milestone 0: Is a PCH Worth It? (done 2026-12-29)
**Question:** does a hand-made PCH make a real package build faster, Clang against Clang, without changing the result?

**Answer:** yes for `kde-frameworks/kwidgetsaddons` 6.32.0. The compile takes about half the time, and the output is byte-identical.

Setup: Ryzen 9 9950X3D, 32 jobs, Clang 23.1.6, `-O2 -march=znver5`, ccache off, build directory in RAM. 92 C++ compiles, all with the same flags. 89 used the PCH and 3 generated files didn't. Medians of 3 runs:

| Build | PCH build | Compile | Total | Speedup |
|---|---|---|---|---|
| Ninja, no PCH | – | 11.05 s | 11.05 s | – |
| Ninja, PCH built first | 1.78 s | 4.64 s | 6.42 s | 1.72x (42% less time) |
| Ninja, PCH as a step in the build graph | included | included | 5.25 s | **2.10x (52% less time)** |
| `ebuild compile`, no PCH | – | – | 11.40 s | – |
| `ebuild compile`, PCH in the build graph | included | included | 5.56 s | **2.05x (51% less time)** |

* **Compile time alone** is 2.38x faster with the PCH ready (11.05 s to 4.64 s).
* **CPU time** falls from 284 s to 88 s.
* **Memory:** the PCH takes 43.8 MB in `/dev/shm`. Peak RAM use was lower with it (about 2.1 GB against 3.3 GB).
* **Output:** all 92 objects and the library were byte-identical in every run.
* **Where the time goes:** without a PCH, Clang spent about 93% of its time reading and checking code, and 7% optimizing (from an earlier traced run, not in the raw results). That's why this package gains so much, and why others may gain less.
* **Not measured:** GCC, which builds this package today. All figures compare Clang with Clang.

What it changed in this plan:
* The PCH holds an umbrella of common system headers, not a shared run of includes. No two files in this package start with the same include ([#1](https://github.com/implicitF/hemod/issues/1)).
* Generated files must not use the PCH. With it, one of them silently gained a function ([#2](https://github.com/implicitF/hemod/issues/2)).
* All of this gain came without a daemon, so the daemon was dropped ([#9](https://github.com/implicitF/hemod/issues/9)).

To repeat it: [`bench/m0/bench.py`](../bench/m0/bench.py). Raw results are next to it. The script got safety fixes after those results were recorded; one more round with the current version gave the same picture (1.72x and 2.16x with Ninja).

**Go for Milestone 1.** Even with the PCH finished before the compile starts, which is how the new design works, the gain is 1.72x, above the 1.5x target. Building it alongside the compile would bring that to 2.10x ([#13](https://github.com/implicitF/hemod/issues/13)). This is one package that suits the idea well, so Milestone 3 has to show it holds for others.

---

### Milestone 1: Stateless Wrapper in Passthrough Mode
**Goal:** put `hemocc++` in the place of `CXX` inside Portage's sandbox without changing any build.

* **Tasks:**
  1. Write `shim-c/src/main.c` as `hemocc` and `hemocc++`. With no index, it runs the real compiler with `execve` and unchanged arguments.
  2. Take the real compiler's path from configuration, for example `HEMOD_REAL_CXX`. Stop with a clear message during configure if it is missing, and keep ccache working ([#8](https://github.com/implicitF/hemod/issues/8)).
  3. Write `portage/bashrc` with the directory setup, the cleanup, the die hook and the removal of leftovers. It doesn't call a planner yet.
  4. Write `portage/env/hemod.conf`, which sets `CXX="hemocc++"` for chosen packages.
  5. Test with a clean build of `kde-frameworks/kwidgetsaddons` and of `dev-build/cmake`.
* **Exit Criteria:** both packages build with output identical to a build without the wrapper, each call costs less than 1 ms extra, and nothing stays in `/dev/shm` after a normal, failed or killed build once the next build has started.

---

### Milestone 2: `hemod-plan` in Blood 0.0.26
**Goal:** a planner that does automatically what Milestone 0 did by hand, and that can't break a build.

* **Tasks:**
  1. **Read and group (`graph.blood`):** read the `ninja -t compdb` output for every build directory, and group compiles by the full ordered argument list.
  2. **Scan (`scan.blood`):** find `#include`, `#define` and `#undef` lines with `std.simd.u8x32` and `view str`.
  3. **Select (`select.blood`):** pick each group's headers. Refinement types hold the limits: smallest group worth a PCH, number of groups, and total size in `/dev/shm`. Start with headers that at least 3 files include; in Milestone 0, limits of 3 files (50 headers) and 10 files (13 headers) performed almost the same.
  4. **Build and index (`index.blood`):** build each PCH with `clang++ <exact flags> -fpch-instantiate-templates -c -x c++-header`, then write the index.
  5. **Wrapper lookup:** add the index lookup, the PCH option and the retry to `hemocc++`.
  6. **Fault tests:** with the simulated disk, make writes fail and `/dev/shm` run out of space at every step, and check that the result is always a complete index or none.
  7. **Safety tests:** one test for each rule in section 5.
* **Exit Criteria:** all tests pass in `blood test`, and `kwidgetsaddons` builds at least 1.5x faster with no differences in stripped objects.

---

### Milestone 3: Many Packages
**Goal:** find out where `hemod` helps, where it doesn't, and whether it ever changes a program.

* **Tasks:**
  1. **Benchmarks on bare metal**, one build at a time, on the packages in [#10](https://github.com/implicitF/hemod/issues/10): many flag groups, heavy optimization, a small package, fewer jobs, and GCC without a PCH.
  2. **Compare stripped objects** with a build without a PCH for every package.
  3. **Sandbox and failure tests in a Gentoo VM:** full `/dev/shm`, killed builds, parallel builds, and `emerge` as root with `userpriv`.
  4. **Decide** whether to build the PCH alongside the compile ([#13](https://github.com/implicitF/hemod/issues/13)), and whether either reason to reconsider a daemon applies.
* **Exit Criteria:** a tested list of packages that build faster with no differences in stripped objects, and a list of packages to leave alone.

---

### Milestone 4: Rust Port, If Needed
**Goal:** a planner for daily use, if Milestone 3 shows the Blood version isn't good enough for it. Blood's README calls the language early pre-alpha.

* **Tasks:**
  1. Port `hemod-plan` to Rust with the same index format, so the wrapper doesn't change.
  2. Run both planners on every Milestone 3 package and compare their indexes.
* **Exit Criteria:** both planners give the same index, and full KDE and LLVM updates complete with the Rust one.

---

## 5. Safety

### PCH Safety Rules
Tested with Clang 23.1.6. Breaking rules 1 to 5 can change a program with no error message.
1. **Exact key.** Key on every argument in order, except `-c`, `-o`, `-MD`, `-MF`, `-MT`, `-MQ` and the source file. Clang silently accepts a `-D` present on one side only, different `-I` paths, and missing hardening macros such as `-D_GLIBCXX_ASSERTIONS` ([#3](https://github.com/implicitF/hemod/issues/3)).
2. **No macros before the first include.** Files with `#define` or `#undef` before their first `#include` don't use the PCH, and neither do compiles with a forced `-include` of a project file.
3. **One PCH per compile.** Given two plain `-include-pch` options, Clang uses only the last. One passed as `-Xclang -include-pch`, CMake's form, wins in either order. Clang reports neither. If the command has a PCH option in any form, pass through ([#5](https://github.com/implicitF/hemod/issues/5)).
4. **No generated files.** Skip moc and rcc output (`*_autogen/`, `qrc_*`, `.qt/`). Extra visible declarations can change what template code does, and that can happen in hand-written code too, so each package is compared before it is enabled ([#2](https://github.com/implicitF/hemod/issues/2)).
5. **System headers only, without side effects.** Leave out project headers, and headers such as `<iostream>` that add symbols to every object ([#6](https://github.com/implicitF/hemod/issues/6)).
6. **Build with `-c`.** Gentoo's Clang config always adds linker flags, and without `-c` Clang refuses to write the PCH.
7. **Expect hard errors.** A missing or damaged PCH, or a flag mismatch that Clang does detect, fails the compile, so on a hit the wrapper waits for Clang and retries once without the PCH ([#4](https://github.com/implicitF/hemod/issues/4)).
8. **Let Clang write the file.** In a writable directory it writes `NAME-XXXXXXXX.pch.tmp` and renames it, so a reader never sees half a file. A killed or out-of-space build leaves the `.tmp` behind, so clean up the whole directory.

### Guardrails
* **Size limit:** the planner stops adding PCHs before a set share of RAM is used, for example 25%, and counts `*.pch.tmp` files too. One PCH took about 44 MB in Milestone 0. Nothing is evicted while a package compiles.
* **No reuse between ebuilds:** each compile phase starts with an empty directory.

---

## 6. Blood 0.0.26 Notes

From the offline guide in the toolchain, pinned to 0.0.26. "Ran" means a small test program passed; "docs" means it was only read. Blood's README calls it early pre-alpha ([#11](https://github.com/implicitF/hemod/issues/11)).

| Topic | What 0.0.26 has | Checked |
|---|---|---|
| Project file | `package.blood` | ran |
| SIMD | `std.simd.u8x32.load_slice(bytes, at)`, or `load_tail(bytes, at, pad)` for the last block. `(v == std.simd.u8x32.splat('#')).bitmask()` gives a `u32`. | ran |
| `view str` | `let x: view str = s[a..b]`. Keep the annotation, or you may get a copy. A view can't outlive the string it came from. | ran |
| Bytes from `str` | `std.bytes.of_str(s)` makes a copy, so scan bytes directly to avoid copying. | ran |
| Refinement types | `type Percent = u64 where self <= 100`. `Percent(n)` stops the program on a bad value; `Percent.check(n)` returns an `Option`. | ran |
| Disk faults | `provide { std.sim.SimDisk, std.sys.SimFs, std.sys.Clock.Test }`, then `std.sim.Disk.faults(std.sim.SimFsFaults { eio_at: 0, space: 16 })`. `space` gives `ENOSPC`. | ran |
| Processes | `Process.run(std.sys.command(..))` and `run_status`. The test version always succeeds, so testing a failed Clang run needs a custom one. | ran |

`verify.spec`, the model checker in the first version of this plan, isn't in the standard library and needs a download. It was meant for the daemon's concurrency. The planner has none that would need it.
