#ifndef DOCKLARK_ASKPASS_VALIDATION_H
#define DOCKLARK_ASKPASS_VALIDATION_H
#include <stdint.h>
/* Only a /usr/bin/ssh child of the expected Docklark executable may read a credential. */
int xs_is_ssh_askpass_child(int32_t application_pid, const char *application_executable);
#endif
