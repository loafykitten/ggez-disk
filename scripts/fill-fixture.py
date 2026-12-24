"""Fills the test volume and writes a manifest of what was created.

Expected numbers come from what this script did, not from measuring the result.
Only ever run on a freshly made, empty test image.
"""

import json
import os
import subprocess
import sys

ROOT, MANIFEST = sys.argv[1], sys.argv[2]
BLOCK = 4096
KB, MB = 1024, 1024 * 1024
YEAR = 365 * 86400

assert ROOT == "/Volumes/GGEZTest", "refusing to fill anything but the test volume"
assert not [n for n in os.listdir(ROOT) if not n.startswith(".")], "test volume isn't empty"

files = folders = unreadable = 0
allocated = logical = 0
folder_sizes = {}  # top-level folder -> bytes counted there
groups = []  # {"owner": path, "copies": [paths]}


def path(rel):
    return os.path.join(ROOT, rel)


def count(rel, size, on_disk):
    """Adds counted bytes to the totals."""
    global allocated
    allocated += on_disk
    top = rel.split("/")[0]
    folder_sizes[top] = folder_sizes.get(top, 0) + on_disk


def folder(rel):
    global folders
    parts = rel.split("/")
    for i in range(1, len(parts) + 1):
        p = path("/".join(parts[:i]))
        if not os.path.isdir(p):
            os.mkdir(p)
            folders += 1


def blocks(size):
    return (size + BLOCK - 1) // BLOCK * BLOCK


def file(rel, size, age_years=0.0):
    global files, logical
    if "/" in rel:
        folder(os.path.dirname(rel))
    with open(path(rel), "wb") as f:
        left = size
        while left > 0:
            n = min(left, 8 * MB)
            f.write(os.urandom(n))  # Random, so nothing can be compressed or stored sparsely.
            left -= n
    if age_years:
        t = os.stat(path(rel)).st_mtime - age_years * YEAR
        os.utime(path(rel), (t, t))
    files += 1
    logical += size
    count(rel, size, blocks(size))


def clone(src, dst):
    global files, logical
    folder(os.path.dirname(dst))
    subprocess.run(["cp", "-c", path(src), path(dst)], check=True)
    files += 1
    logical += os.path.getsize(path(src))


def link(src, dst):
    global files, logical
    folder(os.path.dirname(dst))
    os.link(path(src), path(dst))
    files += 1
    logical += os.path.getsize(path(src))


# Ordinary files that make a good-looking chart.
for i, size in enumerate([220, 160, 90, 60, 30, 12]):
    file(f"Movies/Holiday/clip {i + 1}.mov", size * MB, age_years=2.5 if i < 2 else 0)
file("Movies/Wedding.mp4", 180 * MB, age_years=1.5)
for i in range(120):
    file(f"Pictures/2025/IMG_{i:04}.heic", 1 * MB + i * 7 * KB)
for i in range(60):
    file(f"Pictures/2024/IMG_{i:04}.heic", 900 * KB, age_years=1.2)
file("Documents/Thesis/draft.pdf", 14 * MB)
file("Documents/Thesis/data.csv", 41 * MB)
file("Documents/notes.txt", 100)
file("Documents/empty.txt", 0)
file("Downloads/Installer.dmg", 75 * MB, age_years=0.7)
file("Downloads/Archive.zip", 33 * MB)

# Folder rankings: a long chain that only wraps one thing, and a package.
file("Backups/Mac/Old/Laptop/disk.img", 130 * MB, age_years=3)
file("Backups/Mac/readme.txt", 10)
file("Applications/Demo.app/Contents/MacOS/Demo", 48 * MB)
file("Applications/Demo.app/Contents/Info.plist", 900)
file("Applications/Demo.app/Contents/Resources/assets.car", 22 * MB)

# Cleanup rules: things that match, and look-alikes that must not.
file("Code/web/package.json", 300)
for i in range(300):
    file(f"Code/web/node_modules/pkg{i:03}/index.js", 60 * KB)
file("Code/engine/Cargo.toml", 200)
file("Code/engine/target/debug/engine", 64 * MB)
file("Code/not-rust/target/keep-me.bin", 3 * MB)
file("Code/no-package/node_modules/keep-me.js", 2 * MB)

# Hardlinks: two in one folder, one elsewhere. "Links/a" sorts first, so it owns the size.
file("Links/a/original.bin", 20 * MB)
link("Links/a/original.bin", "Links/a/second.bin")
link("Links/a/original.bin", "Links/z/third.bin")
groups.append({"owner": "Links/a/original.bin", "copies": ["Links/a/second.bin", "Links/z/third.bin"]})

# Clones. All three start equal; "modified" then changes and becomes only partly shared.
file("Clones/a.bin", 24 * MB)
clone("Clones/a.bin", "Clones/b.bin")
clone("Clones/a.bin", "Clones/modified.bin")
with open(path("Clones/modified.bin"), "r+b") as f:
    f.write(os.urandom(2 * MB))
count("Clones/modified.bin", 24 * MB, 24 * MB)  # No longer a full clone, so it is counted itself.
groups.append({"owner": "Clones/a.bin", "copies": ["Clones/b.bin"]})

# Sparse: 200 MB long, one written megabyte.
folder("Odd")
with open(path("Odd/sparse.img"), "wb") as f:
    f.truncate(200 * MB)
    f.seek(100 * MB)
    f.write(os.urandom(MB))
files += 1
logical += 200 * MB
count("Odd/sparse.img", 200 * MB, MB)

# Names that break careless code.
for name in ["emoji 🧺.txt", "café.txt", "café two.txt", "slash:colon.txt", "new\nline.txt", " lead", "-rf", "'q\"`$HOME`.txt"]:
    file(f"Odd/{name}", 5000)

# Links must be listed, never followed.
os.symlink("..", path("Odd/link to parent"))
os.symlink("/Users", path("Odd/link outside"))
os.symlink("nowhere", path("Odd/broken link"))
files += 3
logical += len("..") + len("/Users") + len("nowhere")

# Extra data stored beside the contents.
file("Odd/tagged.bin", 8 * KB)
subprocess.run(["xattr", "-w", "com.example.note", "keep me", path("Odd/tagged.bin")], check=True)
file("Odd/forked.bin", 8 * KB)
with open(path("Odd/forked.bin") + "/..namedfork/rsrc", "wb") as f:
    f.write(os.urandom(12 * KB))
logical += 12 * KB
count("Odd/forked.bin", 0, 12 * KB)

# Deeper than PATH_MAX in total, so it has to be built and read in steps.
deep = "Deep"
folder(deep)
here = os.open(path(deep), os.O_RDONLY)
for level in range(200):
    name = f"level {level:03}"
    os.mkdir(name, dir_fd=here)
    folders += 1
    following = os.open(name, os.O_RDONLY, dir_fd=here)
    os.close(here)
    here = following
fd = os.open("bottom.bin", os.O_WRONLY | os.O_CREAT, dir_fd=here)
os.write(fd, os.urandom(3 * MB))
os.close(fd)
os.close(here)
files += 1
logical += 3 * MB
count("Deep/bottom.bin", 3 * MB, 3 * MB)

# Very wide.
folder("Wide")
for i in range(50_000):
    with open(path(f"Wide/{i:05}.txt"), "wb") as f:
        f.write(b"x" * 10)
files += 50_000
logical += 500_000
count("Wide/x", 0, 50_000 * BLOCK)

file("Locked/locked.txt", 4 * KB)
os.chflags(path("Locked/locked.txt"), 0x2)  # UF_IMMUTABLE

file("Private/secret.bin", 1 * MB)
os.chmod(path("Private"), 0)
unreadable += 1
# What's inside can't be seen, so it mustn't be counted.
files -= 1
logical -= MB
allocated -= MB
folder_sizes["Private"] -= MB

folder("Mounted drive")

json.dump(
    {
        "files": files,
        "folders": folders,
        "unreadable": unreadable,
        "allocated": allocated,
        "logical": logical,
        "topFolders": folder_sizes,
        "sharedGroups": groups,
    },
    open(MANIFEST, "w"),
    indent=2,
)
