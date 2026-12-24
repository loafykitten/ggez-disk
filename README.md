<img src="docs/images/icon.png" width="96" height="96" alt="">

# GGEZ Disk

A native macOS app that shows what is using the space on your drives, and helps you remove it or move it somewhere else without surprises.

![The sunburst chart next to the list of a drive's biggest folders](docs/images/browse.png)

## What it does

- **See everything at once.** Scan an internal, external or network drive, or any folder. Click into the sunburst to look around.
- **Find what matters.** *Largest* ranks the biggest folders and files wherever they are, and skips folders that only wrap one bigger folder. *Cleanup* explains common space hogs in plain words, sorted by how safe they are to remove. Search finds names instantly.
- **See what grew.** *Changes* compares a scan with an earlier one and names the folders and files behind the difference. Files you only moved don't count.
- **Collect, then decide.** Put things in the Basket from anywhere, then move them to the Trash, to another drive, or delete them.
- **Honest numbers.** Files on a Mac often share storage, so their sizes don't add up to what you get back. The Basket tells you what removing something really frees.
- **Careful by design.** Trash is the default. Moves to another drive are copied, checked byte for byte, and only then is the original put in the Trash. System files are off limits.

Nothing leaves your Mac. The app makes no network requests. To compare scans, it keeps the names and sizes of bigger items in `~/Library/Application Support/GGEZ Disk/History`, readable only by you.

## Build it

Needs macOS 26 or later and Xcode 26 or later. There are no other dependencies.

```bash
scripts/build.sh --install    # builds and puts the app in ~/Applications
```

To keep macOS permissions between builds, sign with your own certificate by creating `Config/Signing.local.xcconfig`:

```
DEVELOPMENT_TEAM = <your team ID>
CODE_SIGN_IDENTITY = Apple Development
```

On first launch, the app asks for Full Disk Access. Without it, macOS hides some folders and the totals come up short.

## Work on it

| Path | What |
|---|---|
| `App/` | SwiftUI interface |
| `Packages/DiskKit/Sources/DiskKit` | Scanning, sizes, ranking, search. Never changes a file |
| `Packages/DiskKit/Sources/FileOps` | The only code that changes files, and its safety rules |
| `docs/GGEZ_DISK_PLAN.md` | The design and the reasons behind it |

```bash
scripts/make-fixture.sh up     # mounts throwaway test drives
scripts/build.sh --test        # lint, tests, build
scripts/make-fixture.sh down
```

Tests that change files only run on those test drives. To try the app the same way, launch it with `--confine-operations-to /Volumes/GGEZTest`, which blocks changes anywhere else.
