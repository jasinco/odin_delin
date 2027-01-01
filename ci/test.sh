#!/usr/bin/env bash
# The checks that CI runs. They also work locally:
#
#   ci/test.sh                 all of them
#   ci/test.sh tests targets   only these
#
# ODIN is the compiler to use, by default the one that mise.toml names.
# CONFORMANCE is a checkout of the delin repo, by default one is downloaded.
set -euo pipefail
cd "$(dirname "$0")/.."

# The suite for DeLiN 0.1.0, tag spec-v0.1.0.
DELIN_REPO=https://github.com/delin-lang/delin
DELIN_COMMIT=8f66422b091e0a9552988ade95d578e49a368063

TARGETS=(
	linux_amd64 linux_arm64 linux_i386 windows_amd64 darwin_arm64 freebsd_amd64
	js_wasm32 wasi_wasm32
	freestanding_wasm32 freestanding_amd64_sysv freestanding_amd64_win64 freestanding_arm64
)

if [ -n "${ODIN:-}" ]; then odin=("$ODIN")
elif command -v mise >/dev/null; then odin=(mise exec -- odin)
else odin=(odin)
fi

# A relative path, since Git Bash on Windows doesn't translate one after -out:
out=build
mkdir -p "$out"

run() {
	echo "+ $*"
	"$@"
}

# In every optimization mode: the AVX2 scanner is off in the first two.
tests() {
	for mode in none minimal size speed aggressive; do
		run "${odin[@]}" test . -vet -o:$mode -out:$out/test_$mode.exe
	done
}

sanitize() {
	run "${odin[@]}" test . -o:speed -sanitize:address -out:$out/asan.exe
}

fuzz() {
	run "${odin[@]}" test . -o:speed -define:FUZZ_ROUNDS="${FUZZ_ROUNDS:-2000000}" -out:$out/fuzz.exe
}

conformance() {
	local suite=${CONFORMANCE:-$out/delin}
	if [ -z "${CONFORMANCE:-}" ]; then
		[ -d "$suite/.git" ] || git init -q "$suite"
		git -C "$suite" fetch -q --depth 1 "$DELIN_REPO" "$DELIN_COMMIT"
		git -C "$suite" checkout -q "$DELIN_COMMIT"
	fi
	run "${odin[@]}" build to_json -vet -o:speed -out:$out/to_json.exe
	run node "$suite/conformance/runner.mjs" --decoder "$PWD/$out/to_json.exe"
}

# Only compiles, and doesn't link or run.
targets() {
	for target in "${TARGETS[@]}"; do
		run "${odin[@]}" build ci/import -vet -o:speed -target:$target -build-mode:obj -no-entry-point -out:$out/$target.o
	done
	run "${odin[@]}" build bench -vet -o:speed -out:$out/bench.exe
}

[ $# -gt 0 ] || set -- tests sanitize fuzz conformance targets
for check in "$@"; do
	case $check in
	tests | sanitize | fuzz | conformance | targets) $check ;;
	*) echo "unknown check: $check" >&2; exit 2 ;;
	esac
done
