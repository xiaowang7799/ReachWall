#!/bin/sh
set -eu
cd "$(dirname "$0")"

if [ "$#" -eq 0 ]; then
    set -- rootless
elif [ "$#" -eq 1 ] && [ "$1" = all ]; then
    set -- rootful rootless roothide
fi

# Validate every scheme before starting a build.
for scheme in "$@"; do
    case "$scheme" in
        rootful|rootless|roothide) ;;
        *) printf 'Unknown scheme: %s\n' "$scheme" >&2; exit 2 ;;
    esac
done

: "${THEOS:?Set THEOS to a compatible Theos toolchain first}"
for scheme in "$@"; do
    package_scheme="$scheme"
    if [ "$scheme" = rootful ]; then package_scheme=""; fi
    # Roothide devices are arm64e-only. roothidepatch rewrites LC_LOAD_DYLIB
    # paths inside __TEXT; on a universal (fat) dylib this can invalidate the
    # arm64e slice's signature, so dyld refuses to dlopen the tweak and ElleKit
    # silently skips it. Force a thin arm64e build for that scheme. Passed on
    # the command line so Theos cannot override it from its own makefiles.
    if [ "$scheme" = roothide ]; then
        arch_setting="ARCHS=arm64e"
    else
        arch_setting="ARCHS=arm64 arm64e"
    fi
    printf '\nBuilding %s\n' "$scheme"
    make clean THEOS_PACKAGE_SCHEME="$package_scheme" "$arch_setting"
    make package THEOS_PACKAGE_SCHEME="$package_scheme" "$arch_setting"
done
