#ifndef CBULKSCAN_H
#define CBULKSCAN_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

// Which optional values the file system really returned.
enum {
    GGEZ_HAS_LOGICAL = 1 << 0,
    GGEZ_HAS_ALLOC = 1 << 1,
    GGEZ_HAS_PRIVATE = 1 << 2,
    GGEZ_HAS_LINKCOUNT = 1 << 3,
    GGEZ_HAS_CLONEID = 1 << 4,
    GGEZ_HAS_CLONEREFS = 1 << 5,
    GGEZ_HAS_MOUNTSTATUS = 1 << 6,
    GGEZ_HAS_FILEID = 1 << 7,
    GGEZ_HAS_EXTFLAGS = 1 << 8,
};

typedef struct {
    const char *name; // points into the read buffer; not always NUL-terminated by us
    uint32_t name_length;
    uint32_t object_type; // enum vtype
    uint32_t flags;       // st_flags
    uint32_t link_count;
    uint32_t mount_status;
    uint32_t clone_refs;
    uint64_t file_id;
    uint64_t clone_id;
    uint64_t ext_flags;
    int64_t modified; // seconds since 1970
    int64_t logical_size;
    int64_t alloc_size;
    int64_t private_size;
    uint32_t valid; // GGEZ_HAS_*
    int32_t error;  // errno for this entry, or 0
} ggez_entry;

typedef struct {
    int32_t fsid[2];
    uint64_t file_id;
} ggez_identity;

/// Stops this process from downloading iCloud files just by looking at them.
int ggez_disable_materialization(void);

/// Opens a directory without following a symlink anywhere in the path.
/// Handles paths longer than PATH_MAX. Returns a descriptor, or -1 with errno.
int ggez_open_directory(const char *path);

/// File system and file ID of an open descriptor.
int ggez_identify(int fd, ggez_identity *out);

/// Reads the next batch of entries. Returns the number of records in `buffer`,
/// 0 at the end, or -1 with errno.
int ggez_read_batch(int fd, void *buffer, size_t size);

/// Decodes `count` records. Every read is bounds-checked against both the
/// record and the buffer. Returns the number decoded, or -1 if malformed.
int ggez_decode_batch(const void *buffer, size_t size, int count, ggez_entry *out);

/// Slower path for file systems without getattrlistbulk. Calls back per entry.
/// Return false from the callback to stop; the result is then -1 with ECANCELED.
typedef bool (*ggez_entry_callback)(const ggez_entry *entry, void *context);
int ggez_read_fallback(int fd, ggez_entry_callback callback, void *context);

typedef struct {
    int64_t size, free, available, used;
    bool has_used;
} ggez_volume_space;
int ggez_volume_usage(const char *mount_point, ggez_volume_space *out);

#endif
