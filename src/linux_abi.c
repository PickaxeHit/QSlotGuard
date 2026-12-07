/* Isolate libc types whose ABI changes between ILP32 and LP64. */
#define _GNU_SOURCE
#if __SIZEOF_POINTER__ == 4
#define _FILE_OFFSET_BITS 64
#endif
#include <dirent.h>
#include <fcntl.h>
#include <linux/fs.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <sys/ioctl.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

_Static_assert(sizeof(off_t) == 8, "64-bit file offsets required");
_Static_assert(sizeof(sigset_t) == 128, "unsupported signal mask ABI");

int qsg_open(const char *path, int flags, ...)
{
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, flags);
        mode_t mode = va_arg(ap, mode_t);
        va_end(ap);
        return open(path, flags, mode);
    }
    return open(path, flags);
}

ssize_t qsg_pread(int fd, void *buf, size_t len, int64_t offset)
{
    return pread(fd, buf, len, (off_t)offset);
}

ssize_t qsg_pwrite(int fd, const void *buf, size_t len, int64_t offset)
{
    return pwrite(fd, buf, len, (off_t)offset);
}

int64_t qsg_lseek(int fd, int64_t offset, int whence)
{
    return lseek(fd, (off_t)offset, whence);
}

int qsg_block_size(int fd, uint64_t *size)
{
    return ioctl(fd, BLKGETSIZE64, size);
}

const char *qsg_readdir_name(DIR *dir)
{
    struct dirent *entry = readdir(dir);
    return entry ? entry->d_name : 0;
}

int qsg_monotonic_ns(uint64_t *ns)
{
    struct timespec ts;
    int rc = clock_gettime(CLOCK_MONOTONIC, &ts);
    if (!rc)
        *ns = (uint64_t)ts.tv_sec * UINT64_C(1000000000) + ts.tv_nsec;
    return rc;
}

int qsg_sleep_until(uint64_t ns)
{
    struct timespec ts = {
        .tv_sec = ns / UINT64_C(1000000000),
        .tv_nsec = ns % UINT64_C(1000000000),
    };
    return clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &ts, 0);
}
