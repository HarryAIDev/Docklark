#ifndef DOCKLARK_ASKPASS_VALIDATION_H
#define DOCKLARK_ASKPASS_VALIDATION_H
#include <stdint.h>
/* Only a /usr/bin/ssh child of the expected Docklark executable may read a credential. */
int xs_is_ssh_askpass_child(int32_t application_pid, const char *application_executable);
/* Broker-side check: this exact helper must be a direct child of our registered SSH PID. */
int xs_validate_askpass_peer(int32_t helper_pid, int32_t ssh_pid, int32_t application_pid,
                           const char *application_executable);
#endif
