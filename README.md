# hemod

Faster C++ package builds on Gentoo, using precompiled headers that live only as long as one ebuild's compile phase.

Many C++ packages re-read the same Qt and standard library headers in every file. `hemod` compiles those headers once per package, keeps the result in RAM (`/dev/shm`), hands it to every matching compile, and deletes it when the phase ends.

## Status

**It works in tests, but isn't ready for a real system.** The design and milestones are in [docs/PLAN.md](docs/PLAN.md).

- **Done:** Milestone 0, a hand-made test to see whether the idea pays off.
- **Done:** Milestone 1, the compiler wrapper and the Portage hooks.
- **Done:** Milestone 2, the planner that finds the shared headers and builds the precompiled ones. They are off by default, and only packages in an [allowlist](portage/hemod.allow) get them.
- **Done:** Milestone 3, strict records. If anything has changed since a package was compared, it builds without precompiled headers.
- **Next:** Milestone 4, many more packages, and tests in a virtual machine.

## Results so far

The whole compile phase, including everything `hemod` adds, with Clang 23 and 32 jobs on a Ryzen 9 9950X3D:

| Package | Clang | With `hemod` | Speedup |
|---|---|---|---|
| `kde-frameworks/kwidgetsaddons` 6.32.0 | 11.41 s | 6.88 s | 1.66x |
| `kde-frameworks/solid` 6.32.0 | 13.25 s | 8.97 s | 1.48x |

Eight packages that got precompiled headers were built with and without them. In seven, every object and installed file came out byte-identical. The eighth, `taglib`, shows why each package has to be checked: with the precompiled header, one of its functions calls a different operator.

These two packages suit the idea well. Others gain less or nothing: `exiv2`, `glibmm` and `harfbuzz` got no precompiled header at all. GCC, Gentoo's default compiler, hasn't been measured, and `hemod` only works with Clang.

## How it works

1. **When the compile phase starts,** the planner `hemod-plan` reads the package's list of compiles from Ninja, finds the system headers its files share, checks that everything is as in the package's record, and builds a precompiled header for each group of files with the same flags. That takes one to three seconds, next to the first build steps.
2. **During it,** the compiler wrapper `hemocc++` looks up each file and adds the matching precompiled header. Anything else goes to the real compiler unchanged. If a compile fails with the header, it is repeated without it.
3. **Afterwards,** everything is deleted. Nothing runs in the background.

## Which packages use it

None, until you say so. A package only gets precompiled headers if:

- `package.env` sets `hemod.conf` for it,
- its exact version is in `/etc/portage/hemod.allow`, and
- `/etc/portage/hemod.verified` has a record of its comparison that still fits.

[`portage/hemod.allow`](portage/hemod.allow) lists the versions that were checked, and [`verified/`](verified) has the record for each. It says whether any object or installed file differs, and whether any function calls something else. It also locks what that result depends on: Clang itself, the flags, and a checksum of every file that those compiles read. After an update of Clang, GCC, glibc or Qt, or with a patch of your own, the record is stale. The package then builds normally, and Portage shows what changed.

The records here fit the machine they were made on. To make one for yours:

```sh
tests/compare-package.sh --record /var/db/repos/gentoo/CATEGORY/PACKAGE/PACKAGE-VERSION.ebuild
```

The result is written to `verified/`. `hemod` doesn't use ccache for compiles with a precompiled header, so if you often build the same version again, plain Clang with ccache can be faster.

## Why it needs care

Clang can accept a precompiled header that doesn't quite match and produce a different program without any warning. The [safety rules](docs/PLAN.md#pch-safety-rules) list the cases found so far, and the [`safety` issues](https://github.com/implicitF/hemod/labels/safety) track the open ones.

Gentoo also turns precompiled headers off on purpose in its build scripts. Please don't report problems to Gentoo for packages built with `hemod`.

## Run the tests

They need Gentoo, Clang, Ninja, a C compiler and [Blood](docs/PLAN.md#6-blood-0026-notes) 0.0.26, run as a normal user, and don't touch `/etc/portage`. All but the last take less than a minute each.

```sh
tests/shim.sh           # the wrapper and the key
tests/portage.sh        # the hooks, with ebuild
tests/portage-root.sh   # the hooks, with emerge as root inside a private namespace
tests/plan.sh           # planner and wrapper together, on small projects
tests/symbols.sh        # the check for functions that call something else
tests/compare.sh        # compare-package.sh notices faults
tests/allowlist.sh      # every package in the allowlist has a record that passed
make -C planner-blood check   # the planner's own tests
tests/compare-package.sh FILE.ebuild   # a whole package, with and without hemod
```

`hemod` hasn't been tried on a real installed system. Please don't enable it on one yet.

## Repeat the benchmarks

They need Gentoo, Clang, the package's build dependencies, and its source tarball already downloaded. They run as a normal user, install nothing and don't touch `/etc/portage`. Use an idle machine.

```sh
bench/m2/bench.sh /var/db/repos/gentoo/kde-frameworks/kwidgetsaddons/kwidgetsaddons-6.32.0.ebuild
```

The hand-made test from Milestone 0 is in `bench/m0`.

## How work happens here

- Problems and open questions go in [issues](https://github.com/implicitF/hemod/issues).
- Changes go through pull requests that link the issue they fix.
