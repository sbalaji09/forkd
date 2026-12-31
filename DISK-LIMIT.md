# A limit on what a sandbox can write (option 1 built 2026-12-30)

## What is built

Option 1 below. While any sandbox's VM runs, the process that runs it (the daemon, or `forkd run` without one) checks free space 4 times a second. When it has dropped by 256 MB since the last count, it adds up what each running sandbox alone holds (`ATTR_CMNEXT_PRIVATESIZE`) and stops the VM of one over its limit, and with under 5 GB free also the one that grew most.

- **The limit** is `create --disk <GB>`, 10 by default. Forks, and the `.grade` and `.test` sandboxes of a race, inherit it. `forkd disk <sandbox> <GB>` changes it, on a running sandbox too.
- **What counts** is the sandbox's whole folder: the workspace, `own`, a root disk of its own, and its logs, which the guest can also fill by printing. A pool VM's console log is in `~/.forkd/pool`, and is added.
- **Files deleted while open count too.** No folder lists them, and one line of Python (`tempfile.TemporaryFile`) would otherwise hide everything it writes. The VM's process on the Mac has them open, so their size is read from there.
- **After a stop** the command's output says why, `run` exits 255, and the next `run` is refused until the sandbox is back under or the limit is raised.
- **In `race` and `tree`** an agent stopped this way is `agent=disk-limit` and its test has failed, with the reason in `race/grade.log` and no grade made. A test stopped this way has failed.
- **Stopped by the 5 GB floor** instead of its own limit, an agent is `agent=low-space`, and a test is `test=failed` with a line `reason=low-space`. Both still count as failed.

**What it doesn't do.** It isn't a hard wall: a sandbox goes over by what it writes before a check notices, 100 to 380 MB in the tests, and more when it has very many files to count. Another program can still run the Mac out of space. Limits aren't shared out, so 8 sandboxes may hold 10 GB each until the 5 GB floor stops one. The rest is in [LIMITS.md](LIMITS.md), and the tests are in `tests/disk/run.sh`.

The proposal follows as it was written.

---

A sandbox can fill the Mac's disk. `/workspace` is a folder on it, shared over virtio-fs, and so is the folder that holds the sandbox's own disk images (`own`), which root in the VM can write to directly. Files elsewhere in the VM go into those images and stop at 4 GB each. One sandbox wrote to `/workspace` at 764 MB/s here (3 GB, synced, M4), so 40 GB of free space lasts under a minute.

Two things are wanted: the Mac never runs out, and one sandbox can't take everyone's space. The virtio-fs server is Apple's and has no quota, APFS has none per folder, and anything checked inside the guest can be undone by its root user.

| | Hard limit | Per sandbox | Speed | `diff`, `merge`, reading files on the Mac |
|---|---|---|---|---|
| **1. The daemon watches** free space and stops the VM that grew | no: overshoots by what is written between checks, about 200 MB at 4 checks a second | yes | none to notice: `statfs` takes 1 µs, and adding up what a sandbox alone holds took 55 ms for 18,000 files, needed only while free space drops | unchanged |
| **2. `~/.forkd` on an APFS volume with a quota** | yes | no: one sandbox fills it for all | `create` must copy the repo instead of cloning it, whenever the repo changes | unchanged |
| **3. An APFS disk image per workspace**, mounted on the Mac | yes | yes | mounting takes 190-280 ms and unmounting 90-250 ms per sandbox, against 26 ms for a whole `create` today; the first create copies the repo into an image | unchanged while mounted |
| **4. An ext4 disk image per workspace**, mounted in the VM | yes | yes | files: 5,000 small ones written in 78 ms instead of 1,137, read in 24 instead of 770, `git add` and `status` in 63 instead of 1,025 (one run each) | broken: the Mac can't read ext4, so `diff`, `merge`, grading and the MCP file tools would have to go through a VM |

What was tried for 2: `create` fails on such a volume with "Cross-device link", for the repo and for the guest's `root-upper.img`, since `clonefile` can't cross volumes. A mount point of our own choosing needs root; `/Volumes/<name>` doesn't. For 3, a write past the image's size fails with "No space left on device", and a clone of the image mounts like the original.

## Recommendation: 1 now, 4 as its own milestone if file speed matters

Option 1 is the only one that changes nothing about how sandboxes are made, read and merged, and it covers `/workspace` and `own` alike.

- While any VM runs, check free space 4 times a second. When it has dropped by 256 MB since the last look, add up what each running sandbox alone holds (`ATTR_CMNEXT_PRIVATESIZE`, which leaves out blocks shared with its snapshot).
- Stop the VM of a sandbox over its limit (`create --disk`, 10 GB by default), and the one that grew most when the Mac has under 5 GB left. Say so in the command's output, and refuse its next `run` until it is under the limit or the limit is raised.
- In `race` and `tree`, an agent stopped this way has failed; it is not a sandbox error, or filling the disk would be a way to be left out of a score.
- `forkd run` without the daemon needs the same check in its own process.

What it doesn't do: it isn't a hard wall. Space another program takes at the same moment can still run the Mac out, and a sandbox can hold up to its limit for as long as it exists. The numbers 10, 5 and 256 are guesses to try, not measurements.

Test: a sandbox that writes without end is stopped within 1 GB of its limit, one beside it keeps running, and a race counts it as failed.

Option 4 is worth more for speed than as a limit: small files were 14 to 32 times faster. It means moving every read of a workspace on the Mac into a VM, which is a redesign of `diff` and `merge`.
