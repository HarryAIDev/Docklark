// Packaging-only helper. Finder's icvp needs a Carbon Alias, not a URL bookmark.
// Both endpoints must exist on the mounted installer; no Finder automation is used.
#include <CoreServices/CoreServices.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

static int fail(const char *operation, long status) {
    fprintf(stderr, "DMG alias: %s failed (%ld)\n", operation, status);
    return 1;
}

int main(int argc, char **argv) {
    if (argc != 5 || (strcmp(argv[1], "create") && strcmp(argv[1], "verify"))) {
        fprintf(stderr, "Usage: dmg-alias create|verify FROM_FILE IMAGE ALIAS_DATA\n");
        return 2;
    }
    struct stat from_stat, image_stat;
    if (stat(argv[2], &from_stat) || stat(argv[3], &image_stat) ||
        !S_ISREG(from_stat.st_mode) || !S_ISREG(image_stat.st_mode) || from_stat.st_dev != image_stat.st_dev)
        return fail("same-volume regular files", -1);
    FSRef from, image, resolved;
    OSStatus status = FSPathMakeRef((const UInt8 *)argv[2], &from, NULL);
    if (status) return fail("source reference", status);
    status = FSPathMakeRef((const UInt8 *)argv[3], &image, NULL);
    if (status) return fail("image reference", status);
    AliasHandle alias = NULL;
    if (!strcmp(argv[1], "create")) {
        status = FSNewAlias(&from, &image, &alias);
        if (status || !alias) return fail("create", status);
        Size size = GetHandleSize((Handle)alias);
        FILE *output = fopen(argv[4], "wb");
        if (!output) { DisposeHandle((Handle)alias); return fail("open output", -1); }
        int ok = size > 0 && fwrite(*alias, 1, (size_t)size, output) == (size_t)size;
        if (fclose(output)) ok = 0;
        DisposeHandle((Handle)alias);
        return ok ? 0 : fail("write", -1);
    }
    FILE *input = fopen(argv[4], "rb");
    if (!input) return fail("open input", -1);
    unsigned char data[65537];
    size_t count = fread(data, 1, sizeof(data), input);
    int bad = ferror(input); fclose(input);
    if (bad || count < 150 || count > 65535) return fail("alias length", -1);
    status = PtrToHand(data, (Handle *)&alias, (Size)count);
    if (status) return fail("alias allocation", status);
    Boolean changed = false;
    status = FSResolveAliasWithMountFlags(&from, alias, &resolved, &changed, kResolveAliasFileNoUI);
    if (!status) status = FSCompareFSRefs(&resolved, &image);
    DisposeHandle((Handle)alias);
    if (status) return fail("resolve on final volume", status);
    puts("PASS DMG background alias resolves to the image on this mounted volume.");
    return 0;
}
