#!/bin/zsh
set -euo pipefail

cd "${0:A:h:h}"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
test_temp_parent="${TMPDIR:-/tmp}"
test_scratch="$(mktemp -d "${test_temp_parent%/}/filicon-swift-tests.XXXXXXXX")"
trap '/bin/rm -rf -- "$test_scratch"' EXIT
export FILICON_TEST_SCRATCH_DIR="$test_scratch"

/usr/bin/xcrun swift test --force-resolved-versions "$@"
