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
