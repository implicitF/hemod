# `hemod` Development Plan

**Project:** `hemod` (per-ebuild precompiled C++ headers for Gentoo: an upfront planner and a stateless compiler wrapper)  
**Target Platform:** Gentoo Linux (Portage `src_compile` lifecycle)  
**Workflow:** Prototype the planner in **Blood** -> measure real packages -> port to **Rust** if needed  
**Status:** Milestone 0 is done (2026-12-29). Milestone 1, the passthrough wrapper and the Portage hooks, is done. Milestone 2, the planner, is done. Milestone 3, strict records and ccache, is done. Precompiled headers are off unless a package's exact version is in an allowlist and everything is still as in the record of its comparison.

---

## 1. Objective & Design Philosophy

`hemod` speeds up source-based C++ builds on Gentoo without changing the programs they produce. Before a package compiles, it works out which headers the package's files share, compiles those once into a precompiled header (PCH) in RAM, and lets every matching compile load it.

### Core Principles
* **Plan once, up front:** CMake and Meson packages have a complete list of their compiles when `src_configure` ends. `hemod-plan` reads it once, as the compile phase starts.
* **No daemon or sockets:** the planner runs once, for a second or two, next to the first build steps, and then exits. Compiles wait for it, and after that the wrapper only reads files that no longer change.
* **Per-ebuild isolation:** every build has its own directory in `/dev/shm`, deleted when the compile phase ends. PCHs are never shared between ebuilds.
* **Same output:** Clang still does all parsing and code generation. The output matches a normal build only if the safety rules in section 5 are followed, so precompiled headers are off by default, and each package is compared before it gets any.
* **Fall back when unsure:** anything not in the index goes to the real compiler unchanged.

### Decision: No Daemon
The first version of this plan had a background daemon that counted includes as compiles arrived. It was dropped on 2026-12-29 ([#9](https://github.com/implicitF/hemod/issues/9)): with 32 jobs, many compiles start before a daemon has learned anything, and it would add sockets, lifecycle handling and eviction. Milestone 0 got its whole gain without one.

**Reconsider only if** the Milestone 4 benchmarks show:
* important C++ packages with no build graph up front, or
* so many flag groups that their PCHs don't fit in `/dev/shm`.

---

## 2. Repository & Binary Layout

```text
hemod/
├── Makefile                # Builds and installs everything
├── bench/
│   ├── m0/                 # Milestone 0: benchmark script and raw results
│   ├── m2/                 # Milestone 2: src_compile with and without hemod
│   └── m4/                 # Milestone 4: survey, comparison and benchmark of many packages, with results
├── shim-c/                 # Milestone 1: hemocc and hemocc++, one small C program
│   ├── Makefile
│   └── src/
│       ├── main.c          # The wrapper
│       ├── key.c           # Which compiles may use a PCH, and which may share one
│       └── hemod-key.c     # Gives the planner access to key.c
├── planner-blood/          # Milestone 2: hemod-plan prototype
│   ├── package.blood
│   └── src/
│       ├── graph.blood     # Reads the list of compiles, groups them by flags
│       ├── scan.blood      # Finds #include, #define and #undef lines in sources
│       ├── project.blood   # Follows a package's own headers, applies the rules to each source
│       ├── headers.blood   # Picks the system headers for each group
│       ├── index.blood     # Writes the index, keeps to the memory limit
│       ├── record.blood    # Milestone 3: writes a record's lock, and compares a plan with it
│       ├── run.blood       # Runs other programs. The tests replace it
│       └── main.blood      # Puts it together
├── planner-rust/           # Milestone 5, only if needed
├── tests/                  # Wrapper, planner, hooks, whole-package comparison, and a Gentoo VM
├── verified/               # One record per compared package version: the result, and its lock
└── portage/
    ├── bashrc              # pre_src_compile / post_src_compile hooks and cleanup
    ├── hemod.allow         # The versions that may use precompiled headers
    └── env/
        └── hemod.conf      # package.env settings for enabled packages
```

---

## 3. How It Works

Each build uses two places:
* **`/dev/shm/<ebuild-id>/`** holds the PCHs and the index. `<ebuild-id>` is a random name such as `hemod-Xy12Ab34`, made with `mktemp -d`, because `/dev/shm` is open to all users and a predictable name could be taken first.
* **`${T}`**, the package's own temporary directory, holds the umbrella headers and a link, `${T}/hemod`, to the directory above. Everything uses that link, so paths are the same in every build of a package.

The umbrella headers must not be in `/dev/shm`. Clang names them in its dependency files, so if they are deleted after the compile phase, `src_install` recompiles every file that used the PCH. In a prototype that made the whole build slower than without `hemod` (16.7 s against 12.1 s). With the headers in `${T}`, nothing was recompiled ([#16](https://github.com/implicitF/hemod/issues/16)).

### Step 1: Plan (`pre_src_compile`)
The hook in `/etc/portage/bashrc` does the following:
* It checks that the package's exact version is in the allowlist (see "Which Packages"). If not, it stops after the next step, and `hemocc++` only runs Clang. Without a record of the package, it does the same and warns.
* It removes directories left by builds that are gone. This also happens before `pkg_setup`, which always runs as root and so can remove what a build of either user left. Every build holds a shared `flock` on its directory for the whole phase, and a directory is deleted only if that lock is free. The directory itself is locked, not a file in it: root does this check too, and opening something the build user put there could hang it. A directory can be deleted in the moment before its build locks it, so the build then makes a new one. Process IDs can't be used, because Portage gives each phase its own numbering.
* It creates `/dev/shm/<ebuild-id>/`, takes the lock, makes the `${T}/hemod` link, and exports the link's path as `HEMOD_DIR`.
* It starts `hemod-plan` for every directory with a `build.ninja`, and lets the build go on. The planner holds a lock on `/dev/shm/<ebuild-id>/planning` while it works, and `hemocc++` waits for that lock before it looks at the index. The kernel frees the lock however the planner ends, and `hemocc++` gives up after two minutes. So which compiles use a PCH never depends on timing.

`hemod-plan` does this:

1. **Lists the compiles** with `ninja -t compdb` in every build directory, and with `ninja -t targets all` everything the build will make. Together they take about 40 ms for `kwidgetsaddons`. Most entries aren't compiles (1224 of 1316 here). Commands are shell strings, so it splits them by the shell's quoting rules, and drops any that need a real shell, such as those with `&&` or `>`. Only commands that run `hemocc++` count.
2. **Groups them** by the key in safety rule 1, which it gets from `hemod-key`.
3. **Drops files that can't use a PCH** under the safety rules in section 5, such as generated files and files where macros could change what a shared header means.
4. **Picks the headers** for each group of at least 4 files: the system and framework headers that at least 3 of them always include, directly or through the package's own headers, minus those ruled out in section 5. One run of Clang with `-H -fshow-skipped-includes` shows what they lead to.
5. **Compares everything with the package's record** (see "Records"). If anything is different, it stops here: no index, no PCH.
6. **Builds one umbrella PCH per group**, in parallel if there are several. Clang lists the files it read for each, and those have to be exactly the recorded ones.
7. **Writes the index**, `/dev/shm/<ebuild-id>/index`, last and in one step. It is a header line and then one `KEY<TAB>SOURCE` line for each compile, and read-only from then on. A group whose PCH failed to build isn't in it.

If any of this fails, there is no index and the package builds normally. If the record is stale, the build log says what changed and how to compare the package again. What the planner did, and why it left compiles out, is in `${T}/hemod-plan.log`. Its first line also appears in the build log.

**Why next to the build and not before it:** building the PCH takes 1.3 of the planner's 1.5 seconds, on one core. A Qt package starts with two seconds of `moc` runs that leave most cores idle, so the planner costs almost nothing there. Finishing it first gave only 1.39x for `kwidgetsaddons` and 1.35x for `solid` ([#13](https://github.com/implicitF/hemod/issues/13)). It has two consequences:
* The plan must not depend on which generated files exist yet. The planner asks Ninja what the build makes and never looks at those files.
* Ninja goes by the time a compile started. The umbrella headers get a fixed old date, or a compile that waited would look older than its header, and `src_install` would compile everything again.

### Step 2: Compile (`src_compile`)
`hemocc++` works out the key for its own command (safety rule 1) and looks up that key and its source file in the index:
* **Miss, or no index:** `execve` the real compiler with its arguments unchanged.
* **Hit:** run the real compiler with `-include-pch <path>` added. If that fails, run it once more without the PCH, because a problem with a PCH is a hard error in Clang ([#4](https://github.com/implicitF/hemod/issues/4)). The first run's errors aren't shown, because the second run prints them too if they have another cause. It isn't repeated if Clang was killed by a signal. Failed hits are noted with their first error, and the build ends with a warning that points to `${T}/hemod-failed.log`.

`hemocc` always passes C compiles through. It exists so that C and C++ use the same compiler family (see "Which Packages").

**ccache:** a compile that gets a PCH runs with `CCACHE_DISABLE=1` and without `CCACHE_NODISABLE`, which would win over it. All others use ccache as usual (see "Which Packages").

### Step 3: Clean Up (`post_src_compile`)
The hook deletes `/dev/shm/<ebuild-id>/` and the link, and unsets `HEMOD_DIR`. The umbrella headers stay in `${T}` until Portage removes it.

* **When a build dies or is told to stop,** `post_src_compile` doesn't run. `hemod_setup` therefore sets a trap that cleans up when the phase's shell exits. It ignores further stop signals first, because Portage passes them on and a second one would kill the `rm`.
* **When only the phase is killed with SIGKILL,** the trap can't run, but Portage's die hook does. It is registered at the top level of `bashrc`, except in the `depend` phase, where it would make every package fail. Portage runs it in a separate process where `HEMOD_DIR` is empty, so it finds the directory through `${T}/hemod`. That process is root even when the build ran as the `portage` user, so root may remove that user's directories too, but only if the link belongs to the same user as the directory.
* **When `emerge` itself is killed or the machine crashes,** nothing may run. `/dev/shm` is the host's even under Portage's sandboxes, so the next build removes the leftovers in step 1.
* **Your own hooks** in `/etc/portage/bashrc` keep working if they are defined above the line that loads `hemod`. Hooks defined later, or in `/etc/portage/env/<category>/<package>`, replace `hemod`'s.

### Portage Facts Behind This
Checked against Portage 3.0.83 ([#7](https://github.com/implicitF/hemod/issues/7)):
* The three compile hooks run in one shell process, so a variable exported in the first reaches the compiler.
* Portage's sandbox allows writes to `/dev/shm`. The Milestone 0 ebuild runs built the PCH there with the sandbox active.
* `CXX` from `package.env` applies to every phase, and CMake stores it at configure time. The wrapper must work as a normal compiler when there is no index.
* The real compiler's path has to be configured. `/usr/bin/clang++` doesn't exist on the test machine ([#8](https://github.com/implicitF/hemod/issues/8)).

### Which Packages
**Precompiled headers are off by default.** A package only gets them if all three of these have it:
1. **`package.env`** sets `hemod.conf` for it, which makes it build with `hemocc` and `hemocc++`. On its own, that only means Clang.
2. **The allowlist**, `/etc/portage/hemod.allow`, has its exact `category/package-version`. Nothing in that file is a pattern, so one line can't turn on a package nobody compared. Without the file, no package gets a PCH.
3. **The records**, `/etc/portage/hemod.verified/CATEGORY/PACKAGE-VERSION.txt`, have one for it that still fits. There is no way to skip that check.

`hemod`'s own list is `portage/hemod.allow`. A version may only be in it with a record in `verified/` that passed, which `tests/allowlist.sh` checks. `tests/compare-package.sh --record` writes that record:

| Line | What was compared |
|---|---|
| `used` | How many compiles really used a PCH, noted by a compiler put in between. It has to be as many as planned, or the comparison would prove nothing. |
| `objects`, `installed` | Every object, library and installed file of a build with and without `hemod`, with the same fixed build date. A difference in only the build ID is counted separately, because it is just a checksum of the rest. |
| `calls` | For each compile that got a PCH, what every function calls and refers to with and without it, taken before Clang optimizes. This finds [#2](https://github.com/implicitF/hemod/issues/2) even where the optimizer hides it: if a source's own function loses to one from a PCH header and both do the same, the object stays the same. |
| `exports` | The dynamic symbols of every program and library, and which of them a library it uses exports too. The loader would use only one of the two. |
| `clang`, `cxxflags`, `use`, `commit` | How the package was built, for people to read. |
| from `lock` to `end` | What the result holds for. The planner checks this part. See below. |

### Records
A comparison only says something about the exact input it was made with. In tests, a user's patch to one source and an updated system header outside the PCH each changed the program, with Clang, the flags and the PCH's headers all unchanged. So a record is a strict lockfile ([#18](https://github.com/implicitF/hemod/issues/18)) of everything that the compiles with a PCH read:

| Line | What has to be the same |
|---|---|
| `compiler`, `program` | Clang's version, and the checksums of `clang`, `libclang-cpp` and `libLLVM`. The first alone wouldn't do: it is a small starter for the other two. |
| `pch` | How many PCHs there are. One that turned out not to be usable is `unused`, with the reason, and isn't built again. |
| `args` | For each PCH, the arguments that Clang gives itself when it compiles one of the sources, from `-###`. They include what Gentoo's files in `/etc/clang` add and what `-march=native` means on this processor. |
| `header`, `file` | The PCH's headers, and every file that Clang read for it, with checksums. |
| `source` | The sources that use it. |
| `read` | Every other file those compiles read, from Ninja's dependency log of the compared build, with checksums. The planner goes by the object files there. CMake's own steps read the same sources, and two targets can compile one source with different headers. |

* **All or nothing:** one difference, and the whole package builds with Clang alone. The build log says what changed, and that the package has to be compared again.
* **Not a difference:** the work directory, in arguments and in the package's own files; the build date in `SOURCE_DATE_EPOCH`; colours and line widths of messages; the paths of outputs. PCHs that this machine leaves out because of `-j` or little memory aren't one either: each compile that still gets a PCH gets the one that was compared.
* **Files that the build itself makes** aren't in it, because they may not exist yet when the planner runs. They follow from files that are, from the package's other sources, and from the programs that make them.
* **A record fits one system, not one kind of system.** An update of Clang, GCC, glibc, the kernel headers or Qt makes it stale, and so does another processor with `-march=native`. Other installed packages are enough, too: the virtual system of Milestone 4 has the same builds of Clang, glibc and Qt as the one that made the records, but no `dev-cpp/tbb`. libstdc++ reads TBB's headers if they are there, although nothing depends on them, so every KDE record was stale. That is right, because the compiles do read something else. The ones in `verified/` are examples of what was compared for this project. `tests/compare-package.sh --record` makes one for yours.
* **A record has to be usable:** `tests/compare-package.sh` configures the package once more, without its fixed build date, and only keeps the record if that build would accept it. A package that writes the time into a header can't have one.
* **Cost:** the check adds about 20 ms to the planner's 1.7 s for `kwidgetsaddons`, because it runs next to the search for headers. A stale record is noticed after 0.2 s, before any PCH is built.

**Known gaps:**
* **A new header can hide an old one.** If an update adds a header with the same name to a directory that Clang searches earlier, the compile reads that one, while the planner still finds the old file unchanged. For headers in a PCH it does notice, because Clang lists what it read. `__has_include` of a file that didn't exist is the same case. Checking this would mean searching for every include of every source again.
* **`.ui` files** aren't in the record, because no compile reads them, only the `ui_*.h` made from them.

### Settings


* **Clang for both languages:** enabling it switches the package from GCC to Clang, for C as well as C++. `hemod.conf` sets `CC="hemocc"` and `CXX="hemocc++"` together, because Gentoo's build scripts look only at `CC` to decide which compiler is in use ([#17](https://github.com/implicitF/hemod/issues/17)).
* **CMake's module scanning** adds an `@file` to every compile of some C++20 projects, and then nothing gets a PCH. `MYCMAKEARGS="-DCMAKE_CXX_SCAN_FOR_MODULES=OFF"` in the package's settings turns it off. With it, `poppler`'s 207 objects stayed the same, but only 7 of them passed the other rules ([#20](https://github.com/implicitF/hemod/issues/20)).
* **Exact versions only:** enable `=category/package-version`, not the package in general. A new version needs a new comparison.
* **ccache** never sees compiles that use a PCH ([#19](https://github.com/implicitF/hemod/issues/19)). It could only cache them if it were told to ignore differences that matter here. So if you often build the same version again with ccache, Clang alone can be faster than `hemod`. ccache has to sit behind the wrapper, as Portage sets it up. Called as `ccache hemocc++`, it identifies the compiler by the wrapper's file and returned objects from the previous Clang after a version change.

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

**With today's safety rules it's a little slower.** The table used 51 shared headers, 31 of which pull in `QDebug`, and safety rule 4 now leaves those out. One round with the remaining 20 headers gave 1.60x with the PCH built first (11.13 s to 6.95 s) and 2.03x with it in the build graph (5.48 s), again with identical output.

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

**Go for Milestone 1.** Even with the PCH finished before the compile starts, which is how the new design works, and with today's safety rules, the gain is about 1.6x, above the 1.5x target. Building it alongside the compile would bring that to about 2x ([#13](https://github.com/implicitF/hemod/issues/13)). This is one package that suits the idea well, so Milestone 4 has to show it holds for others.

---

### Milestone 1: Stateless Wrapper in Passthrough Mode (done 2026-12-29)
**Goal:** put `hemocc++` in the place of `CXX` inside Portage's sandbox without changing any build.

* **Tasks:**
  1. Write `shim-c/src/main.c` as `hemocc` and `hemocc++`. With no index, it runs the real compiler with `execve` and unchanged arguments.
  2. Take the real compiler's path from configuration, for example `HEMOD_REAL_CC` and `HEMOD_REAL_CXX`. Stop with a clear message during configure if it is missing, and keep ccache working ([#8](https://github.com/implicitF/hemod/issues/8)).
  3. Write `portage/bashrc` with the directory setup, the cleanup, the die hook and the removal of leftovers. It doesn't call a planner yet. Test the cleanup with a direct `die`, a failed `emake`, a killed phase, a killed `emerge`, and two builds at once.
  4. Write `portage/env/hemod.conf`, which sets `CC="hemocc"` and `CXX="hemocc++"` for chosen packages.
  5. Test with a clean build of `kde-frameworks/kwidgetsaddons` and of `dev-build/cmake`.
* **Exit Criteria:** both packages build with output identical to a build without the wrapper, each call costs less than 1 ms extra, and nothing stays in `/dev/shm` after a normal, failed or killed build once the next build has started.
* **Result:** all met, with each call costing about 0.13 ms. `kwidgetsaddons` 6.32.0 (92 objects, 278 installed files) and `cmake` 4.3.6 (503 objects, 4057 installed files) came out byte-identical. Tests: `tests/shim.sh` for the wrapper and the key, `tests/portage.sh` and `tests/portage-root.sh` for the hooks, and `tests/compare-package.sh` for whole packages.
* **How root was tested:** `emerge` ran as root with `userpriv` and Portage's sandboxes on, but only inside a private user namespace with no rights on the real system. That covers failed builds, Ctrl-C, and `emerge` and all its processes killed at once.
* **Not tested yet:** a real installed system, a full `/dev/shm`, and other versions of Portage or Clang. The first two are for the VM in Milestone 4.

---

### Milestone 2: `hemod-plan` in Blood 0.0.26 (done 2026-12-30)
**Goal:** a planner that does automatically what Milestone 0 did by hand, and that can't break a build.

* **What was built:**
  1. **Read and group (`graph.blood`):** reads `ninja -t compdb` for every build directory, and groups compiles by the key from `hemod-key`. A package without Ninja, such as `cmake` itself, gets no PCH.
  2. **Scan (`scan.blood`, `project.blood`):** finds the directives that matter with `std.simd.u8x32`, in each source and in every project header it includes, and applies the rules in section 5.
  3. **Select (`headers.blood`):** takes the system headers that at least 3 sources of a group always include, minus the ones the rules leave out. A group needs at least 3 sources.
  4. **Build and index (`main.blood`, `index.blood`):** writes the umbrella headers to `${T}`, builds the PCHs in `/dev/shm`, tests each with an almost empty source, and writes the index last.
  5. **Wrapper:** `hemocc++` waits for the planner, looks up its key and source in the index, adds the PCH, and repeats a failed compile without it.
* **Changed on the way:** the planner runs *next to* the first build steps, which was planned as a decision for later ([#13](https://github.com/implicitF/hemod/issues/13)). Finished before the build, it reached 1.39x on `kwidgetsaddons`, below the 1.5x target.
* **Exit Criteria:** all tests pass in `blood test`, `src_install` recompiles nothing, and `kwidgetsaddons` compiles at least 1.5x faster with no differences in stripped objects.
* **Result:** all met. Whole `src_compile` phase with everything `hemod` adds, median of 5 rounds with 32 jobs, one build at a time, Clang against Clang ([`bench/m2/bench.sh`](../bench/m2/bench.sh)):

| Package | Compiles with a PCH | Clang | With `hemod` | Speedup |
|---|---|---|---|---|
| `kwidgetsaddons` 6.32.0 | 85 of 92 | 11.41 s | 6.88 s | **1.66x** |
| `solid` 6.32.0 | 84 of 104 | 13.25 s | 8.97 s | **1.48x** |

* **Output:** 8 packages that got a PCH were compared, with the same fixed build date (`SOURCE_DATE_EPOCH`) for both builds. In 7, every object and installed file was byte-identical without stripping anything, no function called anything else, and nothing was compiled again while installing. The eighth is `taglib`, see below. `exiv2` and `glibmm` came out identical too, but got no PCH.

| Package | Compiles with a PCH |
|---|---|
| `kwidgetsaddons`, `solid` | 85 of 92, 84 of 104 |
| `kcoreaddons`, `kconfig` | 40 of 60, 25 of 49 |
| `kcodecs`, `karchive` | 11 of 35, 7 of 18 |
| `abseil-cpp`, `taglib` (32 and 64 bit) | 18 of 312, 52 of 296 |
| `exiv2`, `glibmm` | none |

* **Where it doesn't help:** a package has to share many headers between files and keep macros out of the way. `exiv2`, `glibmm` and a 32 and 64 bit build of `harfbuzz` got no PCH at all, and `poppler` got one for 7 of 334 compiles.
* **Tests:** the Blood tests in `planner-blood` replace Clang and the disk, and make every write, rename and read fail in turn, with a full disk at every size. `tests/plan.sh` runs the real programs on small projects.
* **Review:** two rounds of review found 14 problems, nearly all of them ways to get a different object. All are fixed and have a test, except that a source's own function can still lose to a library function of the same name (rule 4).
* **Several build directories:** two packages that build for 32 and 64 bit with CMake and Ninja got PCHs for both:

| Package | Compiles with a PCH | PCHs | Result |
|---|---|---|---|
| `abseil-cpp` 20260107.1 | 18 of 312 | 2 for each ABI | same files, same calls |
| `taglib` 2.3.2-r1 | 52 of 296 | 1 for each ABI | **one function calls something else**, in both ABIs (rule 4) |

`taglib` therefore must not be enabled. Its result doesn't come from the two build directories: each ABI has its own keys and PCHs, and the same source changes in both.
* **Not tested yet:** a real installed system, a hardened profile, other versions of Clang, and large packages such as LLVM.

---

### Milestone 3: Strict Records and ccache (done 2026-12-30)
**Goal:** a package only gets precompiled headers while everything is as it was when they were compared, and ccache can't get in the way.

* **What was built:**
  1. **Records (`record.blood`):** the planner writes a lock from the compared build, and checks it before every other build. See "Records" in section 3 ([#18](https://github.com/implicitF/hemod/issues/18)).
  2. **Hook:** a missing or stale record means Clang alone, with a warning. There is no setting to skip the check.
  3. **ccache:** off for compiles with a PCH, unchanged for all others ([#19](https://github.com/implicitF/hemod/issues/19)).
  4. **`tests/compare-package.sh`** writes the record before its second build, so every comparison also tests the check.
* **Decided against:** more rules in the planner for functions that call something else because of a PCH, as in `taglib` ([#2](https://github.com/implicitF/hemod/issues/2)). They would be guesses. The comparison finds the real cases, and the record makes sure that its result still holds.
* **Exit Criteria:** any drift ends in a normal build with the same objects as Clang alone, a record is accepted in another directory and with other jobs, all earlier tests pass, and the eight packages are compared again.
* **Result:** all met. The same seven packages are byte-identical, with no function calling anything else: `kwidgetsaddons`, `solid`, `kcoreaddons`, `kconfig`, `kcodecs`, `karchive`, and `abseil-cpp` for 32 and 64 bit. `taglib` still changes and gets no record. For each of them, a build configured at another time accepts the record. Median of 5 rounds with [`bench/m2/bench.sh`](../bench/m2/bench.sh), including the check:

| Package | Clang | With `hemod` | Speedup |
|---|---|---|---|
| `kwidgetsaddons` 6.32.0 | 10.98 s | 6.81 s | **1.61x** |
| `solid` 6.32.0 | 12.93 s | 8.83 s | **1.46x** |

  With `hemod`, both take as long as in Milestone 2, or slightly less. Clang alone was faster this time.
* **Tests:** `tests/plan.sh` changes one thing at a time in a small project, from a patched source to another build of Clang. Each time there must be no PCH, a reason, and the same objects as with Clang alone. `tests/portage.sh` and `tests/portage-root.sh` do the same through `ebuild` and `emerge`.
* **Review:** it found that the first version could miss headers that only a compile reads (`zlib.h` in `karchive`) in packages that use CMake's `moc` support, because CMake's own steps name the same sources in Ninja's log. It also found that `-flto` could be added unnoticed. Both are fixed and have tests, and a separate script confirmed for two packages that the record has every file from Ninja's log except those the build makes.
* **Not tested yet:** a real installed system, and a record made on one machine and used on another of the same kind.

---

### Milestone 4: Many Packages
**Goal:** find out where `hemod` helps, where it doesn't, and whether it ever changes a program.

* **Tasks:**
  1. **Benchmarks on bare metal**, one build at a time, on the packages in [#10](https://github.com/implicitF/hemod/issues/10): many flag groups, heavy optimization, a small package, fewer jobs, and GCC without a PCH. Time the compile and install phases together.
  2. **Compare** every package with a build without a PCH, and record the result.
  3. **Tests in a Gentoo VM:** `hemod` installed and enabled the normal way, a full `/dev/shm`, killed builds and parallel builds.
  4. **Decide** whether either reason to reconsider a daemon applies.
* **Exit Criteria:** a tested list of packages that build faster with no differences in stripped objects, and a list of packages to leave alone. `taglib` 2.3.2-r1 is the first on the second list.

---

### Milestone 5: Rust Port, If Needed
**Goal:** a planner for daily use, if Milestone 4 shows the Blood version isn't good enough for it. Blood's README calls the language early pre-alpha.

* **Tasks:**
  1. Port `hemod-plan` to Rust with the same index format, so the wrapper doesn't change.
  2. Run both planners on every Milestone 4 package and compare their indexes.
* **Exit Criteria:** both planners give the same index, and full KDE and LLVM updates complete with the Rust one.

---

## 5. Safety

### PCH Safety Rules
Tested with Clang 23.1.6. Breaking rules 1 to 5 can change a program with no error message. For most of them, `tests/plan.sh` has a source that really changes, or no longer compiles, if the rule is ignored.
1. **Exact key.** The key is the compile's working directory, then every argument after the compiler's name, in order, except `-c`, `-o`, `-MD`, `-MMD`, `-MP`, `-MF`, `-MT`, `-MQ` with their values, and the source file. It also covers the environment variables that change what Clang reads or produces: `CLANG_NO_DEFAULT_CONFIG`, `HOME` (for a user's Clang config file), `SOURCE_DATE_EPOCH` and `HEMOD_REAL_CXX`. The source file is looked up separately. This is defined once, in `shim-c/src/key.c`. The wrapper uses it directly and the planner asks `hemod-key`, so they can't disagree. **Only options on the list in `key.c` are accepted**, and a compile with any other option gets no key. That costs only speed. The first version listed what to refuse instead, and a review found several ways around it, such as `-Wp,-include,FILE` and `--config=FILE`. `CCC_OVERRIDE_OPTIONS` and `@FILE` can add any option, so they are refused too. So are `-frounding-math` and `-ftrapping-math`: even with a PCH built from the same flags, a test program calculated a different number. The working directory matters because Meson uses relative include paths. Clang silently accepts a `-D` present on one side only, different `-I` paths, and missing hardening macros such as `-D_GLIBCXX_ASSERTIONS` ([#3](https://github.com/implicitF/hemod/issues/3)).
2. **No macros before the shared headers.** Loading the PCH first means its headers never see macros the file sets before including them. Skip a file if there is a `#define`, an `#undef` or a pragma that can change code (such as `#pragma pack`) anywhere before its last system include, if it includes a `config*.h` file, or if the command has a forced `-include` of a project file. In a test, a `config.h` that turned on `_GLIBCXX_ASSERTIONS` lost its effect without a warning ([#3](https://github.com/implicitF/hemod/issues/3)). More cases follow from this:
   * **Project headers** can set macros too. The planner reads all of them that a source includes, and skips the source if any file behind the PCH contains the name of a macro one of them sets, even in a comment. Include guards don't count, because Clang sees those names the same way with a PCH.
   * **Files the build makes** have macros nobody knows yet. Skip sources that include one, except `ui_*.h` made from `.ui` files, which only include Qt headers. Also skip sources that need a header that doesn't exist at all.
   * **Includes the planner can't follow**, such as `#include MACRO`, and system includes inside `{ }`.
   * **The other way round:** a source that tests a macro (`#ifdef PATH_MAX`) which only a header in the PCH sets, and not one it includes itself, would take the other branch. The same goes for tests in system headers that the source includes and the PCH doesn't have.
   * **The right file:** when two include directories have a header of the same name, the planner has to look at the one Clang uses, so it searches them in Clang's order: `-iquote`, all `-I`, all `-isystem`. It doesn't know directories from `CPATH` or `CPLUS_INCLUDE_PATH`, so compiles with those get no PCH.
3. **One PCH per compile.** Given two plain `-include-pch` options, Clang uses only the last. One passed as `-Xclang -include-pch`, CMake's form, wins in either order. Clang reports neither. If the command has a PCH option in any form, pass through ([#5](https://github.com/implicitF/hemod/issues/5)).
4. **No generated files, and no `QDebug` in the umbrella.** Extra visible declarations can change what template code does. Skip moc and rcc output (`*_autogen/`, `qrc_*`, `.qt/`) and every other source that the build makes. That isn't enough, because most KDE sources include their moc output at the end of the file. So also leave out every header that pulls in `qdebug.h`, found by what each header leads to and not by name. In a prototype build of `solid`, that cut the changed objects from 7 to 1. The same effect can come from other headers. For example, a source with its own `static float fabs(float)` can end up calling the library's version if the PCH has `<cmath>` and the source doesn't include it. The planner can't detect that. It happens in practice: in `taglib` 2.3.2, `stream << ' '` calls `taglib`'s own operator, because the file only includes `<iosfwd>`, and with `<sstream>` in the PCH it calls the standard library's. So each package is still compared before it is enabled ([#2](https://github.com/implicitF/hemod/issues/2)).
5. **System headers only, without side effects.** Leave out project headers, headers found through a relative path (with a PCH, `__builtin_FILE()` in one gives the absolute path instead), and headers such as `<iostream>` that add symbols to every object. No list of names covers those: Boost.Asio's headers add static initialisers. So the planner also compiles an almost empty source with and without each finished PCH, and drops the PCH if the two objects differ. This takes about 0.2 s. Qt's core headers add a `qt_version_tag` reference, which was the one remaining difference in `solid`, so skip files that include no Qt header themselves, and files that share no header at all with the PCH. For both, only includes outside `#if` count: a file for another processor may have all of its includes inside one ([#6](https://github.com/implicitF/hemod/issues/6)).
6. **Build with `-c`.** Gentoo's Clang config always adds linker flags, and without `-c` Clang refuses to write the PCH.
7. **Expect hard errors.** A missing or damaged PCH, or a flag mismatch that Clang does detect, fails the compile, so on a hit the wrapper waits for Clang and retries once without the PCH ([#4](https://github.com/implicitF/hemod/issues/4)).
8. **No debug info.** With `-g`, a PCH gives the same code but less debug info, because Clang leaves out types that the source doesn't use. Skip groups with any `-g` option except `-g0`.
9. **No build times.** Skip sources that use `__DATE__`, `__TIME__` or `__TIMESTAMP__`. This mattered when ccache could still cache compiles with a PCH, and would have returned an object with an old time. It stays because the object of such a source is different each time, so it can't be compared.
10. **No assertions in libstdc++, no sanitizers.** With `_GLIBCXX_ASSERTIONS`, which hardened systems set and `-O0` turns on, messages contain function names. Clang writes those differently once `<chrono>` or most Qt headers were read, so the objects differ. `-fsanitize=` reorders its tables in a similar way.
11. **Let Clang write the file.** In a writable directory it writes `NAME-XXXXXXXX.pch.tmp` and renames it, so a reader never sees half a file. A killed or out-of-space build leaves the `.tmp` behind, so clean up the whole directory.

### Guardrails
* **Size limit:** all PCHs together may take a quarter of the RAM, counting what other builds have in `/dev/shm` when the planner starts. Until a PCH is built its size isn't known, so the planner counts on 64 MB for each and builds at most one per job, 32 in all, the largest groups first. A Qt PCH takes about 35 MB. Nothing is evicted while a package compiles.
* **Time limit:** no program that the planner starts may run for more than a minute.
* **No reuse between ebuilds:** each compile phase starts with an empty directory.
* **Hidden mistakes:** a file that forgets an include can compile with the PCH and fail without it. Test a package without `hemod` before reporting or fixing build errors.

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
