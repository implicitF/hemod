# hemod

Faster C++ package builds on Gentoo, using precompiled headers that live only as long as one ebuild's compile phase.

Many C++ packages re-read the same Qt and standard library headers in every file. In the one package measured so far, that was most of the compile time. `hemod` aims to compile those headers once per package, keep the result in RAM (`/dev/shm`), hand it to every matching compile, and delete it when the phase ends.

## Status

**Planning and measuring. There is nothing to install yet.** The design and milestones are in [docs/PLAN.md](docs/PLAN.md).

- **Done:** Milestone 0, a hand-made test to see whether the idea pays off.
- **Next:** Milestone 1, a compiler wrapper that changes nothing yet.

## How it will work

1. **Before the compile phase,** a planner reads the package's list of compiles, finds the headers its files share, and builds a precompiled header for each group of files with the same flags.
2. **During it,** a small compiler wrapper looks up each file and adds the matching precompiled header. Anything else goes to the real compiler unchanged.
3. **Afterwards,** everything is deleted. Nothing runs in the background.

## First result

One package, `kde-frameworks/kwidgetsaddons` 6.32.0, with Clang 23 and 32 jobs on a Ryzen 9 9950X3D:

| Compile step | Time | Speedup |
|---|---|---|
| Clang, no precompiled header | 11.05 s | – |
| Header built first, as planned | 6.42 s | 1.72x |
| Header built alongside the compile | 5.25 s | 2.10x |

The times include building the header, and every object file came out byte-identical. This was a hand-made test, not the finished tool. The safety rules have become stricter since: one more round under them gave 1.60x and 2.03x.

This package suits the idea well, so don't expect the same everywhere. GCC, Gentoo's default compiler, hasn't been measured, and neither have other packages ([#10](https://github.com/implicitF/hemod/issues/10)).

## Why it needs care

Clang can accept a precompiled header that doesn't quite match and produce a different program without any warning. The [safety rules](docs/PLAN.md#pch-safety-rules) list the cases found so far, and the [`safety` issues](https://github.com/implicitF/hemod/labels/safety) track the open ones.

Gentoo also turns precompiled headers off on purpose in its build scripts. Please don't report problems to Gentoo for packages built with `hemod`.

## Repeat the benchmark

It needs Gentoo, Clang, the package's build dependencies, and its source tarball already downloaded. It runs as a normal user, installs nothing and doesn't touch `/etc/portage`. Use an idle machine and an empty scratch directory with a few hundred MB free, ideally in RAM.

```sh
bench/m0/bench.py --work /tmp/hemod-m0 \
  --ebuild /var/db/repos/gentoo/kde-frameworks/kwidgetsaddons/kwidgetsaddons-6.32.0.ebuild
```

## How work happens here

- Problems and open questions go in [issues](https://github.com/implicitF/hemod/issues).
- Changes go through pull requests that link the issue they fix.
