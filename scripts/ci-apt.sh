#!/usr/bin/env bash
# Install Ubuntu packages on a CI runner: scripts/ci-apt.sh PACKAGE[=VERSION]...
# A mirror sometimes stops answering in the middle. The tag run of v0.15.0 waited
# there until its job ran out of time. So the download has a limit and is tried
# again. The installation has no limit, because it must not be interrupted.
set -euo pipefail

(( $# > 0 )) || { echo "usage: ci-apt.sh PACKAGE[=VERSION]..." >&2; exit 2; }
for attempt in 1 2 3; do
    # shellcheck disable=SC2016 # sh expands "$@", not this script
    if sudo timeout --kill-after=10 150 sh -c \
        'apt-get update && apt-get install --download-only --no-install-recommends -y "$@"' sh "$@"; then
        exec sudo apt-get install --no-install-recommends -y "$@"
    fi
    echo "ci-apt.sh: download attempt $attempt failed" >&2
done
exit 1
