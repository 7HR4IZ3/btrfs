// CI builds only. btrfs_drv.h targets _WIN32_WINNT 0x0601, and in that mode the runner's WDK (26100)
// hides the Windows 10 rename and link flags. These are the same definitions that fileinfo.c already
// uses for mingw. Raising _WIN32_WINNT instead could change the layout of shared structures.
#pragma once

typedef struct _BTRFS_RENAME_INFORMATION_EX {
    union {
        BOOLEAN ReplaceIfExists;
        ULONG Flags;
    };
    HANDLE RootDirectory;
    ULONG FileNameLength;
    WCHAR FileName[1];
} BTRFS_RENAME_INFORMATION_EX;

C_ASSERT(FIELD_OFFSET(BTRFS_RENAME_INFORMATION_EX, RootDirectory) == FIELD_OFFSET(FILE_RENAME_INFORMATION, RootDirectory));
C_ASSERT(FIELD_OFFSET(BTRFS_RENAME_INFORMATION_EX, FileName) == FIELD_OFFSET(FILE_RENAME_INFORMATION, FileName));
C_ASSERT(FIELD_OFFSET(BTRFS_RENAME_INFORMATION_EX, RootDirectory) == FIELD_OFFSET(FILE_LINK_INFORMATION, RootDirectory));
C_ASSERT(FIELD_OFFSET(BTRFS_RENAME_INFORMATION_EX, FileName) == FIELD_OFFSET(FILE_LINK_INFORMATION, FileName));

#define FILE_RENAME_INFORMATION_EX BTRFS_RENAME_INFORMATION_EX
#define FILE_LINK_INFORMATION_EX BTRFS_RENAME_INFORMATION_EX

#ifndef FILE_RENAME_REPLACE_IF_EXISTS
#define FILE_RENAME_REPLACE_IF_EXISTS           0x001
#define FILE_RENAME_POSIX_SEMANTICS             0x002
#define FILE_RENAME_IGNORE_READONLY_ATTRIBUTE   0x040
#endif

#ifndef FILE_LINK_REPLACE_IF_EXISTS
#define FILE_LINK_REPLACE_IF_EXISTS             0x001
#define FILE_LINK_POSIX_SEMANTICS               0x002
#define FILE_LINK_IGNORE_READONLY_ATTRIBUTE     0x040
#endif
