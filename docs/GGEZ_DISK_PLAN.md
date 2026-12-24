# GGEZ Disk: implementation plan

**Status:** approved 2026-12-23. Build in progress on `feat/v1`. The plan has had one adversarial review by GPT-6.3-Astra (medium); see Appendix D.
**Written:** 2026-12-23, for a fresh Claude session to execute from top to bottom.

A native macOS app that scans a drive, shows what is using the space, and helps you get rid of it or move it somewhere else without surprises.

## Where this stands (paused 2026-12-23)

Paused at the user's request so the Mac could restart. **Nothing has been compiled, tested or reviewed yet.** Continue only when the user says so.

- **Written (M0):** Xcode project, xcconfigs, `Package.swift`, lint configs, `scripts/build.sh`, `scripts/review.sh`. `Config/Signing.local.xcconfig` holds the team ID and is gitignored.
- **Drafted (M1):** `CBulkScan` decoder, `FileTree.swift`, `PathMapper.swift`, `Scanner.swift`.
- **Scanner.swift won't compile as it stands.** The last line is a stub to replace with the real `add(_:to:)`, which turns a `ggez_entry` into a `FileTree.NewItem`. `Listing` must be visible to it. Also missing: `FileSystemID(ggez_identity)`, and `FileTree.summary(depth:limit:)` and `addToPreview(_:from:)` for the live preview.
- **Next:** finish those, then `make-fixture.sh`, volume info, the `ggez-scan` CLI and tests, an app entry point (`App/` is empty), and the M0 check of both Codex paths.
- **Design choice made while drafting:** "macOS" and "Not accounted for" are synthetic children of the root, so the chart adds up to the drive's used space.

---

## 1. Decisions (all approved 2026-12-23)

| # | Decision | Default | Why / alternative |
|---|---|---|---|
| D1 | App name | **GGEZ Disk**, bundle ID `cafe.loafykitten.ggez-disk` | Comes from the repo name. Changing the bundle ID later means granting Full Disk Access again. |
| D2 | Minimum macOS | **26** | Allows real Liquid Glass with no fallback code. This Mac runs 27. |
| D3 | Distribution | **Personal build**, signed with your Apple Development certificate, not sandboxed | A sandboxed App Store app can't scan a whole drive properly. Giving it to other people needs a Developer ID certificate and notarization, which this Mac doesn't have. |
| D4 | Main chart | **Sunburst** (DaisyDisk style) next to a sorted list | A treemap is denser but harder to read. |
| D5 | Default removal | **Move to Trash**. Permanent delete is a separate, confirmed action. | Trash can be undone, but frees no space until it is emptied. The app will say so. |
| D6 | After a move to another drive | The original goes **to the Trash**, and you empty it once you're happy with the copy | Deleting it straight away frees space sooner, but a drive failure or an app still writing to the file could lose data. |
| D7 | Commits | Branch `feat/v1`, at least one commit per milestone | The user left commits and branches to Claude. |
| D8 | Your real files | Automated testing **never** deletes or moves them, and Computer Use only opens test volumes | Computer Use screenshots go to OpenAI through Codex, and real scans show private file names. You do the real-drive check at the end. |

**One thing only you can do:** grant Full Disk Access in System Settings when the first working build is ready (end of M2). Without it, macOS hides Mail, Messages, Safari and other apps' data, and the totals come up short.

---

## 2. What it does

### In version 1

1. **Drives overview.** Internal, external, network and disk-image volumes, each with a capacity bar. Updates when a drive is plugged in or removed. Any folder can be scanned too.
2. **Fast scan with live progress.** The chart fills in while scanning, and Cancel always works.
3. **Sunburst and list, linked.** Hovering one highlights the other. Click to go in; use the centre, breadcrumbs or ⌘↑ to go out.
4. **The Basket.** Collect items from anywhere, then Trash, Delete or Move them together. Collecting never touches a file.
5. **Honest "will free" numbers.** See §4.3. This is the feature that most sets the app apart.
6. **Move to another drive.** Copy, verify, and only then put the original in the Trash.
7. **Largest folders and files.** One view with a **Folders / Files** switch that ranks the biggest of each across the whole drive, with filters for type, size and "not modified in 6 months / 1 year / 2 years" (§6.7).
8. **Cleanup Ideas.** Known space hogs explained in plain language (§6.4).
9. **Search** by name in the current scan.
10. **Quick Look, Reveal in Finder, Copy Path, Rescan Folder.**
11. **Trash reminder.** A thin banner whenever something the app trashed is still in the Trash: how much space is waiting, and a button to open the Trash. It goes away by itself once the Trash is emptied, can be dismissed, and survives a relaunch. (Requested by the user.)
12. **Where did the rest go?** Explains used space that the scan can't attribute to files.

### Suggested for later (not in version 1)

| Idea | Value | Why wait |
|---|---|---|
| "What grew since last time?" | High; the best next feature | Needs saved scan summaries |
| Duplicate finder | High | Must read file contents, and APFS clones make "duplicate" misleading |
| Remove iCloud downloads (keep in cloud) | Medium | Needs careful sync-state handling |
| App uninstaller with leftovers | Medium | Matching leftovers is guesswork; mistakes hurt |
| Low-space menu bar alert | Medium | Easy once the core is stable |

### Not planned

Scanning as root, changing system files, deleting APFS snapshots, "memory cleaning", or automatic deletion of any kind.

---

## 3. What was measured on this Mac

These were tested on 2026-12-23 (M2 Max, macOS 27.0, Xcode 27.0, Swift 6.4) with throwaway code. Treat them as established; no need to repeat them.

| Finding | Consequence |
|---|---|
| `getattrlistbulk` on `~/Developer` (635k items): 15.3 s on 1 thread, 5.0 s on 4, **4.7 s on 8**, 5.4 s on 12. The 1-thread run went first, so part of that gap may be a cold cache. | Default to 6 workers on SSD. More threads don't help. |
| The Data volume has about 2.4M items | Expect roughly 20 s for the internal drive (an extrapolation) |
| `~/Developer` has **143 GB allocated but only 40 GB private** to individual files. 167k files may share blocks; 137k entries are hardlinks. | Adding up file sizes badly overstates what deleting frees. §4.3 is required. |
| `/`, `/Users` and `/System/Volumes/Data` all report the **same `st_dev`** | "Stay on one device" from `/` counts everything twice. Scan the Data volume directly and use `ATTR_CMNEXT_REALDEVID` plus `ATTR_DIR_MOUNTSTATUS`. |
| Two full clones share a `CLONEID` with `CLONE_REFCNT` 2 and `PRIVATESIZE` 0 each | Full clones can be recognised, so the chart can count them once |
| Three clones of a 512 MB file, one then modified by 2 MB: deleting **both** remaining full clones leaves the third holding all 512 MB | Selecting every full clone does **not** prove the space comes back. Show a range, never an exact promise. |
| A clone modified afterwards has a **different** `CLONEID`, refcount 1, and only the `EF_MAY_SHARE_BLOCKS` flag | Partial sharing can be detected, but not who shares. Show "at least". |
| Hardlinks report the full `PRIVATESIZE` on every link | Handle hardlinks before looking at private size |
| For mount points and firmlinks, `getattrlistbulk` describes the *underlying* object, not the target (man page) | Check the directory again after opening it |
| HFS+ doesn't return clone or private-size attributes | Always check `ATTR_CMN_RETURNED_ATTRS`; fall back to allocated size |
| `ATTR_VOL_SPACEUSED` gives per-volume usage (Data 399.1 GB, System 19.6, Preboot 20.4, VM 3.8) | Drive bars can separate your files from macOS |
| The external SSD reports `isInternal=false`, `isEjectable=false`; disk images report `isInternal=nil` | Don't use "ejectable" to mean "external" |
| `volumeAvailableCapacityForImportantUsage` returns 0 on a read-only HFS+ image | Treat 0 as unknown and use the plain available capacity |
| A hand-written Xcode project with synchronized folders, a local Swift package with a C target, and Liquid Glass builds; `swift test` runs | No XcodeGen or Tuist needed |
| Codex 0.172 offers `gpt-6.3-astra` at `medium` | The requested reviewer is available |

---

## 4. Architecture

```
GGEZDisk.xcodeproj          objectVersion 77, synchronized folder, one app target
Config/                     Base.xcconfig; Signing.local.xcconfig (gitignored: team ID)
App/                        SwiftUI only: views, view models, assets
Packages/DiskKit/
  Sources/CBulkScan/        C: opens a directory, decodes getattrlistbulk records
  Sources/DiskKit/          Volumes, Scanner, FileTree, Sizing, Suggestions
  Sources/FileOps/          SafetyPolicy, Trash, Delete, Move (only code that changes files)
  Sources/ggez-scan/        CLI for tests and benchmarks (aggregates only by default)
  Tests/
scripts/                    make-fixture.sh, build.sh, review.sh
docs/                       this plan, REVIEW_LOG.md, screenshots/ (test volumes only)
```

Rules that hold throughout:

- **Only `FileOps` may change the file system.** `DiskKit` and `App` contain no remove, move, rename or trash calls. `scripts/build.sh` greps for violations and fails.
- Swift 6 language mode, complete concurrency checking. The app target defaults to `MainActor`; the packages don't.
- No third-party dependencies.
- Scanning uses dedicated threads. Blocking file calls must not occupy Swift's cooperative thread pool.

### 4.1 Scanner

1. Set `IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES` to `OFF` for the process, so scanning never downloads iCloud files. Only a user-requested Quick Look or open may turn it on, on its own thread.
2. For the startup drive, scan `/System/Volumes/Data` and **show** paths the way Finder does, using `/usr/share/firmlinks` (`/System/Volumes/Data/Users/x` becomes `/Users/x`). Show the sealed system, Preboot and VM volumes as one locked "macOS" item, sized with `ATTR_VOL_SPACEUSED`. Do not walk them.
3. Workers take directories from a shared queue. Resolve the scan root once, then open each directory with `O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC` (plain `O_NOFOLLOW` only protects the last path component). After opening, use `fstat` and `fstatfs` to confirm it is the same directory and file system that was listed; if not, record it as unread. Read it with `getattrlistbulk` in a 256 KB buffer. Paths longer than `PATH_MAX` are opened relative to a parent descriptor.
4. Never follow symlinks. Never cross a mount point: show nested mounts as a labelled item that belongs to the other drive.
5. Record permission failures and per-entry errors as "couldn't read" on the folder. Never drop them silently. Handle folders vanishing mid-scan.
6. Workers: 6 on SSD, 2 on rotating disks (via IOKit medium type), 4 on network volumes. If the medium is unknown, use 4.
7. Cancel is checked per directory and per buffer. Ejecting a drive mid-scan ends the scan cleanly with partial results clearly marked.

### 4.2 The tree in memory

Millions of Swift objects would be slow and large, so nodes live in flat arrays indexed by `UInt32`: parent, first child, child count, name offset and length, object type, logical size, allocated size, private size, modification date, file ID, and flags (including which values the file system really supplied, and "not fully read"). The tree itself records the file system ID, device and root. Names are raw UTF-8 in one buffer. Clone ID, link count and clone refcount go in a side table, only for files that need them.

- Each directory's children are appended as **one contiguous block**, after the whole directory is read. Children always have higher indices than their parent, so **one backwards pass** computes every folder's total size, item count and newest modification date.
- During the scan, only totals for the top 3 levels are maintained and published, at most 5 times a second. Final layout happens once.
- Removing items marks nodes as deleted. Rescanning a folder marks the old subtree deleted and appends the new one. After either, **re-pick owners** for every affected hardlink or clone group, then re-run the totals pass. (If A owned a shared file and A is deleted, the space must now appear at B, not vanish.)
- **Budget:** at most 450 MB resident for 3M items. If a drive is bigger than memory allows, stop with a clear message and suggest scanning a folder. Never merge files into nameless groups, since that breaks search and safe deletion.

### 4.3 Size rules

Two different questions need two different numbers.

**"How big is this?"** (chart and lists) is allocated size on disk, not apparent size.

- A hardlinked file counts once per scan. So does a family of full clones. The owner is the entry with the lexicographically smallest path, so results don't change between runs.
- Other entries show 0 with a "Shared copy" badge, and the info popover says where the counted one is.
- iCloud files that aren't downloaded count only their local size and get a cloud badge.

**"What will I get back?"** (Basket) is a **range** over the whole selection, after removing items nested inside other selected items:

| File | At least | At most |
|---|---|---|
| Ordinary | Private size | Allocated size |
| Hardlinked, every link selected | Private size, once | Allocated size, once |
| Hardlinked, some links outside the selection | 0 | 0 |
| Shares blocks with clones | Private size | Allocated size; one copy per full-clone family |
| File system without private size | not known | Allocated size |

When the two ends are nearly equal (the usual case), show one number: "Frees 9 GB". Otherwise show "Frees at least 9 GB" with the maximum in the popover, and a one-line reason: "Some files share storage with copies elsewhere." Without private sizes, say "about". macOS defines private size as what is not held by clones or snapshots, so the lower end already allows for snapshots.

After a permanent delete, compare free space before and after and report what was measured. If much less came back than the lower end, say macOS may still be holding the space in snapshots or open files.

**Where did the rest go?** Compare like with like: the Data volume's own used space against what was scanned *on the Data volume*. macOS volumes are shown separately with their own measured sizes. The difference is **one figure**, "Not accounted for", with the possible causes and the number of folders that couldn't be read. Don't invent a size per cause. If the scanned total is *higher* than used (partial clones), say "Some files share storage, so the parts add up to more than the drive uses." Never show a negative number.

### 4.4 File operations and safety

This is the part where a bug costs someone their files. `SafetyPolicy` decides, both when an item is added to the Basket and again immediately before acting.

**Design principle:** macOS has no "delete this only if it is still the same file" call. Checking first and acting second always leaves a gap. So the app prefers actions that can be undone, and for the one that can't, it moves the item aside **first**, checks it **there**, and only then removes it.

**Always refused:**
- volume roots, mount points
- `/System`, `/bin`, `/sbin`, `/usr` (except below `/usr/local`), `/private/var/db`, `/private/var/vm`, `/private/etc`
- the top-level folders themselves: `/Users`, `/Applications`, `/Library`, `/opt`, `/private`
- any home folder itself, and the standard folders directly inside one (Library, Documents, Desktop, …). Their *contents* are allowed.
- GGEZ Disk itself
- **anything that contains a refused item** (so `/private/var` is refused too)

Paths are compared in one canonical form. The scanner works under `/System/Volumes/Data/…`, which would otherwise either match the `/System` rule for every file or slip past the others. Translate through the firmlink table first, then compare by file system and file ID as well as by path. Test Data-volume paths, Finder paths, symlinked paths, different letter case, and parents of refused items.

**The user's existing files are off limits during development.** File operations run only on test volumes made for the purpose.

**Before any action:** open the parent without following symlinks, and check that file system, file ID and type match the scan. If not: "This changed since the scan. Rescan to continue." If an app being removed is running, ask the user to quit it first.

**Trash** is the default. `trashItem` accepts only a path, so check the identity of the item at the URL it returns; if it is the wrong one, put it back without overwriting and report it. The result says "In the Trash. Empty it to free X." If a volume has no Trash, offer nothing destructive automatically: explain, and let the user choose permanent delete.

**Delete permanently:**
1. Take a fresh listing of the selected items. If any part couldn't be read, refuse. If the contents differ from the scan, show the new count and size.
2. Confirm. The dialog names the item count and size and says it can't be undone. Return must not trigger it.
3. Move each item with an atomic rename (`renameatx_np`, `RENAME_EXCL`) into a new private folder, `.ggez-staging-<UUID>`, beside it.
4. Check its identity there and compare its contents with the listing from step 1. If anything was added, replaced or changed, **put it back** and report it.
5. Delete **only what is on the listing**, through directory descriptors, never following links or crossing mounts. A folder is removed only if empty, so a file that appears late survives, and is put back.
6. Record each stage in a small journal. On the next launch, unfinished staging folders are offered back to the user. They are never deleted automatically.

A program that already has a file open can still write to it after step 4. That can't be prevented; document it in code.

**Move to drive…**
1. Check first: destination is writable, isn't inside the source, has enough free space (using full **logical** size, since clones, hardlinks and sparse files expand elsewhere), and has no 4 GB limit problem (FAT32).
2. Compare what the source uses with what the destination supports: resource forks, extended attributes and tags, permissions, symlinks. **Refuse** if a resource fork or symlink would be lost. For anything else, name what will be lost and ask. Say so when hardlinked files will become separate copies.
3. On the same volume, rename without overwriting. Tell the user that this frees no space.
4. Otherwise walk the source with the app's own no-links, no-mounts traversal and copy each file with `fcopyfile` into a hidden `.ggez-partial-<UUID>` folder on the destination, with progress and cancel. (`copyfile`'s recursive mode crosses mounts by default.)
5. Verify: same relative names, types, sizes, symlink targets, resource forks and extended attributes, plus a **SHA-256 comparison of every file's contents**, re-reading the destination without the cache (`F_NOCACHE`).
6. Rename into place. On a name clash, append " 2". **Never overwrite, never merge.** Flush files and folders with `F_FULLFSYNC`, before and after this rename. Plain `fsync` can leave data in the drive's own cache.
7. Check that the source is unchanged since the copy began (contents list, sizes, change times). If it changed, keep both copies and say so.
8. **Put the original in the Trash.** The app never permanently deletes the source of a move. If the volume has no Trash, or the flush in step 6 isn't supported, leave the original where it is and say so.
9. A failure or cancel at any point leaves the source in place and cleans up only the app's own partial folder.
10. Refuse files that aren't downloaded from iCloud, with an explanation.

**General:** operations run one at a time and report per-item results. One failure doesn't stop or hide the others. A plain-text log goes to `~/Library/Logs/GGEZ Disk/`. There is no privilege escalation: items needing an administrator say so and offer Reveal in Finder.

**Test lock.** The launch argument `--confine-operations-to <path>` makes `FileOps` refuse everything outside that path, checked by device and resolved path. The window shows a "Test mode" label. **Every automated run uses it.** If the argument is present but invalid, all operations are refused.

---

## 5. Permissions

- Not sandboxed, hardened runtime on, signed with the Apple Development identity. A stable signature and bundle ID keep Full Disk Access across rebuilds. Always run the same installed copy: `scripts/build.sh --install` puts it in `~/Applications/GGEZ Disk.app`.
- Include usage descriptions for Desktop, Documents, Downloads, removable volumes and network volumes.
- Detect Full Disk Access by trying to open a protected file read-only (the user TCC database). Treat "permission denied" as not granted and "missing" as unknown.
- First run shows one friendly screen: what the access is for, that nothing leaves the Mac, a button to the right System Settings page, and "Scan without it". Re-check when the app becomes active. macOS may require a relaunch; offer a button.
- Without access, scans still work and show a quiet "Some folders were skipped" banner with a count.
- The app makes **no network requests**.

---

## 6. Interface

Feel: calm, spacious and native. The chart supplies the colour; everything around it stays quiet. Glass is for floating controls only (toolbar, Basket), never behind lists or the chart.

### 6.1 Main window (default 1180 × 760, minimum 900 × 600)

```
┌───────────────┬───────────────────────────────────────────────────────────┐
│ DRIVES        │  ‹  Storage › Media › Video      [Browse|Largest|Cleanup] 🔍│
│ ▣ Macintosh HD├──────────────────────────────┬────────────────────────────┤
│   ▓▓▓▓▓▓▓▓▓░  │                              │ Video            812 GB    │
│   47 GB free  │          ╭────────╮          │ ───────────────────────    │
│ ▣ Storage     │      ╭───┤        ├───╮      │ ● Raw footage     402 GB ▓▓▓│
│   ▓▓▓▓▓░░░░░  │      │   │ 812 GB │   │      │ ● Projects        214 GB ▓▓ │
│   1.8 TB free │      │   │ Video  │   │      │ ● Exports         120 GB ▓  │
│               │      ╰───┤        ├───╯      │ ● 1,204 smaller    76 GB    │
│ FOLDERS       │          ╰────────╯          │                            │
│ + Scan folder │                              │                            │
│               │    ╭──────────────────────────────────────────────╮       │
│               │    │ 🧺 3 items · frees 96 GB   Move…  Move to Trash│       │
└───────────────┴────┴──────────────────────────────────────────────┴───────┘
```

`NavigationSplitView`; the Basket floats in a `safeAreaBar` and only appears when it has something in it.

### 6.2 States to design, not leave to chance

Drive not scanned yet (large capacity ring and one **Scan** button), scanning, cancelled with partial results, empty folder, no access, drive ejected, nothing found by search, operation running, finished, and partly failed.

Closing and reopening the window keeps the scan. Quitting during a Move asks first.

### 6.3 Sunburst

- Drawn in one `Canvas`, with a second light `Canvas` for hover. No view per segment.
- Up to 5 rings. Segments under about 0.5° merge into a grey "smaller items" slice, so there are never more than roughly 1,500.
- Colour: hue comes from the top-level slice and stays with it as you go deeper; outer rings get lighter. List dots match. Grey means locked or merged. Define palettes separately for light and dark, and check adjacent contrast and common colour-blindness types. Never rely on colour alone.
- Hover shows name, size and share of parent in the centre. Click goes into a folder; clicking a file selects it. Drag a slice or row to the Basket, or press Space for Quick Look.
- Going in or out animates angles and radii for about 0.35 s, and can be interrupted. With Reduce Motion, cross-fade.
- Layout and hit-testing are pure functions in the package, with unit tests. Layout runs off the main thread.

### 6.4 Cleanup Ideas

Each idea is a card: what it is, what happens if you remove it, and its size. Ideas are found by known path or folder type, only when present, and **only add to the Basket**. Nothing is preselected.

| Label | Examples |
|---|---|
| **Rebuilds itself** | Xcode DerivedData; Homebrew, npm, pip, Cargo caches; app caches in `~/Library/Caches` |
| **Can be downloaded or rebuilt** | `node_modules` beside a `package.json`; Rust `target` beside a `Cargo.toml`; old Xcode device support; installers (`.dmg`, `.pkg`, `.xip`) in Downloads |
| **Look before you remove** | iPhone and iPad backups, Xcode archives, large files unmodified for a year, virtual machine and Docker disk images |

- Trash gets its own card with its size and "Open Trash in Finder". Version 1 does not empty it.
- Simulators are shown for information with the correct tool to use (Xcode or `simctl`), because removing the files by hand confuses Xcode.
- Rules live in one table in code, each with a test.
- "Last opened" dates aren't reliable on macOS, so the app says "**not modified** since …" and never "unused".

### 6.5 Words

Plain and specific: "Move to Trash", "Frees 9 GB", "Couldn't read 14 folders". No "junk", "clean your Mac" or alarm colours. Red is only for permanent delete. Sizes use the decimal units Finder uses.

### 6.6 Keyboard and accessibility

- ⌘R scan or rescan, ⌘F search, ⌘↑ up, ⌘[ and ⌘] back and forward, Space Quick Look, ⌘⌫ **add to Basket** (not delete), Esc cancel or clear. All are in the menu bar.
- The list is the full accessible equivalent of the chart. The chart itself exposes the first ring to VoiceOver with name, size and percentage.
- Support larger text, Increase Contrast, Reduce Transparency, and full keyboard control.

### 6.7 Largest: folders and files

A **Folders / Files** switch at the top of the Largest tab. Both rank across the whole scan, whatever depth the item is at. Each row shows icon, name, location, size, share of the drive and last modified date.

A plain ranking of folders would be useless: `/Users`, `/Users/fenn`, `/Users/fenn/Movies` would fill the top with the same bytes. So the Folders list shows **where the space actually is**:

- **Skip pass-through folders.** If one subfolder holds 90% or more of a folder's size, list the subfolder instead, and keep going down.
- **Treat packages as one item.** Apps, photo libraries and similar bundles appear once, like in Finder. The same goes for `node_modules`, `.git` and similar tool folders: listed as a unit, not by their insides.
- **Leave out** volume roots and folders `SafetyPolicy` refuses, but still list what is inside them.
- A folder and one of its subfolders can both be listed when each is large in its own right. The inner row says "inside *Projects*", and the view never shows a sum of the rows, since it would count bytes twice.
- "Show all folders" turns these rules off for people who want the raw ranking.

Rows expand in place to show the biggest things inside. Double-click opens the folder in Browse with the chart centred on it. Add to Basket, Quick Look (files), Reveal in Finder and Rescan Folder work as they do elsewhere; the Basket already handles a folder selected together with something inside it.

For folders, "not modified since" uses the **newest** file anywhere inside, so an old folder with one recent file isn't called old. The type filter applies to Files only.

---

## 7. Test volumes

`scripts/make-fixture.sh` creates APFS disk images in a temporary folder and attaches them as **GGEZTest** (about 2 GB, source) and **GGEZDest** (destination). It must refuse to run if either name is already mounted, and tear down only images it created, matched by image path rather than name.

Contents: deep nesting (200 levels), one folder with 50,000 files, large files, sparse files, hardlinks inside and across folders, full clones, modified clones, symlinks (to a parent, to outside the volume, broken), an unreadable folder, a locked file, extended attributes, names with emoji, combining accents, `:` and newlines, `node_modules` and `target` samples, and a second image mounted *inside* the first.

The script writes a manifest **from what it created**, not by measuring afterwards: hardlink groups, which file was cloned from which and what was then modified, expected owner of each shared file, and expected totals. `stat` and `du` are a cross-check only, since neither understands clones. Include the three-clone case from §3, a snapshot that holds on to deleted data, resource forks and extended attributes. Also build a small exFAT and HFS+ image for the fallback paths, and a nearly full destination for out-of-space tests.

---

## 8. Working method

**Writing code.** Claude writes it in the main session. For large separable pieces, Sonnet subagents, at most 3 at once, each told not to spawn others. Section 4.4 is always written in the main session. Codex does not implement.

**Adversarial review: GPT-6.3-Astra, medium effort**, as you asked. This replaces the usual gpt-6.1-sol/high reviewer for this project. `scripts/review.sh <milestone>` runs this in the background, because reviews can take over 10 minutes:

```bash
codex exec -m gpt-6.3-astra -c model_reasoning_effort="medium" \
  -C "$PWD" review -o "$REPORT" - < "$PROMPT" > "$LOG" 2>&1
```

A custom prompt can't be combined with `--base` or `--commit`, so the prompt names the target itself ("Review `git diff <last-milestone-commit>` including untracked files"). Check the log header shows the right model and effort. Prompt template:

> You are an adversarial reviewer. Assume this change is wrong and try to prove it. Read `docs/GGEZ_DISK_PLAN.md` for the requirements. Focus on: *(milestone focus from §9)*. For each finding give severity, file:line, a concrete input or sequence that triggers it, and what goes wrong. Look for data loss first, wrong numbers second, crashes and races third. Skip style. Don't edit files. If you find nothing, name the riskiest untested behaviour.

Check every finding against the code, fix the real ones, and record each in `docs/REVIEW_LOG.md` as fixed or rejected with a reason. Review again if fixes were substantial. A milestone can't close with an open data-loss or wrong-number finding.

**Computer Use.** Use the `codex-computer-use` skill with its standard model (gpt-6.1-sol, high effort). Launch the app first with `--confine-operations-to /Volumes/GGEZTest`, adding GGEZDest for moves (the flag can repeat). The prompt must say: only touch GGEZ Disk, only open the test volumes, never open Macintosh HD or Storage, change no system settings, and save one screenshot per check.

Claude then **opens every screenshot** and judges spacing, alignment, clipping, contrast, wording and overall polish itself, and fixes what looks wrong before moving on. Codex's "pass" without a screenshot doesn't count.

If Computer Use is blocked by a permission, stop and ask for it. Don't quietly skip the check.

**Definition of done for every milestone:** builds without warnings, tests pass, `swiftformat --lint` and `swiftlint` are clean, review findings are settled, screenshots have been looked at (M2 onward), work is committed, and the checklist in §9 is updated.

---

## 9. Milestones

### M0: Set up
- [ ] Create branch `feat/v1`; `.gitignore`, xcconfigs, Xcode project, package skeleton, lint configs, `build.sh`, `review.sh`, `make-fixture.sh`
- [ ] Confirm Astra 6.3 at medium answers a trivial prompt, and Computer Use can screenshot the empty app

**Done when:** the empty app launches signed, both test volumes mount and unmount, and both Codex paths work.

### M1: Scan engine
- [ ] C decoder, worker pool, flat tree, totals, hardlink and clone rules, volume info, `ggez-scan` CLI
- [ ] Tests against the manifest, including mount points, unreadable folders, odd names, cancel, and folders changing during a scan
- [ ] Thread and address sanitizer runs

**Done when:** item counts, logical sizes, owners and totals match the manifest exactly and are identical over 20 runs, including after deleting the owner of a shared file and after rescanning one folder; the internal drive scans in 30 s or less, within the memory budget. CLI output for real drives is totals only, no names. (Without Full Disk Access the CLI is limited to what the terminal can read; repeat the timing in the app after M2.)
**Review focus:** buffer decoding and bounds, races, double counting, missed files, firmlinks and mounts, clone and hardlink arithmetic.

### M2: App shell and scanning
- [ ] Sidebar with live drive updates, capacity bars, scan progress, cancel, folder scan, Full Disk Access screen, all scan-related states from §6.2

**Done when:** Computer Use can scan GGEZTest, cancel, rescan, and survive the drive being ejected mid-scan.
**Review focus:** main-thread stalls, state after cancel or eject, stale results, permission detection.
**Then:** ask you to grant Full Disk Access, and carry on while waiting.

### M3: Explore
- [ ] Sunburst, list, linked hover and selection, breadcrumbs, history, animation, Quick Look, context menus, "Where did the rest go?"

**Done when:** hovering and zooming hold 60 fps on a synthetic 3M-item tree, and screenshots look right in light and dark, at minimum and large window sizes.
**Review focus:** hit-testing at segment edges and 0°/360°, tiny and zero-size items, index use after a rescan, chart and list disagreeing.
**Then:** show you screenshots here. Continue unless you ask for changes.

### M4: Basket, Trash, Delete, Move
- [ ] `SafetyPolicy` and its tests **first**, then Trash, Delete, Move, then the interface
- [ ] Add test hooks that pause at each stage, so swaps can be forced **between** a check and the action that follows it
- [ ] Safety tests: every refused path in every form from §4.4; symlink, folder and file swaps at each stage; files added to a folder after the scan and during a delete; folders only partly readable; overlapping selections
- [ ] Move tests: full destination; cancel, eject and app kill at each stage; source changing during the copy; a program holding the source open and writing after verification; name clashes; forks, attributes and hardlinks; exFAT and HFS+ destinations; no Trash available
- [ ] Recovery tests: relaunch with an unfinished staging or partial folder
- [ ] Free-space ranges compared with measured results, on a test volume nothing else is using

**Done when:** no test can make the app permanently remove anything outside the confirmed listing, lose a source without a verified copy, or overwrite a file; and measured space freed falls within the predicted range, allowing 1% plus 8 MB for file-system overhead.
**Review focus:** "Find a way to make this app destroy something the user didn't choose." Run **two** separate Astra reviews: one for safety and races, one for Move and recovery.

### M5: Find things quickly
- [ ] Largest view with Folders and Files, filters, search, Cleanup Ideas
- [ ] Folder-ranking tests: long single-child chains, packages, `node_modules`, large folders inside large folders, protected parents, all folders the same size

**Done when:** search over 3M items, and switching between Folders and Files, respond in 200 ms or less; the Folders list on the test volume shows the expected folders with no pass-through parents; and every cleanup rule has a positive and a negative test.
**Review focus:** rules matching something valuable, misleading wording, filters hiding items without saying so.

### M6: Polish
- [ ] App icon (replaces the "GD" placeholder), animation tuning, empty states, wording pass, menus and shortcuts, accessibility, README with screenshots
- [ ] Full Computer Use pass in light, dark, Increase Contrast and Reduce Motion. Use in-app debug overrides, not system settings.

**Done when:** every state in §6.2 has a screenshot Claude has checked, and the app can be used by keyboard alone.

### M7: Final check
- [ ] Astra review of the whole branch against this plan
- [ ] Clean build, all tests, install to `~/Applications`, memory and speed measured on real drives (totals only)
- [ ] Hand over: what was built, what was measured, what isn't perfect, and a short list to try yourself on real drives

---

## 10. Main risks

| Risk | Answer |
|---|---|
| Deleting the wrong thing | One module that changes files, refused paths, Trash by default, move aside then check before permanent delete, test lock, two reviews |
| "Will free" is wrong | A range based on macOS's own private size, tested against measured results |
| Missing space confuses people | Full Disk Access screen and "Where did the rest go?" |
| Very large external drive | Flat tree, memory budget, synthetic 3M-item tests. If over budget, stop and suggest scanning a folder. |
| Access is lost after rebuilds | Fixed signature, bundle ID and install path |
| Chart is slow or cluttered | Segment limit, two canvases, layout off the main thread |

---

## Appendix A: bulk scan record layout

Checked and working. Request, with `bitmapcount = 5` and options `FSOPT_ATTR_CMN_EXTENDED | FSOPT_PACK_INVAL_ATTRS`:

```c
al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE
              | ATTR_CMN_MODTIME | ATTR_CMN_FLAGS | ATTR_CMN_FILEID | ATTR_CMN_ERROR;
al.fileattr   = ATTR_FILE_LINKCOUNT | ATTR_FILE_TOTALSIZE | ATTR_FILE_ALLOCSIZE;
al.forkattr   = ATTR_CMNEXT_PRIVATESIZE | ATTR_CMNEXT_EXT_FLAGS;
```

Order in each record, read with `memcpy` because fields are only 4-byte aligned:

`u32 length` · `attribute_set_t returned` · **`u32 error` (comes before the name)** · `attrreference_t name` (offset is relative to this field) · `dev_t` · `u32 objtype` · `timespec mtime` · `u32 flags` · `u64 fileid` · then for non-directories `u32 linkcount` · `i64 total` · `i64 alloc` · `i64 private` · `u64 extflags`

- The real scanner also needs `ATTR_DIR_MOUNTSTATUS`, `ATTR_CMNEXT_REALDEVID`, `ATTR_CMNEXT_CLONEID` and `ATTR_CMNEXT_CLONE_REFCNT`. These worked with `getattrlist` on single files; **confirm them in the bulk call in M1**. Within a group, values are packed in ascending bit order.
- Directory records don't contain the file group. Bounds-check every field against `length`, and trust a value only if its bit is set in `returned`.
- `SF_DATALESS` in `flags` marks files that aren't downloaded. `EF_MAY_SHARE_BLOCKS` (0x1) and `EF_SHARES_ALL_BLOCKS` (0x40) are in `extflags`.

## Appendix B: Xcode project

Hand-written `project.pbxproj`, `objectVersion = 77`, using `PBXFileSystemSynchronizedRootGroup` for `App/` (new files are picked up automatically) and `XCLocalSwiftPackageReference` for `Packages/DiskKit`. Key settings: `MACOSX_DEPLOYMENT_TARGET = 26.0`, `SWIFT_VERSION = 6.0`, `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, `GENERATE_INFOPLIST_FILE = YES`, `ENABLE_HARDENED_RUNTIME = YES`, `ALWAYS_SEARCH_USER_PATHS = NO`. Package: tools version 6.2, `.macOS(.v26)`. Keep DerivedData in a gitignored `.build/`.

## Appendix C: starting the build session

> Read `docs/GGEZ_DISK_PLAN.md` and carry it out from M0. The decisions in §1 are approved [with these changes: …]. Follow the review and Computer Use steps in §8 at every milestone.

## Appendix D: what the plan review changed

GPT-6.3-Astra at medium effort raised 12 findings. All 12 led to changes. The clone finding (8) was reproduced with a test, and the ones about system calls were checked against the macOS man pages.

| Finding | Change |
|---|---|
| 1. A file can be swapped between check and delete | Move aside, check there, then remove |
| 2. Deleting a folder could remove files added since the scan | Only delete what is on a fresh, confirmed listing |
| 3, 4. A move could lose late writes, or lose the copy if power fails | The original goes to the Trash instead of being deleted; stronger disk flush |
| 5. Matching contents doesn't mean nothing was lost | Forks, attributes, links and names are verified or refused |
| 6. Protected-path rules didn't match the paths the scanner uses | One canonical form; parents of protected items also refused |
| 7. Scanner could be led through a swapped symlink or mount | `O_NOFOLLOW_ANY`, and re-check after opening |
| 8. Selecting all full clones doesn't guarantee space back | A range instead of an exact promise |
| 9. Deleting one hardlink made the space vanish from the chart | Re-pick owners after every change |
| 10. Unexplained space can't be split by cause | One figure with possible causes |
| 11. The test data couldn't prove the totals | Manifest comes from how the files were created |
| 12. The in-memory layout lacked fields needed later | Logical size, type and file system added; no merging of small files |
