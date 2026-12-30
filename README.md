# hemod

Faster C++ package builds on Gentoo, using precompiled headers that live only as long as one ebuild's compile phase.

Large C++ packages spend most of their build time re-reading the same Qt and standard library headers in every file. `hemod` aims to compile those headers once per package, keep the result in RAM (`/dev/shm`), hand it to every matching compile, and delete it when the phase ends.

## Status

**Planning and measuring. There is nothing to install yet.** The design and milestones are in [docs/PLAN.md](docs/PLAN.md).

## How work happens here

- Problems and open questions go in [issues](https://github.com/implicitF/hemod/issues).
- Changes go through pull requests that link the issue they fix.
