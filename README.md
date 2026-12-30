# hemod

Faster C++ package builds on Gentoo, using precompiled headers that live only as long as one ebuild's compile phase.

Many C++ packages re-read the same Qt and standard library headers in every file. `hemod` compiles those headers once per package, keeps the result in RAM (`/dev/shm`), hands it to every matching compile, and deletes it when the phase ends.

**It is meant for computers with 4 to 8 threads**, such as a ThinkPad T440p or T480, or a small virtual machine. There, compiling is what a build waits for, and reading the same headers again and again is a large part of it. A processor with many cores hides that cost.

## Status

**It works in tests, and is most useful with few jobs.** It has been tested in a virtual Gentoo system, not yet on a real one over a longer time. The design and milestones are in [docs/PLAN.md](docs/PLAN.md).

- **Done:** Milestone 0, a hand-made test to see whether the idea pays off.
- **Done:** Milestone 1, the compiler wrapper and the Portage hooks.
- **Done:** Milestone 2, the planner that finds the shared headers and builds the precompiled ones. They are off by default, and only packages in an [allowlist](portage/hemod.allow) get them.
- **Done:** Milestone 3, strict records. If anything has changed since a package was compared, it builds without precompiled headers.
- **Done:** Milestone 4, 271 packages looked at, 135 compared, 52 timed, and tests in a virtual machine.
- **In progress:** Milestone 5. Benchmarks with 2 and 4 cores are done, and next is a port of the planner to Rust.

## Results so far

Compile and install phases together, including everything `hemod` adds, with Clang 23. All of it was measured on one computer, a Ryzen 9 9950X3D that is used to develop and check `hemod`.

**Limited to a few cores and 8 GB of memory**, the closest so far to the computers `hemod` is meant for:

| Package | Files that share a PCH | 4 cores, 8 threads: Clang, with `hemod` | | 2 cores, 4 threads: Clang, with `hemod` | | All cores, 32 jobs |
|---|---|---|---|---|---|---|
| `kwidgetsaddons` 6.32.0 | 85 of 92 | 34.2 s, 16.9 s | **2.02x** | 62.6 s, 28.8 s | **2.17x** | 1.62x |
| `solid` 6.32.0 | 84 of 104 | 35.8 s, 20.2 s | **1.77x** | 64.9 s, 34.5 s | **1.88x** | 1.42x |
| `kcoreaddons` 6.32.0-r1 | 40 of 60 | 19.3 s, 14.1 s | **1.38x** | 35.1 s, 23.0 s | **1.53x** | 0.97x |
| `baloo` 6.32.0 | 74 of 146 (63 with 4 threads) | 39.2 s, 28.4 s | **1.38x** | 72.8 s, 53.0 s | **1.37x** | 1.09x |
| `kate-addons` 26.08.3 | 137 of 287 (104 with 4 threads) | 94.9 s, 69.8 s | **1.36x** | 177.0 s, 137.3 s | **1.29x** | not measured |
| `kconfig` 6.32.0 | 25 of 49 | 17.1 s, 14.2 s | **1.21x** | 27.4 s, 21.2 s | **1.29x** | 0.94x |
| `kcodecs` 6.32.0 | 11 of 35 | 6.3 s, 5.8 s | **1.09x** | 11.3 s, 8.7 s | **1.29x** | 0.65x |
| `karchive` 6.32.0 | 7 of 18 | 6.0 s, 6.0 s | 0.99x | 10.2 s, 9.2 s | **1.11x** | 0.72x |
| `plasma-workspace` 6.7.6-r1 | 108 of 1,190 (186 with 32 jobs) | 431 s, 414 s | 1.04x | not measured | | 1.04x |

The fewer cores, the more it helps, and with 2 cores even the smallest package gets faster. These are still fast, new cores with much more cache than a laptop has. How the numbers look on a real one isn't known yet.

**With 32 jobs**, the baseline that every change is checked against, `hemod` has it hardest. Preparing the headers usually takes one to three seconds, however many cores there are, and small packages are built by then. Of 51 packages that were timed and come out identical, 16 get at least 5% faster, most of them with 65 or more files that share a header. `kimageannotator` is the best with 1.66x. 21 get at least 5% slower.

Half of the 271 packages that were looked at get no precompiled header at all, with any number of jobs, among them LLVM, Mesa and OpenCV.

**It changes a few programs.** Of the 135 packages that would get precompiled headers, 121 came out byte-identical with and without them. In `gwenview`, `kio`, `digikam` and `taglib`, a library changes, and ten more are left alone for other reasons. One of those, `hugin`, doesn't build with Clang at all. That is why nothing is turned on without a comparison.

[docs/PACKAGES.md](docs/PACKAGES.md) has the result for every package. Earlier versions of this page gave 1.61x and 1.46x for `kwidgetsaddons` and `solid`. Those were measured with a mistake in the benchmark that made `hemod` look slightly better.

## How it works

1. **When the compile phase starts,** the planner `hemod-plan` reads the package's list of compiles from Ninja, finds the system headers its files share, checks that everything is as in the package's record, and builds a precompiled header for each group of files with the same flags. That usually takes one to three seconds, and longer in very large packages, next to the first build steps.
2. **During it,** the compiler wrapper `hemocc++` looks up each file and adds the matching precompiled header. Anything else goes to the real compiler unchanged. If a compile fails with the header, it is repeated without it.
3. **Afterwards,** everything is deleted. Nothing runs in the background.

## Which packages use it

None, until you say so. A package only gets precompiled headers if:

- `package.env` sets `hemod.conf` for it,
- its exact version is in `/etc/portage/hemod.allow`, and
- `/etc/portage/hemod.verified` has a record of its comparison that still fits.

[`portage/hemod.allow`](portage/hemod.allow) lists the versions that were checked, and [`verified/`](verified) has the record for each. It says whether any object or installed file differs, and whether any function calls something else. It also locks what that result depends on: Clang itself, the flags, and a checksum of every file that those compiles read. After an update of Clang, GCC, glibc or Qt, or with a patch of your own, the record is stale. The package then builds normally, and Portage shows what changed. Four rare kinds of change aren't noticed yet, such as a new header that hides an old one, and can change a program. They are the [known gaps](docs/PLAN.md#records), to be closed next.

The records here only fit the machine they were made on. Even a system with the same Clang, glibc and Qt can have other packages whose headers get used, so make your own. That is part of the next section. A faster computer can make them for a slower one, but only inside an exact copy of its system. That works in a test, and [the plan](docs/PLAN.md#records-from-another-computer) says what is still missing.

`hemod` doesn't use ccache for compiles with a precompiled header, so if you often build the same version again, plain Clang with ccache can be faster.

## Try it on your system

So far `hemod` has only been used in a virtual Gentoo system, where `tests/vm.sh` does the same steps as below. It needs:

- Gentoo on x86-64, with an **Intel Haswell, AMD Zen or newer processor** and glibc 2.27 or newer. In a virtual machine, the processor model has to show AVX2. These are the requirements of Blood, the language of today's planner. The planned port to Rust will also run on older x86-64 processors.
- [Blood](docs/PLAN.md#6-blood-0026-notes) 0.0.26. It needs Clang 16 or newer, but `hemod` itself has only been tested with Clang 23.
- Ninja.

1. As your normal user, compare the package. This builds it twice in a scratch directory and installs nothing. Its build dependencies have to be installed and its source downloaded.

   ```sh
   tests/compare-package.sh --record /var/db/repos/gentoo/CATEGORY/PACKAGE/PACKAGE-VERSION.ebuild
   ```

   This takes at least as long as two builds, so it only pays off for a version that you build several times. With the 8-job times above, `kwidgetsaddons` has to be built four times to make up for it.

   If it passes, the record is in `verified/CATEGORY/PACKAGE-VERSION.txt`. If it doesn't, leave the package alone. Then see whether it is any faster, with `bench/m4/bench.sh` and the same file: small packages often aren't.
2. Install `hemod` to `/usr/local` with `make`, and then `make install` as root.
3. Turn it on for that package, as root:

   ```sh
   echo 'source /usr/local/share/hemod/bashrc' >> /etc/portage/bashrc    # below any hooks of your own
   mkdir -p /etc/portage/env /etc/portage/package.env /etc/portage/hemod.verified/CATEGORY
   cp /usr/local/share/hemod/hemod.conf /etc/portage/env/
   echo '=CATEGORY/PACKAGE-VERSION hemod.conf' >> /etc/portage/package.env/hemod
   echo 'CATEGORY/PACKAGE-VERSION' >> /etc/portage/hemod.allow
   cp verified/CATEGORY/PACKAGE-VERSION.txt /etc/portage/hemod.verified/CATEGORY/
   ```

The build log then has a line such as `hemod: 85 of 92 C++ compiles can use a PCH`. This also builds the package with Clang instead of GCC. To turn `hemod` off again, remove the line from `package.env`. To remove it, first delete its lines from both `package.env` and `bashrc`, or those packages no longer find a compiler. Then run `make uninstall`.

## Why it needs care

Clang can accept a precompiled header that doesn't quite match and produce a different program without any warning. The [safety rules](docs/PLAN.md#pch-safety-rules) list the cases found so far, and the [`safety` issues](https://github.com/implicitF/hemod/labels/safety) track the open ones.

Gentoo also turns precompiled headers off on purpose in its build scripts. Please don't report problems to Gentoo for packages built with `hemod`.

## Run the tests

They need Gentoo, Clang, Ninja, a C compiler and [Blood](docs/PLAN.md#6-blood-0026-notes) 0.0.26, run as a normal user, and don't touch `/etc/portage`. All but `vm.sh`, `target.sh` and `compare-package.sh` take less than a minute each.

```sh
tests/shim.sh           # the wrapper and the key
tests/portage.sh        # the hooks, with ebuild
tests/portage-root.sh   # the hooks, with emerge as root inside a private namespace
tests/plan.sh           # planner and wrapper together, on small projects
tests/symbols.sh        # the check for functions that call something else
tests/compare.sh        # compare-package.sh notices faults
tests/allowlist.sh      # every package in the allowlist has a record that passed
tests/vm.sh DIR         # hemod installed and used in a virtual Gentoo system, see tests/vm/build.sh
tests/target.sh DIR     # records made here, used on a virtual slower computer, see tests/target/build.sh
make -C planner-blood check   # the planner's own tests
tests/compare-package.sh FILE.ebuild   # a whole package, with and without hemod
```

## Repeat the benchmarks

They need Gentoo, Clang, the package's build dependencies, and its source tarball already downloaded. They run as a normal user, install nothing and don't touch `/etc/portage`. Use an idle machine.

```sh
bench/m4/bench.sh -v "gcc clang hemod" /var/db/repos/gentoo/kde-frameworks/kwidgetsaddons/kwidgetsaddons-6.32.0.ebuild
```

To see how it does on a smaller computer, put `bench/m5/limited.sh` in front. This one uses 4 cores with both of their threads, and 8 GB of memory:

```sh
JOBS=8 bench/m5/limited.sh 4 8G bench/m4/bench.sh -p 3 /var/db/repos/gentoo/kde-frameworks/kwidgetsaddons/kwidgetsaddons-6.32.0.ebuild
```

`-p 3` also runs the planner alone three times, and shows what it needs itself and what Clang needs. The raw results are in `bench/m5/results`.

`bench/m4` also has the scripts that look at many packages at once, and all raw results. The hand-made test from Milestone 0 is in `bench/m0`.

## How work happens here

- Problems and open questions go in [issues](https://github.com/implicitF/hemod/issues).
- Changes go through pull requests that link the issue they fix.
