#include "AskPassValidation.h"
#ifdef __APPLE__
#include <libproc.h>
#include <sys/proc_info.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#endif

int xs_is_ssh_askpass_child(int32_t application_pid, const char *application_executable) {
#ifdef __APPLE__
    if (application_pid <= 1 || application_executable == NULL) return 0;
    const pid_t ssh_pid = getppid();
    struct proc_bsdinfo ssh_info = {0}, app_info = {0};
    char ssh_path[PROC_PIDPATHINFO_MAXSIZE] = {0};
    char app_path[PROC_PIDPATHINFO_MAXSIZE] = {0};
    char expected[PATH_MAX], actual[PATH_MAX];
    if (proc_pidinfo(ssh_pid, PROC_PIDTBSDINFO, 0, &ssh_info, sizeof(ssh_info)) != sizeof(ssh_info) ||
        ssh_info.pbi_ppid != (uint32_t)application_pid || ssh_info.pbi_uid != getuid()) return 0;
    if (proc_pidpath(ssh_pid, ssh_path, sizeof(ssh_path)) <= 0 || strcmp(ssh_path, "/usr/bin/ssh") != 0) return 0;
    if (proc_pidinfo(application_pid, PROC_PIDTBSDINFO, 0, &app_info, sizeof(app_info)) != sizeof(app_info) ||
        app_info.pbi_uid != getuid()) return 0;
    if (proc_pidpath(application_pid, app_path, sizeof(app_path)) <= 0 ||
        realpath(application_executable, expected) == NULL || realpath(app_path, actual) == NULL) return 0;
    return strcmp(expected, actual) == 0;
#else
    (void)application_pid; (void)application_executable;
    return 0; /* macOS-only credential path: fail closed on every other platform. */
#endif
}
