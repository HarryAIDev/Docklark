#include "SessionBridge.h"
#ifdef __APPLE__
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <sys/proc_info.h>
#include <libproc.h>
#include <fcntl.h>
#include <unistd.h>
#include <signal.h>
#include <string.h>
#include <stdlib.h>
#include <limits.h>
#include <errno.h>

static int bridge_socket(const char *path, int server) {
    struct sockaddr_un address = {0};
    if (!path || strlen(path) >= sizeof(address.sun_path)) { errno = ENAMETOOLONG; return -1; }
    address.sun_family = AF_UNIX; strcpy(address.sun_path, path);
    address.sun_len = sizeof(address);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0), one = 1;
    if (fd < 0) return -1;
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    if (server) {
        if (bind(fd, (struct sockaddr *)&address, sizeof(address)) || chmod(path, 0600) || listen(fd, 8)) {
            close(fd); return -1;
        }
        fcntl(fd, F_SETFL, O_NONBLOCK);
    } else if (connect(fd, (struct sockaddr *)&address, sizeof(address))) { close(fd); return -1; }
    return fd;
}
int xs_bridge_listen(const char *path) { return bridge_socket(path, 1); }
int xs_bridge_connect(const char *path) { return bridge_socket(path, 0); }
int32_t xs_bridge_peer_pid(int fd) {
    uid_t uid; gid_t gid; pid_t pid = 0; socklen_t size = sizeof(pid);
    if (getpeereid(fd, &uid, &gid) || uid != getuid() ||
        getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size)) return 0;
    return pid;
}
int xs_process_descends_from(int32_t pid, int32_t ancestor) {
    if (ancestor <= 1) return 0;
    for (int depth = 0; pid > 1 && depth < 64; depth++) {
        struct proc_bsdinfo info = {0};
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info) || info.pbi_uid != getuid()) return 0;
        if (pid == ancestor) return 1;
        pid = info.pbi_ppid;
    }
    return 0;
}
int xs_process_matches_executable(int32_t pid, const char *path) {
    char actual[PROC_PIDPATHINFO_MAXSIZE] = {0}, expected[PATH_MAX], resolved[PATH_MAX];
    return path && proc_pidpath(pid, actual, sizeof(actual)) > 0 && realpath(path, expected) &&
        realpath(actual, resolved) && strcmp(expected, resolved) == 0;
}
int xs_process_executable(int32_t pid, char *path, int size) {
    if (pid != getpid() || !path || size < 1) return 0;
    return proc_pidpath(pid, path, (uint32_t)size);
}
int xs_process_directory(int32_t pid, char *path, int size) {
    struct proc_vnodepathinfo info = {0};
    if (size < 1 || proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, sizeof(info)) != sizeof(info)) return 0;
    strlcpy(path, info.pvi_cdir.vip_path, size); return 1;
}
void xs_signal_terminal_session(int32_t leader, int signal_number) {
    // The host retains the unreaped LocalProcess until its exit callback. Only
    // descendants in this forkpty session are ours, including foreground jobs.
    if (leader <= 1 || getsid(leader) != leader || !xs_process_descends_from(leader, getpid())) return;
    int count = proc_listallpids(NULL, 0);
    if (count > 0 && count < 1000000) {
        pid_t *pids = calloc((size_t)count + 128, sizeof(pid_t));
        if (pids) {
            int found = proc_listallpids(pids, (count + 128) * sizeof(pid_t));
            for (int i = 0; i < found && i < count + 128; i++) {
                pid_t pid = pids[i];
                if (pid > 1 && pid != leader && getsid(pid) == leader && xs_process_descends_from(pid, leader)) kill(pid, signal_number);
            }
            free(pids);
        }
    }
    kill(leader, signal_number);
}
#else
int xs_bridge_listen(const char *path) { (void)path; return -1; }
int xs_bridge_connect(const char *path) { (void)path; return -1; }
int32_t xs_bridge_peer_pid(int fd) { (void)fd; return 0; }
int xs_process_descends_from(int32_t pid, int32_t ancestor) { (void)pid; (void)ancestor; return 0; }
int xs_process_matches_executable(int32_t pid, const char *path) { (void)pid; (void)path; return 0; }
int xs_process_executable(int32_t pid, char *path, int size) { (void)pid; (void)path; (void)size; return 0; }
int xs_process_directory(int32_t pid, char *path, int size) { (void)pid; (void)path; (void)size; return 0; }
void xs_signal_terminal_session(int32_t leader, int signal_number) { (void)leader; (void)signal_number; }
#endif
