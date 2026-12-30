#!/bin/bash
# Tests compare-package.sh with a small package that goes wrong in different ways,
# only when it is built with hemod. Each has to be noticed. Takes about 20 seconds.
. "$(dirname "$0")/lib.sh"
[[ $EUID != 0 ]] || { echo "run this as a normal user"; exit 1; }
make -s -C "$ROOT/shim-c" && make -s -C "$ROOT/planner-blood" || exit 1
W=$(mktemp -d /tmp/hemod-tests.XXXXXX) || exit 1; trap 'rm -rf "$W"' EXIT; O=$W/overlay
mkdir -p "$O"/{metadata,profiles,test-hemod/cmp}
printf 'masters = gentoo\nthin-manifests = true\n' > "$O/metadata/layout.conf"; echo hemodtest > "$O/profiles/repo_name"; echo test-hemod > "$O/profiles/categories"
cat > "$O/test-hemod/cmp/cmp-1.ebuild" <<'B'
EAPI=8
DESCRIPTION="hemod test"
HOMEPAGE="https://example.org"
LICENSE="MIT"
SLOT="0"
KEYWORDS="amd64"
S=${WORKDIR}
inherit toolchain-funcs
bad() { [[ ${HEMODTEST} == "$1" && $(tc-getCXX) == *hemocc++* ]]; }
src_configure() {
	local f; mkdir b || die
	printf 'rule cxx\n  command = %s -O2 -fPIC -MD -MF $out.d -c $in -o $out\n  depfile = $out.d\n  deps = gcc\n' "$(tc-getCXX)" > b/build.ninja || die
	for f in a b c d e f; do
		printf '#include <vector>\n#include <cmath>\nint %s(std::vector<int> &v) { return v[2]; }\n' ${f} > ${f}.cpp || die
	done
	[[ ${HEMODTEST} != calls ]] || printf '#include <vector>\nstatic float fabs(float x) { return __builtin_fabsf(x); }\nbool f(short v) { return fabs((double)v) != 0; }\n' > f.cpp || die
	for f in a b c d e f; do echo "build ${f}.o: cxx ../${f}.cpp || stamp" >> b/build.ninja || die; done
	# a header that Ninja doesn't know about, behind a link that isn't relative
	mkdir real && ln -s "${WORKDIR}/real" gen && echo 'echo "// $1" > ../real/late.h; touch stamp' > gen.sh || die
	printf 'rule gen\n  command = sh ../gen.sh %s\nbuild stamp: gen\n' "$(bad reads && echo other || echo same)" >> b/build.ninja || die
	[[ ${HEMODTEST} != reads && ${HEMODTEST} != late ]] || sed -i '2a #if 1\n#include "gen/late.h"\n#endif' f.cpp || die
}
src_compile() {
	echo "variant: [${HEMOD_ENABLE}] [${CC}]"; ! bad key || local -x HOME=${T}/other
	ninja -C b || die
	! bad object || echo 'int a() { return 1; }' | clang++ -c -x c++ - -o b/a.o || die
	local id=0x1234; ! bad id || id=0x5678
	clang++ -shared -Wl,--build-id=${id} b/*.o -o b/libcmp.so || die
}
src_install() {
	insinto /usr/share/cmp; dolib.so b/libcmp.so
	[[ ${HEMODTEST} != both ]] && ! bad again || { touch a.cpp; ninja -C b || die; }
	echo "$(bad file)" > one; ! bad file || echo changed > one; doins one
	cp one 'a\x2db'; ! bad backslash || echo changed > 'a\x2db'; doins 'a\x2db'
	bad link && dosym /usr/share/cmp/two /usr/share/cmp/link || dosym /usr/share/cmp/one /usr/share/cmp/link
	! bad mode || fperms 0600 /usr/share/cmp/one
	! bad missing || rm "${ED}/usr/share/cmp/one" || die
	[[ ${HEMODTEST} != random ]] || { echo ${SRANDOM} > random; doins random; }
}
B
run() { mkdir -p "$W/$1"; HEMODTEST=$1 VERIFIED=$W/${2:-$1}/v JOBS=4 "$ROOT/tests/compare-package.sh" --record "$O/test-hemod/cmp/cmp-1.ebuild" > "$W/$1/log" 2>&1; echo $? > "$W/$1/rc"; }
run none # also fills Portage's metadata cache, so that the others don't race for it
cp -r "$W/none/v" "$W/old"; mkdir "$W/file"; cp -r "$W/old" "$W/file/v"
for n in key object id file backslash link mode missing random calls again both reads late; do run $n & done; wait
result() { echo "$(cat "$W/$1/rc") $(ls "$W/$1/v/test-hemod" 2>/dev/null | wc -l)"; }
noticed() { is "$1: fails, without a record" "$(result "$1")" "1 0"; has "... because of $1" "$(grep -A3 FAIL "$W/$1/log")" "$2"; }

# Each build must only have the settings of its own variant, even if this system has hemod on for the package.
variants() ( W=$W/env-$1 E=$O/test-hemod/cmp/cmp-1.ebuild JOBS=2; mkdir -p "$W/tmp"; package_config; rm -rf "$C/etc/portage/package.env"
	PE=$C/etc/portage/package.env own="=test-hemod/cmp-1 hemod-test.conf"
	if [[ $1 == dir ]]; then mkdir "$PE"; echo "$own" > "$PE/own"; PE+=/zz; else echo "$own" > "$PE"; cp "$PE" "$C/package.env.orig"; fi
	for v in clang hemod clang; do
		with $v clean compile > "$W/log" 2>&1; grep -o 'variant: .*' "$W/log" | sed "s#$BIN/##"; ! hemod_ran "$W/log" || echo "and it ran"
	done | paste -sd' '; rm -rf "$(readlink "$SHM")" )
for f in dir file; do is "package.env as a $f: hemod is only on for its own builds" "$(variants $f)" "variant: [] [clang] variant: [yes] [hemocc] and it ran variant: [] [clang]"; done

is "nothing wrong: passes, with a record" "$(result none)" "0 1"
r=$(cat "$W/old/test-hemod/cmp-1.txt"); has "the record: compiles" "$r" $'plan       6 of 6 C++ compiles can use a PCH (PCHs: 1, '; has "the record: PCHs that were used" "$r" "used       by 6 compiles"
has "the record: files" "$r" "installed  3 compared, 0 differ in the build ID, 0 in anything else"; has "the record: calls" "$r" "calls      6 compiles with a PCH, "
no "the record has no paths" grep -qE '/home|/tmp|/dev/shm' <<<"$r"
is "only a build ID: passes, with a record" "$(result id)" "0 1"; has "... that says so" "$(cat "$W/id/v/test-hemod/cmp-1.txt")" "installed  3 compared, 1 differ in the build ID, 0 in anything else"
is "compiled again while installing, but with Clang alone too: passes" "$(result both)" "0 1"
noticed again "installing compiles nothing that it doesn't compile with Clang alone"
is "a header that the build makes behind a link: passes" "$(result late)" "0 1"; has "... with its checksum" "$(grep ^made "$W/late/v/test-hemod/cmp-1.txt" | cut -d' ' -f8-)" "WORK/gen/late.h"
noticed reads "every compile with a PCH read the same files as without"
noticed key "every compile in the plan really used its PCH"
noticed object "work/b/a.o"
noticed file "image/usr/share/cmp/one"; no "... and the older record is gone" test -e "$W/file/v/test-hemod/cmp-1.txt"
noticed backslash 'image/usr/share/cmp/a\x2db'
noticed link "links and permissions of image/usr/share/cmp/link"
noticed mode "links and permissions of image/usr/share/cmp/one"
noticed missing "image/usr/share/cmp/one"
noticed calls "no function calls something else because of a PCH"; no "... which the files don't show" grep -q 'FAIL.*every file' "$W/calls/log"
noticed random "only a package that got a PCH and passed everything"
[[ $failed == 0 ]] || { mkdir -p "${HEMOD_TEST_LOGS:-/tmp/hemod-test-logs}"; for n in "$W"/*/log; do cp "$n" "${HEMOD_TEST_LOGS:-/tmp/hemod-test-logs}/cmp-$(basename "${n%/log}").log"; done; }
finish
