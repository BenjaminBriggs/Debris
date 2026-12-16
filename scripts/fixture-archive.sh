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
# page's raw diagnostic JSON, for checking `debris-symbols symbolicate`: one
# arm64 thread, abort() in the kernel, called from fixtureCheck
# (fixture.c:9), which is inlined into fixtureEntry (fixture.c:13), called
# from main (fixture.c:18). The return address after the call to abort is
# the first byte of line 14, so only a lookup one byte back, with the
# inlined function, names the line that called abort.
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
#include <stdlib.h>

// Static, so the symbol is local: only the dSYM keeps it after strip.
static int fixtureHelper(int value) { return value * 2; }

// Always inlined, even at -O0, so the crash is in an inlined function.
static inline __attribute__((always_inline)) void fixtureCheck(int value) {
    if (value > 100) abort();
}

int fixtureEntry(int value) {
    fixtureCheck(value);
    return fixtureHelper(value) + 1;
}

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
  # The return address of the call in function $1 to $2, as an offset into
  # __TEXT: the instruction after the bl.
  return_address() {
    local address
    address=$(xcrun otool -tV -arch arm64 "$work/Fixture" | awk -v caller="$1:" -v callee="$2" '
      /^[^0-9]/ { inside = ($1 == caller); next }
      inside && $2 == "bl" && index($0, callee) { print $1; exit }')
    if [ -z "$address" ]; then
      echo "No call to $2 in $1" >&2
      exit 1
    fi
    echo $((16#$address + 4 - vmaddr))
  }
  entry_return=$(return_address _fixtureEntry _abort)
  main_return=$(return_address _main _fixtureEntry)
  # Looked up as it is, the return address must name another line, or the
  # crash can't tell a one-byte-back lookup from none.
  as_is=$(xcrun atos -o "$dsym/Contents/Resources/DWARF/Fixture" -arch arm64 -l "$vmaddr" \
    "$(printf '0x%x' $((vmaddr + entry_return)))")
  case "$as_is" in
    *fixtureCheck* | *fixture.c:9*)
      echo "The return address after abort() names the call itself ($as_is)," \
        "so the crash wouldn't test the one-byte-back lookup" >&2
      exit 1
      ;;
  esac
  cat >"$crash" <<EOF
{
  "kind": "crash",
  "signal": 6,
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
          { "depth": 0, "binaryUUID": "0F0F0F0F-0F0F-3F0F-8F0F-0F0F0F0F0F0F", "offsetIntoBinaryTextSegment": 4624 },
          { "depth": 1, "binaryUUID": "$uuid", "offsetIntoBinaryTextSegment": $entry_return },
          { "depth": 2, "binaryUUID": "$uuid", "offsetIntoBinaryTextSegment": $main_return }
        ]
      }
    ]
  }
}
EOF
  echo "Wrote $crash"
fi
