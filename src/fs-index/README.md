# fs-index

A disk usage index with one row per directory, holding exact subtree totals.

## Directories only

A disk usage view needs exact subtree totals plus the names of whatever is on
screen. Totals aggregate into directory rows. File names and sizes are re-read
by `Listing` when a directory is shown, which takes about a millisecond for a
typical directory. On a 3.85M entry home directory this keeps the index at 414k
rows, about a tenth of the entries, and the filesystem itself is the name store,
so nothing spills to disk. Files past the listing's capacity fold into `rest`,
so what is shown always adds up to the directory's real size.

## Throughput

The floor is one `getdents64` per directory plus one `statx` per entry (see
`bench/README.md`). Warm, that is CPU bound and scales with physical cores.
Cold, it is bound by storage latency times requests in flight, so there are
more workers than cores. Workers make plain blocking syscalls, since `statx`
through io_uring always runs on a kernel worker thread and measured no faster.

## Scheduling

Rows double as the work queue. A worker claims the next row with one atomic
increment and waits for it to be queued: no task allocations, locks or
descriptor leases. Each directory is opened with `openat2` from the root
descriptor, using a path rebuilt from parent links, with
`RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS | RESOLVE_NO_XDEV` so the kernel enforces
staying inside the scan, never following symlinks and never crossing mounts.
Mount points are recognized by `stx_mnt_id`, which the Zig `Statx` struct
folds into padding.

Workers are spawned once at init. Between scans they sleep on a futex. During
a scan an idle worker polls, because a queued row is usually microseconds away
and a futex handoff per row would cost more than it saves.

The row and name counters are reserved before they are checked, so each can
pass its budget by one reservation per worker; `init` asserts the headroom.
Names are reserved before rows, so a reserved row is always written and queued
and no worker waits on a row that never comes.

## Aggregation

A row is complete once it and every child row are complete. `pending` counts
the row's own enumeration plus each incomplete child. The parent's count is
raised before a child is queued, so a child can never complete first. The
release that reaches zero marks the row complete and adds its totals into the
parent, walking upward in a loop bounded by the deepest possible path.
Acquire-release ordering on `pending` makes each child's totals visible to the
thread that completes the parent.

Children form a singly linked list, newest first, readable while the parent is
still enumerating. Only the enumerating worker writes the head, and readers
walk from one snapshot of it.

## Sizes

Totals match `du -x`: a directory adds its allocated blocks but no apparent
size, and each hard-linked inode counts once. Hard links are keyed by device
and inode mixed into 64 bits, since btrfs and bcachefs subvolumes reuse inode
numbers within one mount. For a million hard-linked inodes the chance of any
collision is below one in ten million, and a collision undercounts one file.
Directory names longer than 255 bytes (possible on ntfs3 and utf8 vfat) are
dropped and flagged; files with such names still count.
