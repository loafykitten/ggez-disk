# GGEZ System

Ask your Mac a question and get a straight answer. A native macOS app that shows what is using your drives, helps you clean up without surprises, and explains the things macOS keeps to itself.

![The sunburst chart next to the list of a drive's biggest folders](docs/images/browse.png)

## Disk

- **See everything at once.** Scan an internal, external or network drive, or any folder. Click into the sunburst to look around.
- **Find what matters.** *Largest* ranks the biggest folders and files wherever they are. *Cleanup* explains common space hogs in plain words, sorted by how safe they are to remove. Search finds names instantly.
- **See what grew.** *Changes* compares a scan with an earlier one, and *Over Time* shows what keeps coming back after you clear it.
- **Collect, then decide.** Put things in the Basket from anywhere, then move them to the Trash, to another drive, or delete them.
- **Honest numbers.** Files on a Mac often share storage, so their sizes don't add up to what you get back. The Basket tells you what removing something really frees.
- **Careful by design.** Trash is the default. Moves to another drive are copied, checked byte for byte, and only then is the original put in the Trash. System files are off limits.

## Tools

![What an install wrote, where it went, and how much space it took at its peak](docs/images/recorder.png)

| Tool | The question |
|---|---|
| **What's Using It** | Why won't this drive eject? Where did the space of that deleted file go? What's on port 3000? What keeps the Mac awake? |
| **Recorder** | What did that install or build just write, where, and how much space did it need? |
| **Startup Items** | What starts by itself, whose is it, and does it still work? |
| **What Changed** | It worked last week. What was installed, updated or added since? |
| **Performance** | Why is it slow or hot? |
| **Crashes** | Which app keeps crashing, and why, in plain words? |
| **Drive Health** | Is a drive wearing out, stuck on a slow cable, or not backed up? |
| **Permissions** | What is each app allowed to do? |
| **Apps** | How big is it with all its data, and will it run on macOS 28? |
| **Archives** | Is that old copy still intact, bit for bit? |

Nothing leaves your Mac. The app makes no network requests. What it remembers (sizes from earlier scans, versions of your apps, checksums) is in `~/Library/Application Support/GGEZ Disk`, readable only by you.

### The helper

macOS hides system processes from ordinary apps. An optional helper with administrator rights fills in what's missing, such as which program wrote a file. It's a separate small program that knows a fixed list of jobs, answers only to this app, and never moves or deletes your files. Set it up or remove it under **GGEZ System › Helper…**

## Build it

Needs macOS 26 or later and Xcode 26 or later. There are no other dependencies.

```bash
scripts/build.sh --install    # builds and puts the app in ~/Applications
```

To keep macOS permissions between builds, and to be able to use the helper, sign with your own certificate by creating `Config/Signing.local.xcconfig`:

```
DEVELOPMENT_TEAM = <your team ID>
CODE_SIGN_IDENTITY = Apple Development
```

On first launch, the app asks for Full Disk Access. Without it, macOS hides some folders and the totals come up short.

## Work on it

| Path | What |
|---|---|
| `App/` | SwiftUI interface. The tools are in `App/Tools` |
| `Packages/DiskKit/Sources/DiskKit` | Scanning, sizes, ranking, search. Never changes a file |
| `Packages/DiskKit/Sources/FileOps` | The only code that changes files, and its safety rules |
| `Packages/SystemKit/Sources` | Everything the tools read. `SystemActions` is the only part that quits, ejects or switches anything |
| `Helper/` | The program that runs as administrator |
| `docs/` | The plans, the reasons behind them, and the review log |

```bash
scripts/make-fixture.sh up     # mounts throwaway test drives
scripts/build.sh --test        # checks, tests, build
scripts/make-fixture.sh down
scripts/shots.sh demo light 1240x800    # pictures of every tool, with made-up data
```

Tests that change files only run on those test drives. To try the app the same way, launch it with `--confine-operations-to /Volumes/GGEZTest`, which blocks changes anywhere else. `--demo` fills the tools with made-up data.

## License

[MIT](LICENSE)
