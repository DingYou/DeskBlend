#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
if [ "$#" -eq 0 ]; then exec sh Scripts/package-login.sh --app; fi
if [ "$#" -eq 1 ] && [ "$1" = --adhoc ]; then exec sh Scripts/package-login.sh --adhoc; fi
if [ "$#" -eq 2 ] && [ "$1" = --prepare-github ]; then exec sh Scripts/package-login.sh "$@"; fi
echo "Usage: sh Scripts/package.sh [--adhoc | --prepare-github CERT_SHA256]" >&2
exit 64
