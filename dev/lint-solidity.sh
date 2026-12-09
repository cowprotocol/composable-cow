#!/usr/bin/env bash
set -euo pipefail

if (( $# == 0 )); then
    echo "Usage: $0 FILE.sol ..." >&2
    exit 2
fi

forge fmt --check "$@"
dev/node_modules/.bin/solhint --disc --max-warnings 0 "$@"
