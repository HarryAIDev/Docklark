#include "CSafeFiles.h"
#include <sys/stat.h>
#include <sys/file.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <stdio.h>
#ifdef __linux__
#include <sys/syscall.h>
#endif

int xs_publish_directory_at(int directory, const char *temporary, const char *destination) {
#ifdef __APPLE__
    return renameatx_np(directory, temporary, directory, destination, RENAME_EXCL);
#elif defined(SYS_renameat2)
    return (int)syscall(SYS_renameat2, directory, temporary, directory, destination, 1 /* RENAME_NOREPLACE */);
#else
    errno = ENOTSUP; return -1;
#endif
}

int xs_open_read(const char *path, int64_t *size) {
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return -1;
    struct stat info;
    if (fstat(fd, &info) != 0 || !S_ISREG(info.st_mode) || info.st_size < 0) {
        close(fd); errno = EINVAL; return -1;
    }
    *size = (int64_t)info.st_size;
    return fd;
}
int xs_open_directory(const char *path) {
    return open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
}
int xs_create_at(int directory, const char *name) {
    return openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
}
int xs_publish_at(int directory, const char *temporary, const char *destination) {
#ifdef __APPLE__
    // RENAME_EXCL is atomic and never overwrites an existing file or symlink.
    return renameatx_np(directory, temporary, directory, destination, RENAME_EXCL);
#else
    // Both names are in the same already-open directory and on the same filesystem.
    if (linkat(directory, temporary, directory, destination, 0) != 0) return -1;
    (void)unlinkat(directory, temporary, 0);
    return 0;
#endif
}
int xs_unlink_at(int directory, const char *name) {
    return unlinkat(directory, name, 0);
}

int xs_catalog_lock(const char *path) {
    int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(fd); errno = EINVAL; return -1;
    }
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        int saved = errno; close(fd); errno = saved; return -1;
    }
    return fd;
}
