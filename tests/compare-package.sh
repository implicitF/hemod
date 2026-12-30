#!/bin/bash
# Builds a package twice, with Clang directly and through hemocc, and compares
# every object file, library and installed file. Runs as a normal user in a
# scratch directory. Nothing is installed and /etc/portage is not changed.
#
#     compare-package.sh /var/db/repos/gentoo/CATEGORY/PACKAGE/PACKAGE-VERSION.ebuild
#
# The package's build dependencies and source tarball must already be there.
. "$(dirname "$0")/lib.sh"
E=$1 JOBS=${JOBS:-$(nproc)}
[[ -f $E && $EUID != 0 ]] || { echo "usage (as a normal user): compare-package.sh FILE.ebuild"; exit 1; }
make -s -C "$ROOT/shim-c" || exit 1
W=$(mktemp -d /tmp/hemod-compare.XXXXXX) || exit 1
trap 'rm -rf "$W"' EXIT
PF=$(basename "$E" .ebuild) CAT=$(basename "$(dirname "$(dirname "$E")")")

# Same configuration as this system, plus hemod for this one package.
C=$W/config; mkdir -p "$C/etc"; cp -rL /etc/portage "$C/etc/portage" 2>/dev/null
rm -rf "$C/etc/portage/make.profile"; ln -s "$(readlink -f /etc/portage/make.profile)" "$C/etc/portage/make.profile"
mkdir -p "$C/etc/portage/env"; echo "source '$ROOT/portage/bashrc'" >> "$C/etc/portage/bashrc"
sed "s#=\"hemocc#=\"$BIN/hemocc#" "$ROOT/portage/env/hemod.conf" > "$C/etc/portage/env/hemod-test.conf"
printf 'CC="clang"\nCXX="clang++"\n' > "$C/etc/portage/env/clang-test.conf"
if [[ -d $C/etc/portage/package.env ]]; then PE=$C/etc/portage/package.env/zz-hemod-test; else PE=$C/etc/portage/package.env; fi

build() { # both builds use the same path, because it can end up in the files
	cp "$C/package.env.orig" "$PE" 2>/dev/null; echo "=$CAT/$PF $1-test.conf" >> "$PE"
	PORTAGE_CONFIGROOT=$C PORTAGE_TMPDIR=$W/tmp PORTAGE_USERNAME=$(id -un) PORTAGE_GRPNAME=$(id -gn) MAKEOPTS=-j$JOBS CCACHE_DISABLE=1 \
	FEATURES="-ccache -buildpkg -userpriv -usersandbox -network-sandbox -ipc-sandbox -pid-sandbox -userfetch -xattr -test" \
		ebuild "$E" clean install > "$W/$1.log" 2>&1 || { tail -40 "$W/$1.log"; echo "$1 build failed"; exit 1; }
	( cd "$W/tmp/portage/$CAT/$PF" && find work image -type f \( -path 'image/*' -o -name '*.o' -o -name '*.so*' \) -print0 | sort -z | xargs -0 sha256sum
	  # Static libraries also store timestamps, so compare what is in them.
	  find work -type f -name '*.a' -print | sort | while read -r a; do
		[[ $(head -c 7 "$a") == "!<arch>" ]] && echo "$( { ar t "$a"; ar p "$a"; } | sha256sum | cut -d' ' -f1)  $a"; done ) > "$W/$1.sums"
	grep -rlF "$BIN/hemocc++" --include=build.ninja --include=Makefile --include='*.cmake' "$W/tmp/portage/$CAT/$PF/work" | wc -l > "$W/$1.uses"
}
[[ -f $PE ]] && cp "$PE" "$C/package.env.orig"
mkdir "$W/tmp"; before=$(ls -d /dev/shm/hemod-* 2>/dev/null)
build clang; s1=$SECONDS; build hemod
echo "$CAT/$PF: $(grep -c '\.o$' "$W/hemod.sums") objects, $(grep -c ' image/' "$W/hemod.sums") installed files, ${s1}s and $((SECONDS - s1))s"
yes "built objects" test "$(grep -c '\.o$' "$W/hemod.sums")" -gt 0
yes "only the second build used hemocc++" test "$(cat "$W/clang.uses")" = 0 -a "$(cat "$W/hemod.uses")" -gt 0
d=$(diff "$W/clang.sums" "$W/hemod.sums" | grep '^[<>]' | awk '{print $3}' | sort -u)
is "every file is identical" "$(head -20 <<<"$d")" ""
is "nothing left in /dev/shm" "$(ls -d /dev/shm/hemod-* 2>/dev/null)" "$before"
finish
