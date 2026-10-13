#include "CSafeFiles.h"
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <limits.h>

/* A pipe alone does not stop OpenSSH from reading /dev/tty. Create a new session.
 * Everything after fork is async-signal-safe: no Swift, Objective-C or allocation.
 * argv/environment must be prepared by the caller BEFORE this function runs. */
int xs_spawn_detached(const char *executable, char *const argv[], char *const environment[],
                      int input_fd, int output_fd, int error_fd) {
    if (!executable || !argv || !argv[0] || !environment ||
        input_fd < 3 || output_fd < 3 || error_fd < 3 ||
        fcntl(input_fd, F_GETFD) < 0 || fcntl(output_fd, F_GETFD) < 0 || fcntl(error_fd, F_GETFD) < 0) {
        errno = EINVAL;
        return -1;
    }
    long maximum = sysconf(_SC_OPEN_MAX);
    if (maximum < 0 || maximum > INT_MAX) { errno = EINVAL; return -1; }
    pid_t child = fork();
    if (child != 0) return (int)child;
    if (setsid() < 0 || dup2(input_fd, STDIN_FILENO) < 0 ||
        dup2(output_fd, STDOUT_FILENO) < 0 || dup2(error_fd, STDERR_FILENO) < 0) _exit(126);
    for (int fd = 3; fd < maximum; ++fd) close(fd);
    execve(executable, argv, environment);
    _exit(127);
}

int xs_wait_child(int pid) {
    if (pid <= 0) { errno = EINVAL; return -1; }
    int status;
    pid_t result;
    do { result = waitpid((pid_t)pid, &status, 0); } while (result < 0 && errno == EINTR);
    if (result < 0) return -1;
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return -1;
}
