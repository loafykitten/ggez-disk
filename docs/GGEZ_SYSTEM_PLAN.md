# GGEZ System: plan

**Status:** built 2026-12-24, all steps done. [REVIEW_LOG.md](REVIEW_LOG.md) has what the visual review, seven rounds of review by GPT-6.3-Astra, and the performance sweep by Gemini Neon found and changed.

GGEZ Disk becomes **GGEZ System**: ask your Mac a question, get a straight answer. The disk tools stay whole and become one part of it. The design rules of [GGEZ_DISK_PLAN.md](GGEZ_DISK_PLAN.md) still hold; this document covers what's added and the few places where they change.

The ideas come from Claude, GPT-6.3-Astra and Gemini Neon, each asked separately and then asked to critique the combined list.

---

## 1. Decisions

| # | Decision | Why |
|---|---|---|
| S1 | One app. Name **GGEZ System**, bundle ID `com.artoriastech.ggez-system` since the code went public (2026-12-25) | Full Disk Access belongs to the bundle ID and signature, so it had to be granted once more. Saved scans, notes and logs stay in the `GGEZ Disk` folders, so nothing has to be migrated |
| S2 | Admin rights through a **small separate helper**, never the app itself | The user is fine with admin rights, but a bug in a root process can do far more damage |
| S3 | The helper knows a **fixed list of jobs**. No "run this command", no free-form arguments | Anything running under the user's account, such as a coding agent, could otherwise use it to become root |
| S4 | Trash, Move and Delete never go through the helper | Same |
| S5 | Every tool is useful **without** the helper and says what it can't see | It's an addition, not a requirement |
| S6 | Nothing runs in the background. A tool measures only while it is on screen or while a recording the user started is running | Calm, and no permanent cost |
| S7 | No network requests | Unchanged |
| S8 | Left out: menu bar item, memory cleaning, "optimise" buttons, health scores, malware scanning, automatic clean-up, uninstaller, battery features | Overrated, risky, or pointless on a Mac Studio |
| S9 | Development never quits the user's apps, changes startup items, ejects real drives or deletes snapshots | Those actions are blocked in test mode. Screenshots use made-up data (`--demo`) |

## 2. Tools

The sidebar gets a **Tools** section below Drives and Folders.

| Tool | The question | Without the helper | With it |
|---|---|---|---|
| **What's Using It** | What's holding this drive, this space, this port, or keeping the Mac awake? | Your own processes | All processes |
| **Recorder** | What did that install or build just do? | Where files were written, how much space it took at its peak and in the end | Also **which process** wrote them |
| **Startup Items** | What starts by itself? | Every launch agent and daemon, its app, signature and state. Turn your own off and on | Apple's full list, and turning system-wide ones off and on |
| **What Changed** | It worked last week. What happened? | One timeline of installs, updates, startup items and disk growth | — |
| **Performance** | Why is it slow or hot? | CPU, memory, heat state, your own processes | Every process, and estimated power |
| **Crashes** | Which app keeps crashing? | Reports grouped by app and version, in plain words | — |
| **Drive Health** | Is a drive wearing out, or stuck on a slow cable? | SSD wear, link speed, last backup, snapshots | Delete snapshots you pick |
| **Permissions** | What may each app do? | Grants by app (needs Full Disk Access) | — |
| **Apps** | How big is it really, and will it survive macOS 28? | Size, related files with the evidence for each, Intel-only parts | — |
| **Archives** | Is that old copy still intact? | Remember a folder's checksums, check them again later | — |

And in the disk tools:

- **Changes › Over Time:** what keeps growing back after it was cleared.
- **"Not accounted for":** folders only an administrator can read can be measured through the helper.

### 2.1 What's Using It

- **Drive.** Processes with a file, folder or program open on the drive, grouped by app. Eject from here; when macOS refuses, show who it names. An open file is evidence, not proof, so the wording is "has files open", except for the one macOS itself names.
- **Deleted files.** Files that are gone from their folder but still open. Counted once per drive and file ID, using allocated size rather than length, which can be many times too high. Quitting the app "can free up to" that much.
- **Ports.** Who listens on a port, on which address, started by what, from which folder. "Only this Mac" or "other devices, unless a firewall blocks it".
- **Awake.** Sleep assertions with owner, duration, and whether they hold the display or the whole Mac. An assertion made for another process names that one.
- Quitting asks an app nicely (`terminate`). Other processes get `SIGTERM`, after a confirmation, only if they belong to the user, and only if the process ID still has the same start time.

### 2.2 Recorder

Two independent sources, so that one failing never ruins a recording:

1. **Where:** FSEvents with file-level events, in the app. This is a supported API. Dropped events are reported by macOS and shown.
2. **Who:** `fs_usage` in the helper, which sees each file being opened for writing, with the process. Joined by path. If its output ever changes, only the "who" column is lost.

New files count with the space they take when the recording stops. Files that existed already are listed as changed, without claiming how much they grew. Free space is sampled every second for the peak. Other activity on the Mac is in the recording too, and the tool says so.

### 2.3 Startup Items

- Sources: `~/Library/LaunchAgents`, `/Library/LaunchAgents`, `/Library/LaunchDaemons`, items inside apps, and Apple's own list (`sfltool dumpbtm`, helper only).
- Flags: program is missing, not signed, keeps failing (many starts and a failing exit code).
- Off means `launchctl disable` plus `bootout`; on means `enable` plus `bootstrap`. Files are never edited or removed. Items from Apple are shown only on request and can't be changed.

### 2.4 What Changed

- Known dates: macOS's install history, Homebrew receipts, startup item files, `/etc/hosts`.
- Compared: a small inventory (apps with versions, startup items) saved when the tool is opened. An item that is new since the last one is "first seen", because it may be older.
- Disk growth comes from the saved scans.
- Routine background updates from Apple are folded away by default.

### 2.5 Performance

Samples every 2 seconds while visible. CPU, memory (footprint, not "real memory"), disk writes and energy per app, with helper processes added to their app. Power figures are Apple's estimates and labelled as such.

### 2.6 Crashes

`.ips` and `.diag` reports. Grouped by app, then version and reason. macOS deletes old reports, so it's "in the reports macOS kept".

### 2.7 Drive Health

- `diskutil info -plist` already reports SSD wear, spare blocks, errors and data written for the internal drive, without admin rights. Many USB enclosures don't pass it on: then "This drive doesn't report it", never a guess.
- Link speed comes from the USB registry. A drive on a 480 Mb/s link is pointed out with the cable as a possible reason, not as a verdict.
- Time Machine: last backup and local snapshots. A snapshot is deleted only when picked and confirmed. This replaces "never delete snapshots" in the disk plan.

### 2.8 Permissions

Read-only from the two TCC databases. The format is undocumented, so columns are checked first and anything unexpected ends in "macOS changed how this is stored", not in a wrong list. Changes happen in System Settings, one click away.

### 2.9 Apps

- Related files carry their evidence: **certain** (folder named exactly like the bundle ID) or **likely** (named like the app). Nothing can be removed from here.
- Intel check covers what System Settings may miss: helpers and plug-ins inside apps, audio and Quick Look plug-ins, command-line tools.

### 2.10 Archives

SHA-256 for every file, kept in Application Support. A check reports missing, changed, unreadable and new files separately. A file with a new date and new contents was probably edited; **same date and size with different contents** is the one that suggests damage.

---

## 3. The helper

```
GGEZ System.app ──XPC, both sides check the other's signature──▶ helper (root, on demand)
   parses output                                                  fixed jobs, raw output back
```

- `com.artoriastech.ggez-system.helper`, in `/Library/PrivilegedHelperTools`, with a launchd file. launchd starts it when the app connects; it quits after 30 seconds without a connection.
- Apple's current way to install a helper needs a notarised app, which needs a certificate this Mac doesn't have. So it is installed once with the administrator password and removed the same way.
- **Installing safely:** the app's folder can be written to by the user's other programs. The root script therefore copies the helper to a folder only root can write to **first**, checks the signature of **that copy**, and installs that.
- **Who may connect:** only code signed with the same team and the app's identifier, and not open to debuggers. The app's first version was, so old copies are turned away. The release build loses Xcode's debugging entitlement, or another program could attach to the app and borrow its identity.
- **What this can't prevent:** a program that can use the signing key in the keychain can sign itself as the app. It would still only get the fixed jobs.
- Parsing happens in the app, not as root. The one exception is `fs_usage`, which prints far too much to send on, so the helper adds it up per process and file.

| Job | Runs |
|---|---|
| `version` | – |
| `usage`, `openFiles(on:)`, `deletedFiles`, `listeners` | the same `libproc` code the app uses |
| `backgroundItems` | `sfltool dumpbtm` |
| `setDaemon(label, on)` | `launchctl`, only for a label found in `/Library/LaunchDaemons` that isn't Apple's |
| `power` | one `powermetrics` sample |
| `startRecording`, `stopRecording` | `fs_usage`, stopped when the app disconnects or after 2 hours |
| `measure(paths)` | adds up sizes, reads no contents |
| `deleteSnapshot(id)` | `diskutil`, only a Time Machine snapshot of the startup drive, by its ID |

## 4. Code

```
Packages/SystemKit/
  Sources/ProcessKit/     libproc: processes, open files, ports. Used by app and helper
  Sources/HelperKit/      jobs, replies, signature rules, connection
  Sources/SystemKit/      everything else that reads and parses
  Sources/SystemActions/  the only code that quits, ejects, enables, disables or installs
  Tests/
Helper/                   the root tool: a listener and a switch over the jobs
App/Tools/                one folder of views and models per tool
```

- Rules checked by `scripts/build.sh`: file changes only in `FileOps`; `kill`, `launchctl` changes, ejecting and admin prompts only in `SystemActions` and `Helper`.
- Every parser is a pure function from text or data to values, with tests on real samples stripped of names.
- Collectors sit behind `SystemSource`, with a live and a demo version.
- Slow work never runs on the main thread. Commands have a time limit.

## 5. Order

| Step | What |
|---|---|
| T0 | Rename, sidebar, packages, demo data, helper with install and removal |
| T1 | What's Using It |
| T2 | Recorder |
| T3 | Startup Items |
| T4 | What Changed |
| T5 | Performance |
| T6 | Crashes, Drive Health |
| T7 | Permissions, Apps |
| T8 | Archives, Over Time, administrator-only folders |
| T9 | **Visual review:** Computer Use goes through every tool in light and dark, small and large windows, with made-up data. Claude looks at every screenshot and fixes what's off |
| T10 | Astra reviews, fixes until it's a green light |
| T11 | Gemini Neon (high) optimises the whole app. Astra reviews again, fixes. A last look at the screens that changed |

## 6. Measured on this Mac (macOS 27.3.1, Xcode 27.3)

| Finding | Consequence |
|---|---|
| `lsof` shows open files for none of 199 root processes | The helper matters most for What's Using It |
| `diskutil unmount` names the process that refused, without admin rights | Use it rather than guessing from open files |
| 85 deleted files still open, 8.7 GB by length | Allocated size has to be used |
| Install history holds 102 dated entries, 61 of them from `softwareupdated` | Timeline works from day one, and needs folding |
| `launchctl print` works for the system domain without admin rights | State of daemons needs no helper |
| `diskutil info -plist disk0` includes wear, spare, errors and data written | No driver code needed |
| The release build has `get-task-allow` | Must go before the helper trusts the app |
| No Time Machine disk is set up | "No backup" has to be a proper state |
| The installed helper is started by macOS when the app connects, and ends 30 seconds after the app is closed | No permanent cost |
| `fs_usage` prints relative names, and cuts long ones at the front | Files are matched by the end of their path |
| Most Intel-only parts inside native apps are spare copies next to native ones | They're filtered, or nearly every app would look broken |
| The app itself has no Full Disk Access yet | Permissions, and the date of the last backup, stay empty until it's granted |
