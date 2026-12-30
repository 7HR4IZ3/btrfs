# linuxbtrfs (experiment)

Mounts a btrfs partition as a Windows drive using Linux's own btrfs code: the kernel runs inside a normal program through
[LKL](https://github.com/lkl/linux), and [WinFsp](https://github.com/winfsp/winfsp) shows it as a drive.

**This is a trial. Don't use it on a disk you care about.** For now it only runs on throwaway disks in GitHub Actions.

- `src/linuxbtrfs.c`: the program
- `patches/`: changes to LKL. Without them Linux never flushes the disk, so a power cut could damage it, unmounting ends
  before Linux is done, and the program often crashes when stopping.
- `ci/`: build and tests

Licensed under GPL-2.0-only, like the Linux kernel it contains.
WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos, https://github.com/winfsp/winfsp
