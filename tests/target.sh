#!/bin/bash
# Tests records that this computer makes for a slower one: makes them in a copy of the
# other one's system, then starts that system in a virtual machine with an older
# processor, 4 threads and 8 GB, and builds the packages there. Runs as a
# normal user. Nothing is installed here, and /etc/portage isn't changed.
#
#     target.sh DIR       DIR has the system from "tests/target/build.sh DIR ..."
#
# Needs the packages' sources in DISTDIR, and what tests/vm.sh needs. For another
# processor, set MARCH for build.sh, and CPU here, as in "qemu-system-x86_64 -cpu help".
ROOT=$(cd "$(dirname "$0")/.." && pwd)
D=$(readlink -f "$1") PACKAGES=${PACKAGES:-games-engines/box2d-2.4.2-r1 kde-frameworks/kwidgetsaddons-6.32.0}
[[ -e $D/.hemod-target && -d $D/root/etc/portage && $EUID != 0 ]] || { echo "usage (as a normal user): target.sh DIR, after tests/target/build.sh DIR ..."; exit 1; }
rm -rf "$D/records" "$D/sources"; mkdir "$D/sources"
for p in $PACKAGES; do
	f=$D/root/var/db/repos/gentoo/${p%/*}/*/${p#*/}.ebuild; f=$(echo $f)
	sed -n 's/^DIST \([^ ]*\) .*/\1/p' "${f%/*}/Manifest" | while read -r s; do [[ ! -e ${DISTDIR:-/var/cache/distfiles}/$s ]] || cp -L "${DISTDIR:-/var/cache/distfiles}/$s" "$D/sources/"; done
done
DISTDIR=$D/sources "$ROOT/tests/target/record.sh" "$D/root" "$D/records" $PACKAGES > "$D/record.log" 2>&1 || { tail -40 "$D/record.log"; exit 1; }
grep -E '^[^ ]*: [0-9]* objects|recorded in' "$D/record.log"
"$ROOT/tests/vm/image.sh" "$D" "$ROOT/tests/target/inside.sh" || exit 1
CPU=${CPU:-Skylake-Client-v4,vendor=GenuineIntel} JOBS=${JOBS:-4} MEMORY=${MEMORY:-8G} exec "$ROOT/tests/vm.sh" "$D"
