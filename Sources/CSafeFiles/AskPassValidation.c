#include "AskPassValidation.h"
#ifdef __APPLE__
#include <libproc.h>
#include <sys/proc_info.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#endif

int xs_validate_askpass_peer(int32_t helper_pid, int32_t ssh_pid, int32_t application_pid,
                           const char *application_executable) {
#ifdef __APPLE__
    if (helper_pid <= 1 || ssh_pid <= 1 || application_pid != getpid() || !application_executable) return 0;
    struct proc_bsdinfo helper = {0}, ssh = {0};
    char helper_path[PROC_PIDPATHINFO_MAXSIZE] = {0}, ssh_path[PROC_PIDPATHINFO_MAXSIZE] = {0};
    char expected[PATH_MAX], actual[PATH_MAX];
    if (proc_pidinfo(helper_pid, PROC_PIDTBSDINFO, 0, &helper, sizeof(helper)) != sizeof(helper) ||
        helper.pbi_uid != getuid() || helper.pbi_ppid != (uint32_t)ssh_pid ||
        proc_pidinfo(ssh_pid, PROC_PIDTBSDINFO, 0, &ssh, sizeof(ssh)) != sizeof(ssh) ||
        ssh.pbi_uid != getuid() || ssh.pbi_ppid != (uint32_t)application_pid) return 0;
    return proc_pidpath(ssh_pid, ssh_path, sizeof(ssh_path)) > 0 && strcmp(ssh_path, "/usr/bin/ssh") == 0 &&
        proc_pidpath(helper_pid, helper_path, sizeof(helper_path)) > 0 &&
        realpath(application_executable, expected) && realpath(helper_path, actual) && strcmp(expected, actual) == 0;
#else
    (void)helper_pid; (void)ssh_pid; (void)application_pid; (void)application_executable;
    return 0;
#endif
}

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
