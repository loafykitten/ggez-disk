# Review log

Adversarial reviews by GPT-6.3-Astra (medium). Every finding is checked against the code before acting on it.

## M1: scan engine (`a93a4ff`), 17 findings, all fixed

| # | Finding | Fix |
|---|---|---|
| 1–3 | Fixture script matched images by folder, ignored failed lookups, and trusted the mount path | Exact image paths, checked lookups, verified mount point, deletes only files it made |
| 4, 11 | A late or wrong rescan could be grafted onto a replaced or removed folder | `graft` checks path, file system, file ID and removal, and throws |
| 5, 6 | Hardlinks and clones that appear in a rescanned folder left stale counts outside it | Clone IDs kept for every file; counts reconciled across the whole tree |
| 7 | Unknown private size was promised as free space | Counts as 0 at the low end and is shown as "about" |
| 8, 13 | Missing attributes and per-entry errors passed as real values | Optional file ID, size fallback, containing folder marked unreadable |
| 9 | `ggez-scan / --workers` scanned `/` instead of the Data volume | Same path for both |
| 10 | Name storage could overflow 4 GB | Checked before appending or grafting |
| 12 | Deleting one link left the other promising nothing | `remove(released:)` updates the survivors |
| 14 | Slow fallback listing couldn't be cancelled | Callback can stop it |
| 15 | One scanner could be run twice | Precondition |
| 16 | Failure to block iCloud downloads was ignored | Scan refuses to start |
| 17 | Owner choice compared path parts instead of whole paths | `/` takes part in the comparison |

## M4: file operations, two reviews, 34 findings

Threat model: other programs changing files at a bad moment, crashes, power loss and unplugged drives. A malicious program already running as the same user is out of scope, since it could delete the files itself.

### Safety and races (20)

| Finding | Outcome |
|---|---|
| A file swapped in during the final delete pass could be removed | **Fixed.** Each file goes into a folder nothing else has open, is checked there, then deleted |
| Listing wasn't tied to the scanned item | **Fixed** in planning and again after setting aside |
| Discarding an unfinished copy deleted everything in the folder (2 findings) | **Fixed.** After a crash it goes to the Trash; after a failed copy only what the copy made is removed |
| Placeholder rename on exFAT has a tiny overwrite window | **Reduced.** Placeholder is re-checked right before use. exFAT has no exclusive rename, and refusing exFAT altogether would be worse |
| Recovery could act outside the test area | **Fixed.** The real destination is checked |
| Test area could be swapped, or partly invalid (2) | **Fixed.** Tied to the exact folder at launch; any invalid entry blocks everything |
| Trash could follow a swapped parent | **Fixed** as far as the API allows: real location compared right before, identity and drive after, and put back if wrong |
| Trashed item compared by file ID only | **Fixed.** Drive is compared too |
| A drive mounted inside during deletion | **Fixed.** Device checked at every level |
| Home folders outside /Users | **Fixed.** Every account's real home and its parents are protected |
| The app itself after being moved | **Fixed.** Uses the running app's current location |
| Interrupted deletes not found after reconnecting a drive | **Fixed.** Notes use the drive's permanent ID |
| Notes not guaranteed on disk before moving | **Fixed.** Flushed to the drive first |
| Tests trusted drive names | **Fixed.** Must be disk images mounted at the exact place |
| Test clean-up could hit a replaced Trash entry | **Rejected.** Only inside the throwaway images |
| Edit with its date restored | **Fixed.** Change time compared before setting aside |
| Failed inspection counted as deleted | **Fixed** |
| Overlapping selections counted twice | **Fixed** |

### Move and recovery (14)

| Finding | Outcome |
|---|---|
| Clean-up by name; placeholder rename | As above |
| Copy changed after checking, or gone before the original was trashed (2) | **Fixed.** The whole copy is confirmed again before publishing and right before trashing |
| Flush didn't cover nested folders | **Fixed.** Every folder, then the whole drive |
| Edits within the same second on HFS+ | **Fixed.** Very recent files on such drives keep the original |
| Permissions silently dropped | **Fixed.** Only on drives where the user was told |
| Attributes on links | **Fixed** |
| Cancelling at the last moment | **Fixed** |
| Resource forks ignored in the space check, and loaded whole into memory (2) | **Fixed** |
| Reading back through the cache | **Fixed.** Refused if the drive can't bypass it |
| Same-drive move: re-check for mounts and iCloud | **Rejected.** The policy check already runs again at execution and refuses mounts; a rename needs no download |
| Slow comparison of large folders | **Fixed** |

## M2, M3, M5, M6: the app (`1f28076`), 31 findings, all addressed

| Area | Fix |
|---|---|
| **Wrong item after a rescan** (5 findings): old IDs used in new results, drags, retried removals, a different drive with the same name | Every ID carries the scan it came from. The Basket finds items again by location, drive, file ID and kind, and drops anything that isn't an exact match |
| **Unseen selections** collected with ⌘⌫ | Changing tab, filter or search clears the selection |
| **Cleanup rules** (4): packages inside apps, disk images that may be personal, simulator files, only 12 of many items shown | Apps and libraries are skipped, disk images moved to "Look before you remove", simulators can't be collected, "Show all" button |
| **Several scans of the same files** (3): aliases, shared storage, stale results | One spelling for locations, wider range when copies are split between scans, every scan updated after an operation |
| **Test lock** could be swallowed by another option | Options never consume the next option |
| **Numbers** (4): Trash reminder, free space on shared drives, drive totals after changes, unreadable folders | Reminder shows what really comes back, shared space measured once, totals recomputed, unknown shown as unknown |
| **Reports** (3): partial deletes, moves across several drives, interrupted copies | Worded separately, and the affected folder is read again |
| **Timing** (6): overlapping scans, rescans that couldn't be cancelled, quitting before notes were saved, work continuing after being replaced, slow checks on the main thread | Scan identity checks, cancellable work, Basket busy until everything is saved, checks in the background |
| **Largest** (4): age filter with unread folders, blocked items crowding out allowed ones, "Show all folders", sorting on the main thread | Fixed, with tests |
| **Chart** (2): clicks during a zoom, selected files not visible in the list | Clicks wait for the zoom, the list opens the right folder and scrolls |

## Follow-up on those fixes (`c2a0def`), 12 findings, all fixed

Additions still being checked when a folder is forgotten or the Basket is emptied are dropped. Scans running while something is removed take it out of their results too. Cancelling a scan early restores the earlier state. The Basket stays busy until the destination is refreshed and the result shown. Shared storage is worked out across all scans at once. The Trash reminder says "up to" once only part of a batch is left. Free space is measured per APFS container. Cleanup offers nothing when the scanned folder is itself inside an app or library.

## M7: whole app (`a6e442e`), 10 findings, all fixed

| Finding | Fix |
|---|---|
| A file saved into a folder during the final check of a move went to the Trash uncopied | The original is compared last, right before trashing |
| Cancel didn't stop a permanent delete inside one big folder | Stops between files, puts the rest back |
| Open apps could be removed | Refused, also when a folder contains one |
| ⌘↑ then ⌘⌫ on another tab collected an unseen folder | Navigation only works while browsing |
| Originals inside a scanned photo library were offered as "old files" | Nothing is offered from inside a package |
| Deleting or moving two hardlinks together failed on the second | Changes made by the operation itself are allowed for |
| A link deleted in one scan wasn't known in another | Shared with every scan of that drive |
| Trash reminder could state too low a limit | No amount once part of a batch is gone |
| Another drive with the same name showed the old results | Drives are matched by permanent ID; reconnected drives ask for a new scan |
| Folder rescans couldn't be stopped | Stop button and ⌘. work for both |

## Checks with Computer Use

Five runs on the test drives, in light and dark and at the smallest window size; every screenshot was looked at. Not covered: real pointer hovering and drag and drop, which the tool can't do.

One smoke test ended up in a leftover debug copy that Codex's tool had opened itself, without the test lock. It only touched the test drive. Debug builds now refuse all file changes unless given a test area, use their own app ID, and the script fails if a copy without the lock is running. The smoke test was then repeated on the installed app.

## Fix: moving downloaded files (reported by the user)

Moving a folder with files downloaded from the internet failed with "can't keep extra information". `fcopyfile` rewrites their `com.apple.quarantine` mark with a new date, twice, and the check after copying compared it exactly. The mark is now set directly, which keeps it unchanged, and attributes are checked as the very last step. Verified with a copy of the user's own files.

Two reviews, 10 findings. Fixed: loosening the check could hide changed flags (it's exact again), the warning counted items that weren't copied, blamed the wrong cause and left out resource forks, the Basket could change while a move was being planned, and the installer reused its staging folder. Not changed: the app is missing for an instant if the build script is interrupted while swapping it, and the warning relies on the last scan, so it says "about".

## "Seems stuck" while macOS asks for permission (reported by the user)

A scan now says so when macOS hasn't opened a folder for three seconds, and names the folder. Cancel used to wait for the answer too; now it leaves that folder behind and marks it unread. Review: 4 findings, all fixed (every folder in progress is marked unread, not just ones being opened; the starting folder isn't opened again after a cancel; the queue is let go; VoiceOver hears about each folder).

## Changes tab, and unreadable folders

**789 unreadable folders (reported by the user).** The Full Disk Access check looked for a file that newer macOS versions don't have, so the app never offered the setup screen. It now tries several places. macOS privacy (`EPERM`), folders of the system or another account (`EACCES`), and real problems, such as being locked out of one's own folder, are told apart. Only the first and last are brought to the user's attention.

**What grew since last time.** Three reviews, 16 findings, all fixed. The important ones: one big file replacing another looked like no change; data that was moved, or counted at another copy, looked like growth; two drives with the same name shared a history; saves could be lost or land out of order; the total used the sum of files instead of what macOS measures. The last two fixes (displayed sizes after a move, growth next to a copy that became the owner) have tests but weren't reviewed again.

## Speed pass

Same results with less work: one pass for all cleanup ideas, a heap instead of repeated sorting for the largest items, protected paths prepared once, fewer locks and wake-ups while scanning, and less redrawing in lists and the chart. Lists shown on screen use a short-lived snapshot of mounted drives (`DisplayFilter`); every file operation still checks live.

Compared with the previous version on 120 random trees (2.1 million values: totals, largest, search, ideas, charts, comparisons, removal, rescans) with no differences. On a million items, cleanup ideas went from 82 to 12 ms, largest folders from 20 to 6 ms, and the check for 3,000 paths from 307 to 22 ms. Scan speed is about the same.

**Bug fixed along the way.** Swift reads "/" and a following accent as one character, so a name starting with a combining mark could slip past a protected folder (`/usr/◌́x`). Paths are now compared byte by byte.

One review, 5 findings. Fixed: a test for that boundary. Not changed: a list can briefly offer something that a drive was mounted into a moment ago (the operation refuses it), a removed item no longer knows its counted copy (never shown), equal sizes in the live preview are now ordered by name, and an app's changed icon shows after the next scan. The app's views were built and reviewed but not operated with Computer Use.

## GGEZ System: ten tools and the helper

### Visual review (Computer Use and Claude, made-up data)

| Finding | Fix |
|---|---|
| Every tool page was pushed up out of the window | Header text no longer asks for its full height at zero width |
| Names beside tags shrank to one letter per line, then to "…" | Texts get their room first |
| Orange tag unreadable on a selected row | White on selected rows |
| Divider in Apps jumped when something was selected | Fixed width |
| Permissions controls cramped at 900 × 600 | Own row |
| Chart values didn't follow the pointer | Explicit hover tracking, as in the sunburst. Not confirmed by the test: Computer Use can't move the pointer without clicking |

### Astra, first round (`ee0b54c`), 16 + 25 findings

| Area | Finding | Outcome |
|---|---|---|
| **Helper** | A quotation mark followed by an accent slipped through the escaping of the root install script | **Fixed.** The path travels encoded, the script is plain ASCII, escaping works on bytes |
| | Deleting a snapshot by date deletes it on every drive | **Fixed.** By ID, on the startup drive only |
| | An old, debuggable copy of the app has the same name and team | **Fixed.** The helper refuses programs with that right |
| | Links on the way to a folder were followed as root | **Fixed** |
| | A recording could start after the app was gone; too many folders were cut off silently; failed switches reported success | **Fixed** |
| **Actions** | Another drive could be mounted in the same place before ejecting | **Fixed.** Checked by the connection's number, ejected by device |
| | Demo mode could eject a real drive when combined with a test folder | **Fixed.** Demo mode allows nothing |
| | "Quit" could end a helper process while naming the app | **Fixed.** The app is asked, or the program is named |
| | Two startup files with one name | **Fixed.** Can't be switched |
| | Quitting lost recordings and archive checks without a word | **Fixed.** Asks first, and waits |
| | The old app was moved away before the new one was checked | **Fixed** |
| **Archives** | Names starting with an accent collided, so a deleted file counted as intact | **Fixed.** Names are compared as bytes |
| | A half-finished renewal kept old facts with new checksums | **Fixed.** New file, then switch over |
| | Added files weren't mentioned; stopping erased earlier findings; network folders weren't found again | **Fixed** |
| **Numbers** | Growth out of folders that were unreadable once; renamed files counted as new; bursts after a missed sample | **Fixed** |
| **Honesty** | "Nothing" shown when nothing could be looked at (helper, Time Machine, snapshots) | **Fixed.** Says what it couldn't see |
| **App** | Input ignored while loading, results out of order, endless spinner in Apps, repeated IDs in Permissions | **Fixed** |
| | "Far-reaching" counts denied permissions | **Rejected** for the badge, which leaves them out. The sorting did count them, which is fixed |
| | Icons are looked up on the main thread | **Left for the performance sweep** |

### Astra, re-check (`eab9784`): 14 findings, most of them gaps in the fixes above

| Finding | Outcome |
|---|---|
| Two startup files with one label in the same folder were merged before anyone could notice | **Fixed.** Both are shown, neither can be switched, and the helper refuses too |
| Root measured by path after checking the path | **Fixed.** Every folder is opened from the one above it |
| Checksums saved by the first version could still hide a missing file | **Fixed.** Ambiguous ones aren't trusted |
| A failure after publishing removed the new checksums | **Fixed.** Publishing is the last step |
| Of an app that's open twice, the wrong copy could be asked to quit | **Fixed.** Only the copy that owns the process, or none |
| "Not loaded" and "launchd didn't answer" were the same | **Fixed** |
| Partly read folders looked like growth; files made just before a recording, and equal file numbers on two drives, counted as new | **Fixed** |
| Slow reloads brought back forgotten archives and deleted snapshots; ejecting results could land on another drive | **Fixed** |
| Quitting while a recording was being put together | **Fixed.** Asks first |
| A timed-out tool's number could belong to another program by then | **Fixed.** Tools are started and collected by our own code |
| Malformed Time Machine answers taken for "not set up" | **Fixed** |
| Over Time offers a folder that was made again in the same place | **Rejected.** A cache that keeps being made again is what the list is for, and the Basket acts on the item that's there now, by its ID |
| A device number could be reused between checking and ejecting | **Accepted.** The gap is a few milliseconds, `diskutil` has no way to close it, and ejecting loses nothing |

### Astra, second re-check (`a1089cb`): 4 blockers and 4 leftovers

| Finding | Outcome |
|---|---|
| If the app on screen was gone and another copy open, that one was asked to quit | **Fixed.** The process must still be the same one, and an app is only asked if it's an ancestor of it |
| A changed ID made up removed startup items after an update | **Fixed.** Older inventories are brought up to date when read |
| A drive that couldn't be looked at was reported as not in use | **Fixed.** Has its own answer |
| Odd Time Machine notes became "no backup has finished" | **Fixed.** Has its own answer |
| A creation date without fractions counted as new, folders deeper than 200 levels were cut short, a lost exit status counted as success, a drive replaced in the same place kept the old list | **Fixed** |
| Recorder tells drives apart by their name | **Accepted.** Two drives with one name in one recording are rare, and a file would be counted as new at worst |

### Astra, third re-check (`eb152f0`): 3 blockers and 3 leftovers

| Finding | Outcome |
|---|---|
| A reply gained a field, but the helper's version stayed the same, so an older helper would have been ignored without a word | **Fixed.** Version 3; the app offers the update |
| Missing or odd Time Machine notes were read as "none yet" or "needs access" | **Fixed.** Four separate answers, among them "not clear" |
| Related files that couldn't be measured completely had exact sizes | **Fixed.** "At least" |
| Another drive in the same place showed the old list for a moment; depth limit ignored a low limit on open files | **Fixed** |
| On drives that only know whole seconds, a file made in the second before a recording counts as new | **Accepted.** They can't tell |

### Astra, fourth re-check (`9c7726e`): 2 blockers and 2 leftovers

| Finding | Outcome |
|---|---|
| Any failure to read Time Machine's notes was blamed on missing access | **Fixed.** Only a refusal is |
| With two backup drives and one that isn't understood, the other's old date counted as "out of date" | **Fixed.** Says which part is known, and gives no verdict |
| "Ejected" vanished at once; a failed eject with another drive in its place kept loading | **Fixed** |

### Astra, fifth re-check (`558bed0`): **green light**

One small leftover, that "ejected" could still vanish if macOS was slow to drop the drive from its list. **Fixed.**

## Performance sweep by Gemini Neon (`2eba01e` to `b19519c`)

| Area | Before | After |
|---|---|---|
| Used space of 30 saved scans, for What Changed | 1,376 ms | 1 ms |
| Growth over 30 scans of 100,000 items | 474 ms | 75 ms |
| Checksums of 384 MB on an SSD | 211 ms | 61 ms |
| `fs_usage` lines, 200,000 | 147 ms | 37 ms |
| Related files for 50 apps | 520 ms | 17 ms |
| Apple's background list, 1,000 entries | 945 ms | 17 ms |
| Crash reports, 1,000 | 172 ms | 28 ms |
| Startup items | 132 ms | 28 ms |
| Icons and file checks while drawing | main thread | background |

Claude's check before merging: folder sizes are identical to the old code for 53 folders with 511,760 items on APFS, HFS+ and exFAT. Three fixes: a damaged record from the file system now counts as unreadable instead of ending the batch, icons never show the previous row's app, and related files found before a refresh aren't shown after it.

### Astra on the sweep (`6d69201`): 4 regressions and 2 leftovers

| Finding | Outcome |
|---|---|
| A damaged note about used space could crash What Changed | **Fixed.** Impossible values are read from the scan again, and the subtraction is checked |
| Startup items inside an app whose Info.plist can't be read looked removed | **Fixed.** Both pages look for apps in the same way |
| The index of library folders could come back after a refresh | **Fixed** |
| What Changed opened at launch missed disk space, because drives weren't known yet | **Fixed.** It looks again when drives turn up |
| Two writers could note the wrong size for a scan | **Fixed.** Only reading makes notes, and only if the file stayed the same |
| Trace lines with a signed number like `B=0x+1` count as zero instead of one | **Accepted.** `fs_usage` doesn't print those |

### Astra, re-check of the sweep (`de8be48`): 2 findings and 1 leftover

| Finding | Outcome |
|---|---|
| A damaged but believable note about used space still looked like growth | **Fixed.** Every note carries a checksum |
| Two looks at once could save the older list of apps last | **Fixed.** Looking and saving are one step, one at a time |
| A damaged scan could still crash while its size was written out | **Fixed** |

### Astra, last check (`368b43d`): **green light**
