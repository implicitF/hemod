# Shared by the test scripts.
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BIN=$ROOT/shim-c/build
passed=0 failed=0
ok() { passed=$((passed + 1)); printf '  ok    %s\n' "$1"; }
bad() { failed=$((failed + 1)); printf '  FAIL  %s\n' "$1"; [[ -z ${2-} ]] || printf '        %s\n' "$2"; }
is() { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1" "expected: $3 | got: $2"; fi; }
has() { if [[ $2 == *"$3"* ]]; then ok "$1"; else bad "$1" "expected to find: $3 | in: ${2:0:400}"; fi; }
yes() { local n=$1; shift; if "$@"; then ok "$n"; else bad "$n" "failed: $*"; fi; }
no() { local n=$1; shift; if "$@"; then bad "$n" "should have failed: $*"; else ok "$n"; fi; }
finish() { printf '%s: %d passed, %d failed\n' "$(basename "$0")" "$passed" "$failed"; [[ $failed == 0 ]]; }

# Makes a Portage configuration in $C and an overlay with small test packages in
# $O, both under $W: "on" uses hemod, "off" doesn't, and "own" has a package file
# that replaces hemod's cleanup.
scratch_portage() {
C=$W/config; O=$W/overlay
mkdir -p "$C"/etc/portage/{env,package.env,repos.conf} "$O"/{metadata,profiles,test-hemod/{on,off,own}}
ln -s "$(readlink -f /etc/portage/make.profile)" "$C/etc/portage/make.profile"
printf 'masters = gentoo\nthin-manifests = true\n' > "$O/metadata/layout.conf"; echo hemodtest > "$O/profiles/repo_name"; echo test-hemod > "$O/profiles/categories"
printf '[DEFAULT]\nmain-repo = gentoo\n[gentoo]\nlocation = %s\nauto-sync = no\n[hemodtest]\nlocation = %s\nauto-sync = no\n' "$(portageq get_repo_path / gentoo)" "$O" > "$C/etc/portage/repos.conf/r.conf"
{ # a user's bashrc that already has hooks
	echo 'pre_src_configure() { echo "user pre configure"; }; post_src_compile() { echo "user post compile"; }'
	echo "source '$ROOT/portage/bashrc'"
} > "$C/etc/portage/bashrc"
mkdir -p "$C/etc/portage/env/test-hemod"; echo 'post_src_compile() { echo "replaced"; }' > "$C/etc/portage/env/test-hemod/own"
sed "s#=\"hemocc#=\"$BIN/hemocc#" "$ROOT/portage/env/hemod.conf" > "$C/etc/portage/env/hemod.conf"
printf '=test-hemod/%s-1 hemod.conf\n' on own > "$C/etc/portage/package.env/hemod"
cat > "$O/test-hemod/on/on-1.ebuild" <<'B'
EAPI=8
DESCRIPTION="hemod test"
HOMEPAGE="https://example.org"
LICENSE="MIT"
SLOT="0"
KEYWORDS="amd64"
S=${WORKDIR}
inherit toolchain-funcs
src_configure() { tc-is-clang && echo "type=clang" || echo "type=other"; $(tc-getCXX) --version || die "compiler doesn't run"; }
src_compile() {
	echo "uid=${EUID} dir=[${HEMOD_DIR}] target=[$(readlink "${T}/hemod")]"
	readlink "${T}/hemod" > "${T}/target"; echo ${BASHPID} > "${T}/pid"; touch "${T}/started"
	echo 'int f() { return 1; }' > a.cpp; $(tc-getCXX) -c a.cpp -o a.o || die
	case ${HEMODTEST} in
		die) die "on purpose" ;;
		selfkill) kill -KILL ${BASHPID} ;;
		subshell) ( die "on purpose" ) ;;
		emake) printf 'all:\n\tfalse\n' > Makefile; emake ;;
		wait) for i in {1..300}; do [[ -e ${T}/go ]] && break; sleep 0.1; done ;;
	esac
}
src_install() {
	echo "install dir=[${HEMOD_DIR}] headers=$([[ -d ${T}/hemod-headers ]] && echo yes)"
	$(tc-getCXX) -c a.cpp -o b.o || die; insinto /usr/share/hemodtest; doins a.o
}
B
cp "$O/test-hemod/on/on-1.ebuild" "$O/test-hemod/off/off-1.ebuild"; cp "$O/test-hemod/on/on-1.ebuild" "$O/test-hemod/own/own-1.ebuild"
}
