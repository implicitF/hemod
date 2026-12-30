#!/bin/bash
# Times a package's compile and install phases together, one build at a time, in turns.
# Runs as a normal user in a scratch directory.
#
#     bench.sh [-v "VARIANT..."] [-r ROUNDS] [-o RESULTS.tsv] FILE.ebuild
#
# Variants, by default "clang hemod":
#   gcc    GCC without precompiled headers, as Gentoo builds packages
#   clang  Clang without precompiled headers
#   hemod  Clang with hemod
#   own    Clang with the package's own precompiled headers, which Gentoo turns off (CMake)
# JOBS sets the number of jobs, 32 by default.
#
# The time starts before hemod's hook for pre_src_compile and stops after src_install,
# so everything hemod adds to a build counts. The first round doesn't count, because it
# fills the disk cache. With -r 0 it is the only one, and does.
. "$(dirname "$0")/../../tests/lib.sh"
variants="clang hemod" ROUNDS=5 out=
while getopts v:r:o: o; do case $o in v) variants=$OPTARG ;; r) ROUNDS=$OPTARG ;; o) out=$OPTARG ;; *) exit 1 ;; esac; done
shift $((OPTIND - 1))
E=$1 JOBS=${JOBS:-32}
[[ " $variants " != *" hemod "* || " ${variants%%hemod*}" == *" clang "* ]] || { echo "hemod needs clang before it, for its record"; exit 1; }
[[ -f $E && $EUID != 0 ]] || { echo "usage (as a normal user): bench.sh [-v VARIANTS] [-r ROUNDS] [-o RESULTS.tsv] FILE.ebuild"; exit 1; }
make -s -C "$ROOT/shim-c" && make -s -C "$ROOT/planner-blood" || exit 1
W=$(mktemp -d /tmp/hemod-bench.XXXXXX) || exit 1
trap 'chmod -R u+w "$W" 2>/dev/null; rm -rf "$(readlink "$W/shm")" "$W"' EXIT
package_config; mkdir "$W/tmp"
printf 'CC="gcc"\nCXX="g++"\nHEMOD_ENABLE=""\n' > "$C/etc/portage/env/gcc-test.conf"
printf 'CC="clang"\nCXX="clang++"\nHEMOD_ENABLE=""\nMYCMAKEARGS="-DCMAKE_DISABLE_PRECOMPILE_HEADERS=OFF -DENABLE_PCH=ON"\n' > "$C/etc/portage/env/own-test.conf"
# hemod's hooks wrap these two: ours run first before the compile, and last after it.
sed -i "\$i pre_src_compile() { date +%s%N > '$W/start'; }; post_src_install() { date +%s%N > '$W/end'; }" "$C/etc/portage/bashrc"
B=$W/tmp/portage/$CAT/$PF
fail() { tail -20 "$W/log"; echo "$CAT/$PF: $1"; exit 1; }
for v in $variants; do # configure each once, then go back to that state for every round
	with "$v" clean configure > "$W/log" 2>&1 || fail "$v: configure failed"
	mv "$B" "$W/$v"
done
failed=0; for ((i = 0; i <= ROUNDS; i++)); do
	for v in $variants; do
		rm -rf "$B"; cp -a "$W/$v" "$B"; rm -f "$W/end" "$W/plan"
		if [[ $i$v == 0hemod ]]; then # needs a record, made from the first build with Clang alone
			write_record "$C/verified/$CAT/$PF.txt" || { cat "$W/draft/log"; echo "$CAT/$PF: no record"; exit 1; }
			[[ -e $C/verified/$CAT/$PF.txt ]] || { echo "$CAT/$PF: no compile can use a PCH, so hemod would do nothing"; exit 1; }
		fi
		load=$(cut -d' ' -f1 /proc/loadavg)
		with "$v" compile install > "$W/log" 2>&1 && [[ -s $W/end ]] || fail "$v: build failed"
		[[ $i$v != 0clang ]] || save_deps "$B"
		if [[ $v == hemod ]]; then # is this the time of what it says?
			cp "$B/temp/hemod-plan.log" "$W/plan" || fail "hemod: its planner didn't run"
			cp "$W/plan" "$W/last-plan"; ! grep '^  stale: ' "$W/plan" || fail "hemod: its record is stale"
			[[ $(< "$W/plan") == [1-9]* ]] || fail "hemod: no compile got a PCH"
			failed=$((failed + $(cat "$B/temp/hemod-failed.log" 2>/dev/null | wc -l))) # in all rounds
		else
			! hemod_ran "$W/log" || fail "$v: hemod was on"
		fi
		[[ $v != own ]] || grep -qlE 'cmake_pch' -r "$B/work" --include=build.ninja || fail "own: the package has no precompiled headers of its own"
		((i == 0 && ROUNDS > 0)) || echo $(( ($(< "$W/end") - $(< "$W/start")) / 1000000 )) >> "$W/$v.ms"
	done
done
median() { sort -n "$1" | awk '{ a[NR] = $1 } END { print (NR % 2 ? a[(NR + 1) / 2] : (a[NR / 2] + a[NR / 2 + 1]) / 2) }'; }
echo "$CAT/$PF at -j$JOBS, $ROUNDS rounds, load before the last build: $load"
base=$(median "$W/${variants%% *}.ms")
for v in $variants; do
	m=$(median "$W/$v.ms"); x=$(awk "BEGIN { printf \"%.2f\", $base / $m }")
	printf '  %-6s %7s ms  %sx  (%s)\n' "$v" "$m" "$x" "$(sort -n "$W/$v.ms" | paste -sd' ')"
	used=-; [[ $v != hemod ]] || used="$(cut -d' ' -f1-3 "$W/last-plan" | head -1), $failed repeated"
	[[ -z $out ]] || printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$CAT/$PF" "$JOBS" "$v" "$m" "$used" "$(paste -sd' ' "$W/$v.ms")" >> "$out"
done
[[ ! -e $W/last-plan ]] || head -1 "$W/last-plan" | sed 's/^/  /'
[[ ${failed:-0} == 0 ]] || echo "  repeated without the PCH: $failed"
