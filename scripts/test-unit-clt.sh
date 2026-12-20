#!/bin/bash
# Run Tests/BusinessBarTests with Command Line Tools only.
#
# `swift test` needs XCTest.framework, which ships only with full Xcode, so the
# unit-test target cannot even compile on a CLT-only machine (DEVELOPMENT.md).
# This script supplies the missing piece from the repo: Vendor/XCTestShim
# provides the XCTest API surface, a generated runner calls each test, and the
# result is a real pass/fail over the same test sources.
#
# Usage: scripts/test-unit-clt.sh [--filter SUBSTRING] [--keep]
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo"

# Private build directory, deliberately outside the repo. Two things break if
# this builds into .build: the gate aborts with "original app binary changed
# during coverage execution" when the objects it is instrumenting get
# rewritten, and scripts/run-coverage-scenarios.sh refuses to run when it finds
# more than one debug BusinessBar link file list. Kept between runs so the
# rebuild stays incremental.
build_root="${BUSINESSBAR_UNIT_BUILD_DIR:-${TMPDIR:-/tmp}/businessbar-unit-clt-build}"

filter=""
keep=no
while (($#)); do
    case "$1" in
        --filter) filter="${2:?--filter needs a value}"; shift 2 ;;
        --keep) keep=yes; shift ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

work="${TMPDIR:-/tmp}/businessbar-unit-clt"
rm -rf "$work"
mkdir -p "$work"

plugin_flags="$(bash scripts/swift-clt-plugins.sh flags)" || {
    echo "FAIL: CLT macro plugin discovery failed" >&2
    exit 1
}
build_flags=()
if [[ -n "$plugin_flags" ]]; then
    read -r _ _ _ plugin_path <<< "$plugin_flags"
    build_flags=(-Xswiftc -plugin-path -Xswiftc "$plugin_path")
fi

echo "== building BusinessBarCore (no coverage instrumentation)"
xcrun swift build --scratch-path "$build_root" ${build_flags[@]+"${build_flags[@]}"} > "$work/build.log" 2>&1 || {
    tail -25 "$work/build.log" >&2
    echo "FAIL: package build failed" >&2
    exit 1
}

core_object="$build_root/out/Products/Debug/BusinessBarCore.o"
if [[ ! -f "$core_object" ]]; then
    echo "FAIL: BusinessBarCore object not found at $core_object" >&2
    exit 1
fi

echo "== generating runner"
python3 scripts/generate-xctest-runner.py "$work/GeneratedTests.swift"

# main.swift is compiled in the same module as the shim, so it must not
# import XCTest: that module name only exists here as these same sources.
cat > "$work/main.swift" <<'MAIN'
import Foundation

let group = DispatchGroup()
group.enter()
Task { @MainActor in
    let result = await runRegisteredTests()
    print("")
    for failure in result.failures { print("FAIL: \(failure)") }
    print("RESULT: executed \(result.executed) test methods, \(result.failures.count) assertion failures")
    exit(result.failures.isEmpty ? 0 : 1)
    group.leave()
}
while group.wait(timeout: .now() + 0.05) == .timedOut {
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
}
MAIN

echo "== building the vendored XCTest module"
xcrun swiftc -emit-module -emit-library -static -O -swift-version 5 \
    -module-name XCTest \
    -emit-module-path "$work/XCTest.swiftmodule" \
    -o "$work/libXCTest.a" \
    "$repo/Vendor/XCTestShim/XCTest.swift" > "$work/xctest-build.log" 2>&1 || {
    grep -E "error:" "$work/xctest-build.log" | head -20 >&2
    echo "FAIL: vendored XCTest module build failed" >&2
    exit 1
}

sources=(
    "$repo/Tests/BusinessBarTests/"*.swift
    "$work/GeneratedTests.swift"
    "$work/main.swift"
)

echo "== compiling tests against the vendored XCTest module"
xcrun swiftc -O -swift-version 5 \
    -module-name BusinessBarUnitTests \
    -I "$work" \
    -I "$build_root/out/Products/Debug" \
    -o "$work/unit-tests" \
    "${sources[@]}" \
    "$work/libXCTest.a" \
    "$core_object" > "$work/compile.log" 2>&1 || {
    grep -E "error:" "$work/compile.log" | head -20 >&2
    echo "FAIL: test compilation failed (full log: $work/compile.log)" >&2
    exit 1
}

echo "== running"
if [[ -n "$filter" ]]; then
    # Filtering happens at run time over the generated calls; a filtered build
    # keeps every test compiled but only runs the matches.
    BUSINESSBAR_UNIT_FILTER="$filter" "$work/unit-tests"
else
    "$work/unit-tests"
fi
status=$?

if [[ "$keep" == no ]]; then
    rm -rf "$work"
else
    echo "kept: $work"
fi
exit $status
