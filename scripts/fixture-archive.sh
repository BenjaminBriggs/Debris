#!/usr/bin/env bash
# Builds a small Xcode archive for the symbols CI checks, laid out as
# `xcodebuild archive` lays out an app's: Info.plist with the app's
# ApplicationProperties (com.example.demo, version 1.2.3, build 45),
# dSYMs/Fixture.app.dSYM, and the stripped binary under Products/, which
# debris-symbols must never read. The binary is universal (arm64 and
# x86_64), so the archive yields two symbol maps, one per slice, each
# with the local function _fixtureHelper.
#
# Given a second path, it also writes a crash in that build as the crash
# page's raw diagnostic JSON: one arm64 thread, fixtureHelper (fixture.c:4)
# called from fixtureEntry (fixture.c:6) called from main, for checking
# `debris-symbols symbolicate`.
#
#   scripts/fixture-archive.sh "$RUNNER_TEMP/Fixture.xcarchive" ["$RUNNER_TEMP/crash.json"]
#
# Needs Xcode's clang, dsymutil and strip.
set -euo pipefail

archive=${1:?usage: scripts/fixture-archive.sh <path.xcarchive> [<crash.json>]}
crash=${2:-}
case "$archive" in
  *.xcarchive) ;;
  *)
    echo "The archive path must end in .xcarchive: $archive" >&2
    exit 1
    ;;
esac
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cat >"$work/fixture.c" <<'EOF'
#include <stdio.h>

// Static, so the symbol is local: only the dSYM keeps it after strip.
static int fixtureHelper(int value) { return value * 2; }

int fixtureEntry(int value) { return fixtureHelper(value) + 1; }

int main(int argc, char **argv) {
    printf("%d\n", fixtureEntry(argc));
    return 0;
}
EOF
# Compile and link apart: dsymutil reads the DWARF from the object files,
# which a one-step clang deletes.
xcrun clang -g -O0 -arch arm64 -arch x86_64 -c "$work/fixture.c" -o "$work/fixture.o"
xcrun clang -arch arm64 -arch x86_64 "$work/fixture.o" -o "$work/Fixture"

rm -rf "$archive"
mkdir -p "$archive/dSYMs" "$archive/Products/Applications/Fixture.app"
xcrun dsymutil "$work/Fixture" -o "$archive/dSYMs/Fixture.app.dSYM"
xcrun strip -x "$work/Fixture" -o "$archive/Products/Applications/Fixture.app/Fixture"

cat >"$archive/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>ApplicationProperties</key>
	<dict>
		<key>ApplicationPath</key>
		<string>Applications/Fixture.app</string>
		<key>Architectures</key>
		<array>
			<string>arm64</string>
			<string>x86_64</string>
		</array>
		<key>CFBundleIdentifier</key>
		<string>com.example.demo</string>
		<key>CFBundleShortVersionString</key>
		<string>1.2.3</string>
		<key>CFBundleVersion</key>
		<string>45</string>
	</dict>
	<key>ArchiveVersion</key>
	<integer>2</integer>
	<key>Name</key>
	<string>Fixture</string>
	<key>SchemeName</key>
	<string>Fixture</string>
</dict>
</plist>
EOF
echo "Wrote $archive"

if [ -n "$crash" ]; then
  dsym="$archive/dSYMs/Fixture.app.dSYM"
  uuid=$(xcrun dwarfdump --uuid -arch arm64 "$dsym" | awk '{ print $2 }')
  vmaddr=$(xcrun otool -l -arch arm64 "$work/Fixture" |
    awk '$2 == "__TEXT" { getline; print $2; exit }')
  # A symbol's offset into __TEXT, plus a few bytes so the frame is inside
  # the function: the faulting address, then two return addresses.
  frame() {
    local address
    address=$(xcrun nm -arch arm64 --defined-only "$work/Fixture" | awk -v name="$1" '$3 == name { print $1 }')
    echo $((16#$address - vmaddr + $2))
  }
  cat >"$crash" <<EOF
{
  "kind": "crash",
  "signal": 5,
  "callStackTree": {
    "callStackPerThread": true,
    "binaryInfo": {
      "$uuid": { "name": "Fixture" },
      "0F0F0F0F-0F0F-3F0F-8F0F-0F0F0F0F0F0F": { "name": "libsystem_kernel.dylib" }
    },
    "threads": [
      {
        "threadAttributed": true,
        "frames": [
          { "depth": 0, "binaryUUID": "$uuid", "offsetIntoBinaryTextSegment": $(frame _fixtureHelper 8) },
          { "depth": 1, "binaryUUID": "$uuid", "offsetIntoBinaryTextSegment": $(frame _fixtureEntry 12) },
          { "depth": 2, "binaryUUID": "$uuid", "offsetIntoBinaryTextSegment": $(frame _main 16) },
          { "depth": 3, "binaryUUID": "0F0F0F0F-0F0F-3F0F-8F0F-0F0F0F0F0F0F", "offsetIntoBinaryTextSegment": 4624 }
        ]
      }
    ]
  }
}
EOF
  echo "Wrote $crash"
fi
