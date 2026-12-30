#!/bin/bash
# Tests hemocc, hemocc++ and hemod-key on their own. Needs clang. Takes a few seconds.
. "$(dirname "$0")/lib.sh"
make -s -C "$ROOT/shim-c" || exit 1
W=$(mktemp -d) && trap 'rm -rf "$W"' EXIT && cd "$W" || exit 1

cat > show.c <<'C'
#include <stdio.h>
extern char **environ;
int main(int c, char **v) { for (int i = 0; i < c; i++) printf("[%s]", v[i]); puts("");
	for (char **e = environ; *e; e++) puts(*e); return 42; }
C
cat > spawn.c <<'C'
#include <spawn.h>
#include <stdio.h>
#include <sys/wait.h>
#include <time.h>
extern char **environ;
int main(int c, char **v) { struct timespec a, b; pid_t p; (void)c; clock_gettime(CLOCK_MONOTONIC, &a);
	for (int i = 0; i < 2000; i++) { if (posix_spawn(&p, v[1], 0, 0, v + 1, environ)) return 1; waitpid(p, 0, 0); }
	clock_gettime(CLOCK_MONOTONIC, &b);
	printf("%ld\n", ((b.tv_sec - a.tv_sec) * 1000000000L + b.tv_nsec - a.tv_nsec) / 2000 / 1000); }
C
echo 'int main(void) { return 0; }' > nop.c
cc -o show show.c && cc -o spawn spawn.c && cc -O2 -o nop nop.c || exit 1
mkdir p1 p2 && cp show p1/clang++ && cp show p1/clang && cp show p2/clang++ && cp show p2/other

echo "wrapper"
unset HEMOD_REAL_CC HEMOD_REAL_CXX CPATH CPLUS_INCLUDE_PATH CLANG_NO_DEFAULT_CONFIG SOURCE_DATE_EPOCH CCC_OVERRIDE_OPTIONS
run() { PATH=$W/p1:$W/p2:$PATH "$@" 2>&1 | head -1; }
is "hemocc++ runs clang++ with the same arguments" "$(run "$BIN/hemocc++" -c 'a b.cpp' '' '-DX="q r"' '*')" '[clang++][-c][a b.cpp][][-DX="q r"][*]'
is "hemocc runs clang" "$(run "$BIN/hemocc" x)" '[clang][x]'
is "HEMOD_REAL_CXX as a name" "$(HEMOD_REAL_CXX=other run "$BIN/hemocc++" x)" '[other][x]'
is "HEMOD_REAL_CXX as a path" "$(HEMOD_REAL_CXX=$W/p2/other run "$BIN/hemocc++" x)" "[$W/p2/other][x]"
is "HEMOD_REAL_CC doesn't affect C++" "$(HEMOD_REAL_CC=other run "$BIN/hemocc++" x)" '[clang++][x]'
PATH=$W/p1:$PATH "$BIN/hemocc++" >/dev/null; is "exit status is passed on" $? 42
is "environment is unchanged" "$(env -i A=1 "PATH=$W/p1" B=2 "$BIN/hemocc++" | tail -n +2 | tr '\n' ' ')" "A=1 PATH=$W/p1 B=2 "
out=$(HEMOD_REAL_CXX=missing-compiler "$BIN/hemocc++" -c a.cpp 2>&1); rc=$?
is "missing compiler: exit status" $rc 1
has "missing compiler: clear message" "$out" 'can'\''t find the real compiler "missing-compiler" in PATH; set HEMOD_REAL_CXX'
has "a path that doesn't exist" "$(HEMOD_REAL_CXX=/nope/clang++ "$BIN/hemocc++" 2>&1)" "is set to /nope/clang++, which isn't a program"
mkdir self && ln -s "$BIN/hemocc" self/clang++
is "skips itself in PATH, so it can't loop" "$(PATH=$W/self:$W/p1:$PATH timeout 5 "$BIN/hemocc++" x | head -1)" '[clang++][x]'
has "refuses a path to itself" "$(HEMOD_REAL_CXX=$W/self/clang++ timeout 5 "$BIN/hemocc++" 2>&1)" "points back to"

cp "$BIN/hemocc" self2 && mkdir c1 c2 && cp self2 c1/clang++ && cp self2 c2/clang++
has "copies of itself named clang++ can't loop" "$(PATH=$W/c1:$W/c2:$PATH timeout 5 "$BIN/hemocc++" 2>&1)" 'called as "clang++"'
ln -s "$BIN/hemocc" hemocc++-23; has "refuses names it doesn't support" "$(./hemocc++-23 2>&1)" 'called as "hemocc++-23"'
has "refuses a compiler with options" "$(HEMOD_REAL_CXX='clang++ -m32' "$BIN/hemocc++" 2>&1)" "can't find the real compiler"
yes "builds with the user's own CPPFLAGS" make -s -C "$ROOT/shim-c" B="$W/b" CPPFLAGS=-DX

echo "real compiler"
printf '#include <vector>\nint f(int n) { return (int)std::vector<int>(n).size(); }\n' > a.cpp; echo 'int g(void) { return 1; }' > b.c
for f in "-O2" "-O2 -g" "-O0 -fPIC"; do
	clang++ $f -c a.cpp -o a.o && mv a.o plain.o && "$BIN/hemocc++" $f -c a.cpp -o a.o
	yes "same C++ object with $f" cmp -s plain.o a.o
done
clang -O2 -c b.c -o b.o && mv b.o plain.o && "$BIN/hemocc" -O2 -c b.c -o b.o; yes "same C object" cmp -s plain.o b.o
is "source on standard input" "$(echo 'int x = __cplusplus > 0;' | "$BIN/hemocc++" -E -P -x c++ - )" "int x = $(clang++ -dM -E -x c++ /dev/null | awk '/__cplusplus/{print $3}') > 0;"
if [[ -e /usr/lib/ccache/bin/clang++ ]]; then
	export CCACHE_DIR=$W/ccache; unset CCACHE_DISABLE; hits() { ccache --print-stats | awk '/^direct_cache_hit|^preprocessed_cache_hit/{s+=$2} END{print s+0}'; }
	PATH=/usr/lib/ccache/bin:$PATH clang++ -O2 -c a.cpp -o c1.o; before=$(hits)
	PATH=/usr/lib/ccache/bin:$PATH "$BIN/hemocc++" -O2 -c a.cpp -o c1.o
	is "ccache: hemocc++ reuses what clang++ stored" "$before $(hits)" "0 1"
fi
# The best of three rounds, so that a busy machine doesn't make this fail.
best() { for _ in 1 2 3; do "$@"; done | sort -n | head -1; }
direct=$(best ./spawn "$W/nop"); wrapped=$(HEMOD_REAL_CXX=$W/nop best ./spawn "$BIN/hemocc++")
echo "        extra time per call: $((wrapped - direct)) microseconds"
yes "extra time per call is under 1 ms" test $((wrapped - direct)) -lt 1000

echo "key"
key() { "$BIN/hemod-key" -- "$@"; }
k=$(key hemocc++ -O2 -DA=1 -Iinc -c x.cpp -o x.o); K=${k%%$'\t'*}
is "matches the documented format" "$K" "$(printf '%s\0' hemod-key-1 "$(pwd -P)" CPATH CPLUS_INCLUDE_PATH CLANG_NO_DEFAULT_CONFIG "HOME=$HOME" SOURCE_DATE_EPOCH HEMOD_REAL_CXX -O2 -DA=1 -Iinc | sha256sum | cut -d' ' -f1)"
is "prints the source as written" "${k#*$'\t'}" x.cpp
long=$(printf 'x%.0s' {1..500}); is "arguments longer than a hash block" "$(key hemocc++ -c "-D$long" x.cpp | cut -f1)" "$(printf '%s\0' hemod-key-1 "$(pwd -P)" CPATH CPLUS_INCLUDE_PATH CLANG_NO_DEFAULT_CONFIG "HOME=$HOME" SOURCE_DATE_EPOCH HEMOD_REAL_CXX "-D$long" | sha256sum | cut -d' ' -f1)"
same() { local n=$1; shift; is "same key: $n" "$(key "$@" | cut -f1)" "$K"; }
same "another source and output" hemocc++ -O2 -DA=1 -Iinc -c other/y.cc -o y.o
same "dependency options" hemocc++ -O2 -DA=1 -Iinc -MD -MMD -MP -MT x.o -MQ x.o -MF x.d -o x.o -c x.cpp
same "called through the wrapper" /usr/bin/hemocc++ -O2 -DA=1 -Iinc -o x.o -c x.cpp
differs() { local n=$1 r; shift; r=$("$@" | cut -f1); if [[ ${#r} == 64 && $r != "$K" ]]; then ok "different key: $n"; else bad "different key: $n" "got: $r"; fi; }
differs "extra macro" key hemocc++ -O2 -DA=1 -DB -Iinc -c x.cpp
differs "macro value" key hemocc++ -O2 -DA=2 -Iinc -c x.cpp
differs "missing macro" key hemocc++ -O2 -Iinc -c x.cpp
differs "option order" key hemocc++ -O2 -Iinc -DA=1 -c x.cpp
differs "include path" key hemocc++ -O2 -DA=1 -Iinc2 -c x.cpp
differs "hardening macro" key hemocc++ -O2 -DA=1 -Iinc -D_GLIBCXX_ASSERTIONS -c x.cpp
differs "split differently" key hemocc++ -O2 -D A=1 -Iinc -c x.cpp
differs "working directory" "$BIN/hemod-key" -C / -- hemocc++ -O2 -DA=1 -Iinc -c x.cpp
differs "CPATH" env CPATH=/x "$BIN/hemod-key" -- hemocc++ -O2 -DA=1 -Iinc -c x.cpp
differs "CPATH set but empty" env CPATH= "$BIN/hemod-key" -- hemocc++ -O2 -DA=1 -Iinc -c x.cpp
differs "CPLUS_INCLUDE_PATH" env CPLUS_INCLUDE_PATH=/x "$BIN/hemod-key" -- hemocc++ -O2 -DA=1 -Iinc -c x.cpp
mkdir real && ln -s real link
is "a link to the working directory gives the same key" "$("$BIN/hemod-key" -C link -- hemocc++ -c x.cpp)" "$("$BIN/hemod-key" -C real -- hemocc++ -c x.cpp)"
for v in CLANG_NO_DEFAULT_CONFIG SOURCE_DATE_EPOCH HOME HEMOD_REAL_CXX; do
	differs "$v" env "$v=1" "$BIN/hemod-key" -- hemocc++ -O2 -DA=1 -Iinc -c x.cpp
done
refused() { local r=$1; shift; is "refused: $*" "$(key "$@")" "-"$'\t'"$r"; }
refused "not called as hemocc++" clang++ -c x.cpp
refused "not called as hemocc++" hemocc -c x.cpp
refused "not a C++ source file" hemocc++ -c x.c
refused "not a C++ source file" hemocc++ -c x.S
refused "more than one input file" hemocc++ -c x.cpp y.cpp
refused "not a plain compile to an object file" hemocc++ x.cpp -o x
refused "not a plain compile to an object file" hemocc++ -O2 -c
refused "an option is missing its value" hemocc++ -c x.cpp -o
refused "an option is missing its value" hemocc++ -c x.cpp -D
# Anything not on the list, including every known way around the safety rules.
for o in -E -S -M -MM -x - -- -### -emit-llvm -emit-ast --preprocess --assemble --precompile --analyze -Wp,-E \
	-include -includeconf.h --include=conf.h -imacros -Wp,-include,conf.h -Wp,-DA,-include,conf.h -Wp,-D -Wp,-DA,-U -Wp,-imacros,conf.h \
	-include-pch -emit-pch -fpch-codegen -Xclang -Xclang=-include --config=p.cfg --config-user-dir=x --no-default-config -mcpu=help -mtune=help -frounding-math -ftrapping-math \
	-fmodules -fmodule-file=x -fcxx-modules -fprebuilt-module-path=. -fsyntax-only -fplugin=x.so -fsanitize-ignorelist=x \
	-fprofile-use=x -save-temps --save-temps -save-temps=obj -no-integrated-cpp -mllvm -ObjC++ -ox.o -MFx.d -B/x --made-up; do
	is "refused: $o" "$(key hemocc++ -O2 "$o" -c x.cpp)" "-"$'\t'"has an option hemod doesn't know to be safe: $o"
done
for o in @x.modmap "-o @x" "-MF @x" "-MT @x" "-I @x" "-D @x" -I@x -D@x --sysroot=@x; do
	is "refused: $o" "$(key hemocc++ -O2 $o -c x.cpp)" "-"$'\t'"reads options from a file: ${o##* }"
done
is "refused: a line break in the file name" "$(key hemocc++ -c $'x\n0000\ty.cpp')" "-"$'\t'"a tab or line break in the file name"
is "refused: a tab in the file name" "$(key hemocc++ -c $'x\ty.cpp')" "-"$'\t'"a tab or line break in the file name"
is "a line break in an option still gives one line" "$(key hemocc++ $'-fbad\nKEY\tevil.cpp' -c t.cpp)" "-"$'\t'"has an option hemod doesn't know to be safe: -fbad?KEY?evil.cpp"
is "refused: CCC_OVERRIDE_OPTIONS" "$(CCC_OVERRIDE_OPTIONS='+-DX' key hemocc++ -c x.cpp)" "-"$'\t'"CCC_OVERRIDE_OPTIONS is set"
accepted() { local r; r=$(key "$@"); if [[ $r == ????????????????????????????????????????????????????????????????$'\t'* ]]; then ok "accepted: ${*:0:60}"; else bad "accepted: $*" "$r"; fi; }
# The real flags of kde-frameworks/kwidgetsaddons on this kind of system.
accepted hemocc++ -DKF6WidgetsAddons_EXPORTS -DQT_DEPRECATED_WARNINGS_SINCE=0x70000 -I/b/src -isystem /usr/include/qt6 -DQT_NO_DEBUG \
	-march=znver5 -mno-rdseed -mshstk -O2 -pipe -fno-operator-names -fno-exceptions -Wno-gnu-zero-variadic-macro-arguments -Wall \
	-Werror=undef -Wdate-time -pedantic -fdiagnostics-color=always -std=c++20 -fPIC -fvisibility=hidden -fvisibility-inlines-hidden \
	-fno-direct-access-external-data -MD -MT a.o -MF a.d -o a.o -c /s/a.cpp
accepted hemocc++ -fno-rounding-math -mno-rtm -DMAIL=me@example.org -mfpmath=sse -fpermissive -g -ggdb3 -Wp,-D_FORTIFY_SOURCE=3,-UX -flto=thin -fstack-protector-strong -pthread -D_GLIBCXX_ASSERTIONS -c a.cc
# Every listed option must be one Clang knows. A typo here would only cost speed, but should not go unnoticed.
yes "options that take a value agree with Clang" test -z "$(touch value.cpp real.cpp; for o in -D -U -I -isystem -iquote -idirafter; do
	clang++ -### -c "$o" value.cpp real.cpp 2>&1 | grep '"-main-file-name" "value.cpp"'; done)"
finish
