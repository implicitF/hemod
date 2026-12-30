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
make -s -C "$ROOT/shim-c" && make -s -C "$ROOT/planner-blood" || exit 1
W=$(mktemp -d /tmp/hemod-compare.XXXXXX) || exit 1
trap 'rm -rf "$(readlink "$W/shm")" "$W"' EXIT
package_config

build() {
	with "$1" clean install > "$W/$1.log" 2>&1 || { tail -40 "$W/$1.log"; echo "$1 build failed"; exit 1; }
	( cd "$W/tmp/portage/$CAT/$PF" && find work image -type f \( -path 'image/*' -o -name '*.o' -o -name '*.so*' \) -print0 | sort -z | xargs -0 sha256sum
	  # Static libraries also store timestamps, so compare what is in them.
	  find work -type f -name '*.a' -print | sort | while read -r a; do
		[[ $(head -c 7 "$a") == "!<arch>" ]] && echo "$( { ar t "$a"; ar p "$a"; } | sha256sum | cut -d' ' -f1)  $a"; done ) > "$W/$1.sums"
	cp "$W/tmp/portage/$CAT/$PF/temp/hemod-plan.log" "$W/plan" 2>/dev/null; cp "$W/tmp/portage/$CAT/$PF/temp/hemod-failed.log" "$W/failed" 2>/dev/null
	grep -rlF "$BIN/hemocc++" --include=build.ninja --include=Makefile --include='*.cmake' "$W/tmp/portage/$CAT/$PF/work" | wc -l > "$W/$1.uses"
}
mkdir "$W/tmp"
build clang; s1=$SECONDS; build hemod
echo "$CAT/$PF: $(grep -c '\.o$' "$W/hemod.sums") objects, $(grep -c ' image/' "$W/hemod.sums") installed files, ${s1}s and $((SECONDS - s1))s"
[[ ! -s $W/plan ]] || { cut -c1-300 "$W/plan"; no "no compile had to be repeated" test -s "$W/failed"; }
yes "built objects" test "$(grep -c '\.o$' "$W/hemod.sums")" -gt 0
yes "only the second build used hemocc++" test "$(cat "$W/clang.uses")" = 0 -a "$(cat "$W/hemod.uses")" -gt 0
differ() { diff "$W/clang.sums" "$W/$1.sums" | grep '^[<>]' | awk '{print $3}' | sort -u; }
d=$(differ hemod)
if [[ $d ]]; then # some files hold the time they were built, so see what differs without hemod too
	cp "$W/clang.sums" "$W/first.sums"; build clang; cp "$W/clang.sums" "$W/again.sums"; mv "$W/first.sums" "$W/clang.sums"
	again=$(differ again); echo "  different in two builds with Clang alone: $(tr '\n' ' ' <<<"$again")"
	d=$(comm -23 <(echo "$d") <(echo "$again"))
fi
is "every file is identical${again:+, apart from those}" "$(head -20 <<<"$d")" ""
is "nothing is compiled again while installing" "$(sed '1,/^>>> Install/d' "$W/hemod.log" | grep -c "hemocc.* -c ")" 0
is "nothing left in /dev/shm" "$(ls "$SHM/")" ""
finish
