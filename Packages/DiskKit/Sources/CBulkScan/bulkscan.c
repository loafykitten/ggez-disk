#include "CBulkScan.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/mount.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <unistd.h>

int ggez_disable_materialization(void) {
    return setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS,
                          IOPOL_MATERIALIZE_DATALESS_FILES_OFF);
}

#define OPEN_FLAGS (O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)

int ggez_open_directory(const char *path) {
    size_t length = strlen(path);
    if (length < PATH_MAX) return open(path, OPEN_FLAGS);

    // Too long for one call: walk down in pieces, each relative to the last.
    char *copy = strdup(path);
    if (!copy) return -1;
    int fd = -1;
    char *cursor = copy;
    char *end = copy + length;
    while (cursor < end) {
        char *stop = end;
        if (end - cursor >= PATH_MAX) {
            stop = cursor + PATH_MAX - 1;
            while (stop > cursor && *stop != '/') stop--;
            if (stop == cursor) {
                if (fd >= 0) close(fd);
                free(copy);
                errno = ENAMETOOLONG;
                return -1;
            }
        }
        *stop = '\0';
        int next = fd < 0 ? open(cursor, OPEN_FLAGS) : openat(fd, cursor, OPEN_FLAGS);
        int saved = errno;
        if (fd >= 0) close(fd);
        if (next < 0) {
            free(copy);
            errno = saved;
            return -1;
        }
        fd = next;
        cursor = stop + 1;
        while (cursor < end && *cursor == '/') cursor++;
    }
    free(copy);
    return fd;
}

int ggez_identify(int fd, ggez_identity *out) {
    struct stat info;
    struct statfs volume;
    if (fstat(fd, &info) != 0 || fstatfs(fd, &volume) != 0) return -1;
    out->file_id = info.st_ino;
    out->fsid[0] = volume.f_fsid.val[0];
    out->fsid[1] = volume.f_fsid.val[1];
    return 0;
}

int ggez_read_batch(int fd, void *buffer, size_t size) {
    struct attrlist request = {
        .bitmapcount = ATTR_BIT_MAP_COUNT,
        .commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME |
                      ATTR_CMN_FLAGS | ATTR_CMN_FILEID | ATTR_CMN_ERROR,
        .dirattr = ATTR_DIR_MOUNTSTATUS,
        .fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_TOTALSIZE | ATTR_FILE_ALLOCSIZE,
        .forkattr = ATTR_CMNEXT_PRIVATESIZE | ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS |
                    ATTR_CMNEXT_CLONE_REFCNT,
    };
    int count;
    do {
        count = getattrlistbulk(fd, &request, buffer, size, FSOPT_ATTR_CMN_EXTENDED);
    } while (count < 0 && errno == EINTR);
    return count;
}

typedef struct {
    const char *cursor;
    const char *end;
    bool ok;
} reader;

static void take(reader *r, void *out, size_t size) {
    if (!r->ok || (size_t)(r->end - r->cursor) < size) {
        r->ok = false;
        memset(out, 0, size);
        return;
    }
    memcpy(out, r->cursor, size);
    r->cursor += size;
}

int ggez_decode_batch(const void *buffer, size_t size, int count, ggez_entry *out) {
    const char *record = buffer;
    const char *buffer_end = record + size;

    for (int i = 0; i < count; i++) {
        uint32_t length;
        if ((size_t)(buffer_end - record) < sizeof length) return -1;
        memcpy(&length, record, sizeof length);
        if (length < sizeof length + sizeof(attribute_set_t) || length > (size_t)(buffer_end - record)) return -1;

        reader r = {record + sizeof length, record + length, true};
        ggez_entry *e = &out[i];
        memset(e, 0, sizeof *e);

        // Only attributes flagged here are present. They follow in bit order,
        // except ATTR_CMN_ERROR, which comes straight after this header.
        attribute_set_t got;
        take(&r, &got, sizeof got);
        if (got.commonattr & ATTR_CMN_ERROR) {
            uint32_t error;
            take(&r, &error, sizeof error);
            e->error = (int32_t)error;
        }
        if (got.commonattr & ATTR_CMN_NAME) {
            const char *base = r.cursor;
            attrreference_t ref;
            take(&r, &ref, sizeof ref);
            if (!r.ok || ref.attr_length == 0) return -1;
            ptrdiff_t start = (base - record) + (ptrdiff_t)ref.attr_dataoffset;
            if (start < 0 || (size_t)start > length || ref.attr_length > length - (size_t)start) return -1;
            e->name = record + start;
            e->name_length = (uint32_t)strnlen(e->name, ref.attr_length);
        }
        if (got.commonattr & ATTR_CMN_OBJTYPE) take(&r, &e->object_type, 4);
        if (got.commonattr & ATTR_CMN_MODTIME) {
            struct timespec modified;
            take(&r, &modified, sizeof modified);
            e->modified = modified.tv_sec;
        }
        if (got.commonattr & ATTR_CMN_FLAGS) take(&r, &e->flags, 4);
        if (got.commonattr & ATTR_CMN_FILEID) {
            take(&r, &e->file_id, 8);
            e->valid |= GGEZ_HAS_FILEID;
        }
        if (got.dirattr & ATTR_DIR_MOUNTSTATUS) {
            take(&r, &e->mount_status, 4);
            e->valid |= GGEZ_HAS_MOUNTSTATUS;
        }
        if (got.fileattr & ATTR_FILE_LINKCOUNT) {
            take(&r, &e->link_count, 4);
            e->valid |= GGEZ_HAS_LINKCOUNT;
        }
        if (got.fileattr & ATTR_FILE_TOTALSIZE) {
            take(&r, &e->logical_size, 8);
            e->valid |= GGEZ_HAS_LOGICAL;
        }
        if (got.fileattr & ATTR_FILE_ALLOCSIZE) {
            take(&r, &e->alloc_size, 8);
            e->valid |= GGEZ_HAS_ALLOC;
        }
        if (got.forkattr & ATTR_CMNEXT_PRIVATESIZE) {
            take(&r, &e->private_size, 8);
            e->valid |= GGEZ_HAS_PRIVATE;
        }
        if (got.forkattr & ATTR_CMNEXT_CLONEID) {
            take(&r, &e->clone_id, 8);
            e->valid |= GGEZ_HAS_CLONEID;
        }
        if (got.forkattr & ATTR_CMNEXT_EXT_FLAGS) {
            take(&r, &e->ext_flags, 8);
            e->valid |= GGEZ_HAS_EXTFLAGS;
        }
        if (got.forkattr & ATTR_CMNEXT_CLONE_REFCNT) {
            take(&r, &e->clone_refs, 4);
            e->valid |= GGEZ_HAS_CLONEREFS;
        }
        if (!r.ok) return -1;
        record += length;
    }
    return count;
}

int ggez_read_fallback(int fd, ggez_entry_callback callback, void *context) {
    int copy = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (copy < 0) return -1;
    DIR *directory = fdopendir(copy);
    if (!directory) {
        close(copy);
        return -1;
    }
    struct stat parent;
    if (fstat(fd, &parent) != 0) {
        closedir(directory);
        return -1;
    }
    struct dirent *item;
    errno = 0;
    while ((item = readdir(directory))) {
        if (strcmp(item->d_name, ".") == 0 || strcmp(item->d_name, "..") == 0) continue;
        ggez_entry e = {.name = item->d_name, .name_length = (uint32_t)strlen(item->d_name)};
        struct stat info;
        if (fstatat(fd, item->d_name, &info, AT_SYMLINK_NOFOLLOW) != 0) {
            e.error = errno;
        } else {
            e.object_type = S_ISREG(info.st_mode)   ? VREG
                            : S_ISDIR(info.st_mode) ? VDIR
                            : S_ISLNK(info.st_mode) ? VLNK
                                                    : VNON;
            e.flags = info.st_flags;
            e.file_id = info.st_ino;
            e.modified = info.st_mtimespec.tv_sec;
            e.valid = GGEZ_HAS_FILEID;
            if (e.object_type == VDIR) {
                e.mount_status = info.st_dev != parent.st_dev ? DIR_MNTSTATUS_MNTPOINT : 0;
                e.valid |= GGEZ_HAS_MOUNTSTATUS;
            } else {
                e.link_count = info.st_nlink;
                e.logical_size = info.st_size;
                e.alloc_size = info.st_blocks * 512;
                e.valid |= GGEZ_HAS_LINKCOUNT | GGEZ_HAS_LOGICAL | GGEZ_HAS_ALLOC;
            }
        }
        errno = 0;
        if (!callback(&e, context)) {
            errno = ECANCELED;
            break;
        }
    }
    int saved = errno;
    closedir(directory);
    errno = saved;
    return saved ? -1 : 0;
}

int ggez_volume_usage(const char *mount_point, ggez_volume_space *out) {
    struct attrlist request = {
        .bitmapcount = ATTR_BIT_MAP_COUNT,
        .commonattr = ATTR_CMN_RETURNED_ATTRS,
        .volattr = ATTR_VOL_INFO | ATTR_VOL_SIZE | ATTR_VOL_SPACEFREE | ATTR_VOL_SPACEAVAIL | ATTR_VOL_SPACEUSED,
    };
    char buffer[256];
    memset(out, 0, sizeof *out);
    if (getattrlist(mount_point, &request, buffer, sizeof buffer, 0) != 0) return -1;
    uint32_t length;
    memcpy(&length, buffer, sizeof length);
    if (length > sizeof buffer) length = sizeof buffer;
    reader r = {buffer + sizeof length, buffer + length, true};
    attribute_set_t got;
    take(&r, &got, sizeof got);
    if (got.volattr & ATTR_VOL_SIZE) take(&r, &out->size, 8);
    if (got.volattr & ATTR_VOL_SPACEFREE) take(&r, &out->free, 8);
    if (got.volattr & ATTR_VOL_SPACEAVAIL) take(&r, &out->available, 8);
    if (got.volattr & ATTR_VOL_SPACEUSED) {
        take(&r, &out->used, 8);
        out->has_used = true;
    }
    if (!r.ok) {
        errno = EIO;
        return -1;
    }
    return 0;
}
