# Symbolication

Crash call stacks arrive as `binary name + UUID + offset`. Uploading
symbols is optional. With them, the dashboard names the function in each
frame (symbol-level only; file/line stays offline). Without them, it still
counts, groups and trends every crash, and frames read `binary + offset`.
Either way, `debris-symbols symbolicate` names a crash's frames on your
machine, with file and line, uploading nothing (see
[Symbolicate on your machine](#symbolicate-on-your-machine)).

Upload from the CI job that archives your app. Given the `.xcarchive`,
`debris-symbols` uploads every dSYM in it (the app's, and each embedded
framework's and extension's) under the version and build number in the
archive's `Info.plist`, the same ones MetricKit reports. Uploads
authenticate with the app's symbols key (`dbrs_…`), a CI secret separate
from the bundled ingest key, which cannot upload symbols. The first upload
for a version also stamps its release date on the dashboard.

## What leaves your machine

`debris-symbols` runs on your machine or CI runner, and sends your server
only what naming frames needs. Your dSYMs are never uploaded.

| In the archive | What is sent |
|---|---|
| `Info.plist` | The app version and build number. Not the bundle ID, team or signing identity. |
| Each dSYM | The binary's UUID and name, where its code ends, and the name and offset of every function in it, including private functions and code linked in from packages. Not its DWARF debug info: no source paths (which carry your user name), file names or line numbers. |
| `Products/` | Nothing. The app bundle, its provisioning profile and the files bundled in it are never read. |

None of it identifies your users; it's all build artifacts. Function names
are the part you might mind, since they can reveal internal or unreleased
work. Anyone with access to the dashboard sees them in stack traces, and
they're in the server's backups. To control that:

- **See what would be sent.** `debris-symbols MyApp.xcarchive --output
  symbols.json`, without `--upload`, writes exactly the payload and sends
  nothing.
- **Leave a binary out.** `--exclude Kit` (or `Kit.framework`, or
  `Kit.framework.dSYM`) skips that dSYM, such as a vendor's framework or an
  internal one. Repeat it for more. A name that matches nothing prints a
  warning rather than failing, so CI keeps working when a framework goes
  away.
- **Send nothing.** The rest of Debris works without symbols. To read a
  crash, download its JSON from the crash page and name its frames on your
  machine with `debris-symbols symbolicate` (see
  [Symbolicate on your machine](#symbolicate-on-your-machine)).

## GitHub Actions

```yaml
- name: Archive
  run: |
    xcodebuild archive -scheme MyApp -destination 'generic/platform=iOS' \
      -archivePath "$RUNNER_TEMP/MyApp.xcarchive"
- name: Upload symbols to Debris
  uses: BenjaminBriggs/Debris/upload-symbols@v0.3.0
  with:
    path: ${{ runner.temp }}/MyApp.xcarchive
    server-url: https://debris.example.com
    symbols-key: ${{ secrets.DEBRIS_SYMBOLS_KEY }}
```

The action runs on a macOS runner. It builds `debris-symbols` from its own
tag with the job's Xcode (a few seconds; nothing is downloaded). Pin the
release your app's `Debris` package is on, or its commit SHA. Its other
inputs:

- `exclude`: dSYMs to leave out, one name per line.
- `output`: also write the payload to a file; without `server-url`,
  nothing is sent. In a public repository, don't upload this file as an
  artifact: anyone who can see the workflow's runs can download it.
- `app-version` and `build-number`: override the archive's.
- `symbols-key`: defaults to `DEBRIS_SYMBOLS_KEY` in the environment.
- `path` also takes `.dSYM` bundles, one per line, with globs.

Add `continue-on-error: true` to the step if a failed upload shouldn't fail
the release.

## Xcode Cloud, fastlane and other CI

Elsewhere, build the CLI from a release tag in the same few seconds. Commit
this script, executable, as `ci/upload-symbols.sh` (say), with your server's
URL:

```sh
#!/bin/sh
# Uploads an Xcode archive's symbols to Debris:
#   ci/upload-symbols.sh path/to/MyApp.xcarchive
# Needs DEBRIS_SYMBOLS_KEY in the environment.
set -eu
debris=$(mktemp -d)
trap 'rm -rf "$debris"' EXIT
git clone --quiet --depth 1 --branch v0.3.0 https://github.com/BenjaminBriggs/Debris.git "$debris"
swift build --quiet -c release --package-path "$debris" --product debris-symbols
"$(swift build -c release --package-path "$debris" --show-bin-path)/debris-symbols" \
    "$1" --upload https://debris.example.com
```

**Xcode Cloud** runs `ci_scripts/ci_post_xcodebuild.sh` after every action.
Call the script after an archive, and add `DEBRIS_SYMBOLS_KEY` to the
workflow as a secret environment variable:

```sh
#!/bin/sh
set -eu
if [ "${CI_XCODEBUILD_ACTION:-}" = archive ] && [ -d "${CI_ARCHIVE_PATH:-}" ]; then
  "$CI_PRIMARY_REPOSITORY_PATH/ci/upload-symbols.sh" "$CI_ARCHIVE_PATH"
fi
```

**fastlane**, after `build_app` (`sh` runs in the `fastlane/` folder):

```ruby
build_app(scheme: "MyApp")
sh("../ci/upload-symbols.sh", lane_context[SharedValues::XCODEBUILD_ARCHIVE])
```

Any other CI runs the script with the archive its build wrote.

## The CLI

`debris-symbols` is a macOS command-line tool in this package: run it with
`swift run debris-symbols` in a checkout, or build it as the script above
does. It takes the archive and the server:

```sh
export DEBRIS_SYMBOLS_KEY=dbrs_…   # from your CI secret store
debris-symbols MyApp.xcarchive --upload https://debris.example.com
```

`--app-version` and `--build-number` override the archive's version and
build number. They're required when no input is an archive, such as when
passing `MyApp.xcarchive/dSYMs/*.dSYM` or an archive with no app in it.

An archive's `Products/` are never read. If you pass files yourself, pass
dSYMs, not the app's binaries: a release binary is stripped, and its map
would name every frame after an exported symbol like `main`. A stripped
input is refused with an error naming it; if a binary and its dSYM are both
passed, the dSYM is used. The key is read from `DEBRIS_SYMBOLS_KEY`
(`--api-key` is a fallback — a key on the command line shows up in `ps` on
shared runners and gets committed with build scripts). `--upload` must be
https; plain http is accepted for `localhost`, or with `--allow-insecure`.

`--output symbols.json` writes the payload instead of (or as well as)
uploading; `--exclude <name>` leaves a dSYM out; `--no-demangle` keeps
mangled names. Each architecture slice
becomes its own symbol map keyed by its Mach-O UUID, so device crashes match
the arm64 slice exactly. Large apps are uploaded in several gzip-compressed
requests of at most 8 MB of JSON each; network errors, 5xx and 429 are
retried with backoff. Re-uploading a UUID replaces its map — unless the
stored map has more symbols, in which case the server keeps it and the CLI
warns. Extraction shells out to `dwarfdump`, `otool`, `nm`, and
`swift demangle` — no dSYMs are parsed server-side.

## From an Xcode build phase

A Run Script phase on the app target can upload on every archive. List the
dSYM as an input file so the script runs after `dsymutil` (and is allowed to
read it under `ENABLE_USER_SCRIPT_SANDBOXING`):

- Input file: `$(DWARF_DSYM_FOLDER_PATH)/$(DWARF_DSYM_FILE_NAME)/Contents/Resources/DWARF/$(PRODUCT_NAME)`

```sh
if [ "$CONFIGURATION" = "Release" ]; then
  /path/to/debris-symbols \
    "$DWARF_DSYM_FOLDER_PATH/$DWARF_DSYM_FILE_NAME/Contents/Resources/DWARF/$PRODUCT_NAME" \
    --app-version "$MARKETING_VERSION" --build-number "$CURRENT_PROJECT_VERSION" \
    --upload https://debris.example.com --soft-fail
fi
```

Provide `DEBRIS_SYMBOLS_KEY` through the build environment (never in the
project file). `--soft-fail` turns every failure — a server blip, a machine
without the key — into a build warning and exit status 0, so symbol upload
can never fail a build. Without it, failures exit 1. A build phase only sees
its own target's dSYM, so prefer uploading the whole archive from CI, which
covers frameworks and extensions too.

## Symbolicate on your machine

`debris-symbols symbolicate` names a crash's frames from the build's dSYMs,
with file and line and any functions inlined into them, on your machine.
Nothing is uploaded, so it suits a team that keeps function names off the
server, and it gives file and line, which the dashboard never shows, to a
team that uploads. On the crash page, click **Download JSON**, then pass
the file and the archive of the build that crashed:

```console
$ debris-symbols symbolicate crash-4F1C….json MyApp.xcarchive
Thread 0 (attributed)
  MyApp + 0x58e0  closure #1 in closure #2 in closure #1 in ContentView.body.getter (ContentView.swift:61)
    MyApp + 0x56c4  specialized static ViewBuilder.buildBlock<each A>(_:) (<stdin>:0)
                    inlined into closure #2 in closure #1 in ContentView.body.getter (ContentView.swift:60)
      SwiftUICore + 0x126000
```

Frames match the dSYMs by binary UUID, and a frame in a binary you have no
dSYM for, such as a system framework, keeps its `binary + offset`. Keep
each release's archive, or at least its dSYMs: Xcode's Organizer keeps the
archives you make yourself, but a CI build's need storing somewhere private.
A dSYM from another build names nothing, and the command says so when a
binary in the crash was built differently. It fails if no frame matched.
`.dSYM` paths work in place of the archive, and `-` reads the JSON from
stdin, so the crash page's raw diagnostic JSON can be pasted in:
`pbpaste | debris-symbols symbolicate - MyApp.xcarchive`.

It runs Xcode's `atos -i`, looking up return addresses one byte early as
the dashboard does, so a frame names the line that made the call, not the
line after it. Code the compiler inlined is named as the function it came
from, followed by each function it was inlined into: in optimized code
that's often where the crash really is. A function inlined from a
framework that ships without source, like SwiftUI's `buildBlock` above,
has no file or line of its own, and shows `<stdin>:0`.
