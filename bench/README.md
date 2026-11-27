# Scan benchmarks

Two tools, built with `zig build bench-index bench-floor -Doptimize=ReleaseFast`:

- `bench-floor <path> <runs> <modes> <threads>` measures the physical floor:
  only the kernel work a VFS disk usage scan cannot avoid (open, getdents64,
  one statx per entry), with every directory known in advance and perfectly
  scheduled. A real scan can approach these numbers, not beat them.
- `bench-fs-index <path> [runs] [workers]` times the production index and
  prints its root totals, which should match `du -sx --block-size=512` and
  `du -sx --apparent-size --block-size=1`.

Set `COLD=1` on either to drop the page, dentry and inode caches before every
run. That needs passwordless sudo and slows the whole host while caches refill.

## What bounds a scan

- Warm cache: CPU. Each entry costs one statx (about 0.5 µs on a Ryzen 9950X3D,
  about 1.8 µs on an i7-8550U whose kernel pays for Meltdown, retbleed and MDS
  mitigations on every syscall). Throughput scales with physical cores, then
  flattens; hyperthreads add little.
- Cold cache: storage latency times requests in flight. Blocking syscalls give
  one request in flight per thread, so cold scans want more threads than cores.
  How far that helps depends on the drive: the Inland TN320 on nebdesk
  saturates at about 7k IOPS by 4-16 requests in flight, while the laptop's
  Toshiba XG5 keeps scaling to 16-32.
- On ext4, cold time is mostly directory reads: getdents alone is 2.6 s of a
  2.9 s cold scan, because inode table readahead makes per-file statx cheap.
  On bcachefs, cold scans read large btree nodes (1.29 GB in 10k reads for
  3.85M entries) and appear bound by btree processing, not the drive.

## Measured (November 2026)

Medians in milliseconds. `floor` is `bench-floor ... full`; `index` is
`bench-fs-index` with its default worker count.

| tree | entries | cache | floor | index |
|---|---:|---|---:|---:|
| nebdesk `/usr` (ext4) | 279k | warm | 17.0 (16 threads) | 18.7-19.9 |
| nebdesk `/usr` (ext4) | 279k | cold | 2,850 (16 threads) | 3,210-3,460 (32 workers) |
| nebdesk `/home` (bcachefs) | 3.85M | warm | 215 (32 threads) | 219-236 |
| nebdesk `/home` (bcachefs) | 3.85M | cold | 2,220 (32 threads) | 1,960-1,980 |
| neblap `/usr` (ext4) | 282k | warm | 190 (8 threads) | 192-230 |
| neblap `/usr` (ext4) | 282k | cold | 627 (32 threads) | 665-780 (16 workers) |

The index beats the floor cold on bcachefs, so breadth-first order (the
floor's) is not the best order there; that is worth investigating.

## Rejected: statx through io_uring

`io_uring/statx.c` sets `REQ_F_FORCE_ASYNC`, so every statx runs on an io-wq
kernel worker: the same blocking call plus a handoff. Measured pipelined
across directories (`bench-floor ... uring`, depth 64-256, io-wq capped or
not, single issuer with deferred task running), it lost 12-50% warm on both
machines, tied cold on nebdesk, and won 11% cold on the laptop (560 vs 627 ms).
It also needs per-request name slots and an open-descriptor budget; without
one, 16 threads holding 257 open directories each exhausted a 1024
descriptor limit and silently skipped work.
