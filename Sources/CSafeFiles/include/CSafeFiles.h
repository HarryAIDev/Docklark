#ifndef XS_SAFE_FILES_H
#define XS_SAFE_FILES_H
#include <stdint.h>
#include "AskPassValidation.h"
#include "SessionBridge.h"
int xs_open_read(const char *path, int64_t *size);
int xs_open_directory(const char *path);
int xs_create_at(int directory, const char *name);
int xs_publish_at(int directory, const char *temporary, const char *destination);
int xs_unlink_at(int directory, const char *name);
int xs_catalog_lock(const char *path);
int xs_publish_directory_at(int directory, const char *temporary, const char *destination);
int xs_spawn_detached(const char *executable, char *const argv[], char *const environment[],
                      int input_fd, int output_fd, int error_fd);
int xs_wait_child(int pid);
#endif
