# Disk Capacity Monitor

A small macOS menu-bar app that shows the available space on a selected drive and
offers one-click cleanup shortcuts useful on a developer machine.

## Features

- **Menu-bar readout** of free space on the selected volume, in human-readable units
  with one decimal of precision (e.g. `35.4GB`, `200.2MB`).
- **Low-space warning**: the text turns red and a ⚠︎ glyph appears when free space drops
  below a threshold (default **2%** of total).
- **Multiple volumes**: the dropdown lists every mounted volume with its free/total
  space; pick which one is shown in the menu bar. Defaults to the system disk (`/`).
  The choice is remembered between launches.
- **Periodic refresh** every 20–60s (default 30s) while awake; the timer pauses on
  system sleep and refreshes again on wake. A manual **Refresh Now** is also available.
- **Free Up Space** shortcuts:
  - **Delete Derived Data…** — clears Xcode's Derived Data (reads
    `IDECustomDerivedDataLocation`, falling back to the default path). *Confirms first.*
  - **Prune Outdated Device Symbols** — removes superseded folders in
    `~/Library/Developer/Xcode/iOS DeviceSupport` (and tvOS/watchOS), keeping the newest
    OS version per device.
  - **Reset Simulators…** — opens a dialog listing simulators whose container exceeds a
    size threshold (default 50 MB), each with a checkbox; reset only the ones you select.
  - **Clean Dead Simulator Caches** — removes the contents of each simulator's
    `data/Library/Caches/com.apple.containermanagerd/Dead` directory (orphaned app
    containers left behind by `containermanagerd` after uninstalls); the `Dead` directory
    itself is preserved.
  - **Git cleanup** — choose one or more Git checkout folders, review a preview, and
    confirm a single cleanup. Linked worktrees sharing storage are processed once.
    It can remove inactive local feature branches that Git proves fully merged into
    the locally known default remote branch, prune remotely verified Git LFS cache
    objects, and run normal Git maintenance when temporary disk space permits.
    Checked-out branches, primary/release/backup branches, tags, remote branches,
    existing worktrees, and working files are preserved. Squash/rebase PR merges
    are not inferred; those branches stay for manual review.
- **Settings** for units (decimal/binary), warning threshold, refresh interval, and the
  simulator size threshold.

## Build & run

Requires macOS 14+ and a recent Swift toolchain.

```sh
swift build   # compile
swift test    # run unit tests
swift run     # launch (appears in the menu bar; no Dock icon)
```

The app runs as an accessory (no Dock icon, no main window); quit it from the menu's
**Quit** item.

Git cleanup uses Git and Git LFS from Homebrew or the standard executable locations.
LFS cleanup requires an `origin` remote and existing noninteractive credentials.
It preserves objects required by all worktrees, stashes, unpushed commits, and the
configured recent-history window. Both reachable and unreachable prune candidates
are verified on origin through an HTTP(S) LFS endpoint; unverified objects are kept. Fetch exclusions are cleared
for the prune command only, so they cannot evict active build archives. Custom or
symlinked LFS storage is skipped because it may be shared by unrelated repositories.
Local-file and custom-transfer endpoints are skipped because their batch responses
do not establish that an object is actually recoverable from the remote.
Missing tools or remote access are reported without deleting unverified cache files.
No aggressive Git pruning, remote deletion, or blanket `git clean` is performed.

## Packaging & launch at login

`swift run` is fine for development, but to launch the app at login you need a signed
`.app` bundle. `Scripts/package.sh` builds one and installs it:

```sh
./Scripts/package.sh                # build, sign, install to /Applications
./Scripts/package.sh --no-install   # build + sign into ./dist only
```

To keep build products on another volume, set `SWIFT_BUILD_PATH` when packaging,
or pass `--scratch-path` to `swift build` and `swift test`.

The script auto-detects your first **Apple Development** code-signing identity, so anyone
who clones the repo can build with their own certificate. Override the signer with the
`CODESIGN_IDENTITY` environment variable or `--identity "Apple Development: …"`, or use
`--adhoc` to sign without a certificate (note: `SMAppService` login items are unreliable
when ad-hoc signed). Other metadata (`BUNDLE_ID`, `SHORT_VERSION`, `INSTALL_DIR`, …) can
likewise be overridden via environment variables — see the header of the script.

Once installed, open the app and enable **Settings… → Startup → "Launch at login"**.
This uses `SMAppService` (the modern Login Items API), so the toggle also appears in
System Settings → General → Login Items. Launch-at-login only works from the signed
bundle, not from `swift run`.

## Permissions

- **Reset / Prune Simulators, Derived Data, device symbols** operate on your user Library
  and generally work without extra permissions.

## Notes / not yet implemented

- Distribution outside your own Mac (notarization, a signed DMG) is out of scope; the
  packaging script targets local/personal installs.
