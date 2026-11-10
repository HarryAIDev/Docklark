#ifndef DOCKLARK_SESSION_BRIDGE_H
#define DOCKLARK_SESSION_BRIDGE_H
#include <stdint.h>
int xs_bridge_listen(const char *path);
int xs_bridge_connect(const char *path);
int32_t xs_bridge_peer_pid(int fd);
int xs_process_descends_from(int32_t pid, int32_t ancestor);
int xs_process_matches_executable(int32_t pid, const char *path);
int xs_process_executable(int32_t pid, char *path, int size);
int xs_process_directory(int32_t pid, char *path, int size);
void xs_signal_terminal_session(int32_t leader, int signal_number);
#endif
