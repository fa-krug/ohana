#!/bin/sh
# Xcode Cloud, after the clone: the project is generated, not committed, so XcodeGen makes it
# here (ci_scripts sits next to where Ohana.xcodeproj will be).
#
# XcodeGen comes as the release's own build from GitHub, pinned, not through Homebrew: brew's
# auto-update and its download cache on the build machines failed the build now and then
# ("No such file or directory @ rb_file_s_rename … .incomplete"). Homebrew stays the fallback.
set -eu

XCODEGEN_VERSION=2.49.1
cd "$CI_PRIMARY_REPOSITORY_PATH/apple"

tools="${CI_DERIVED_DATA_PATH:-$TMPDIR}/xcodegen-$XCODEGEN_VERSION"
xcodegen="$tools/xcodegen/bin/xcodegen"

fetch() {
    rm -rf "$tools" && mkdir -p "$tools"
    curl -fsSL --retry 4 --retry-delay 5 --retry-all-errors -o "$tools/xcodegen.zip" \
        "https://github.com/yonaskolb/XcodeGen/releases/download/$XCODEGEN_VERSION/xcodegen.zip" &&
        unzip -q "$tools/xcodegen.zip" -d "$tools" &&
        "$xcodegen" --version
}

if ! fetch; then
    echo "XcodeGen's release couldn't be fetched; trying Homebrew" >&2
    export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_ENV_HINTS=1
    for attempt in 1 2 3; do
        # A half-finished download left in the cache is what broke it before.
        rm -f "$(brew --cache)"/downloads/*xcodegen*.incomplete 2>/dev/null || true
        if brew install xcodegen; then break; fi
        [ "$attempt" = 3 ] && exit 1
        sleep $((attempt * 10))
    done
    xcodegen=xcodegen
fi

"$xcodegen" generate
