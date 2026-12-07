/* Test-only LD_PRELOAD hook. Raise a signal synchronously after the first
 * successful pwrite to a selected temporary image (never a block device).
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

ssize_t pwrite(int fd, const void *buf, size_t n, off_t off)
{
    static ssize_t (*real_pwrite)(int, const void *, size_t, off_t);
    static int fired;
    if (!real_pwrite) real_pwrite = dlsym(RTLD_NEXT, "pwrite");
    ssize_t result = real_pwrite(fd, buf, n, off);
    const char *target = getenv("QSG_TEST_SIGNAL_IMAGE");
    const char *signum = getenv("QSG_TEST_SIGNAL");
    if (result <= 0 || fired || !target || !signum) return result;
    struct stat st;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode)) return result;
    char link[64], path[4096];
    snprintf(link, sizeof(link), "/proc/self/fd/%d", fd);
    ssize_t len = readlink(link, path, sizeof(path)-1);
    if (len < 0) return result;
    path[len] = 0;
    if (strcmp(target, path)) return result;
    fired = 1;
    int sig = atoi(signum);
    sigset_t mask, pending;
    if (sigprocmask(SIG_SETMASK, NULL, &mask) || sigismember(&mask, sig) != 1)
        _exit(91);
    if (raise(sig) || sigpending(&pending) || sigismember(&pending, sig) != 1)
        _exit(92);
    static const char msg[] = "TEST_SIGNAL_PENDING_AFTER_PWRITE\n";
    (void)write(2, msg, sizeof(msg)-1);
    return result;
}
