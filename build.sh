#!/bin/zsh
set -eu
cd "${0:A:h}"
mkdir -p .build EdgeSlide.app/Contents/MacOS
clang -Wall -O2 -c Touch.c -o .build/Touch.o
swiftc -O -import-objc-header Touch.h Gesture.swift main.swift .build/Touch.o -o EdgeSlide.app/Contents/MacOS/EdgeSlide
cp Info.plist EdgeSlide.app/Contents/

IDENTITY="${SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
    IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application:/ { print $2; exit }')"
fi
if [[ -z "$IDENTITY" ]]; then
    IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/ { print $2; exit }')"
fi
if [[ -z "$IDENTITY" ]]; then
    IDENTITY="-"
    echo "Note: No local signing certificate found; using ad-hoc signing (Accessibility permission will reset on rebuild)."
else
    echo "Signing with: $IDENTITY"
fi

codesign --force --sign "$IDENTITY" EdgeSlide.app
codesign --verify --strict EdgeSlide.app
