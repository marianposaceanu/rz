// Streaming LZ4 frames and macOS interfaces used by the compiled CLI.
#include <limits.h>
#include <locale.h>
#include <lz4file.h>
#include <mach-o/dyld.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <wchar.h>

const char *rz_executable(void) {
    static char path[PATH_MAX];
    uint32_t size = sizeof(path);
    return _NSGetExecutablePath(path, &size) == 0 ? path : "";
}

int rz_columns(int fd) {
    struct winsize size;
    setlocale(LC_CTYPE, "UTF-8");
    return ioctl(fd, TIOCGWINSZ, &size) == 0 ? size.ws_col : 0;
}

int rz_compress(const char *source, const char *destination) {
    FILE *in = fopen(source, "rb");
    if (!in) return -1;
    FILE *out = fopen(destination, "wbx");
    if (!out) { fclose(in); return -1; }

    struct stat info;
    LZ4F_preferences_t prefs = {0};
    prefs.frameInfo.contentChecksumFlag = LZ4F_contentChecksumEnabled;
    if (fstat(fileno(in), &info) == 0) prefs.frameInfo.contentSize = info.st_size;
    LZ4_writeFile_t *frame = NULL;
    int failed = LZ4F_isError(LZ4F_writeOpen(&frame, out, &prefs));
    if (!failed) {
        char buffer[65536];
        size_t n;
        while ((n = fread(buffer, 1, sizeof(buffer), in)) > 0) {
            if (LZ4F_isError(LZ4F_write(frame, buffer, n))) {
                failed = 1;
                break;
            }
        }
        failed |= LZ4F_isError(LZ4F_writeClose(frame)) || ferror(in);
    }
    fclose(in);
    failed |= fclose(out) != 0;
    return failed;
}

int rz_replay(const char *path, int compressed) {
    FILE *in = fopen(path, "rb");
    if (!in) return -1;
    LZ4_readFile_t *frame = NULL;
    int failed = compressed && LZ4F_isError(LZ4F_readOpen(&frame, in));
    if (!failed) {
        char buffer[65536];
        size_t n;
        while ((n = compressed ? LZ4F_read(frame, buffer, sizeof(buffer))
                               : fread(buffer, 1, sizeof(buffer), in)) > 0) {
            if (LZ4F_isError(n) || fwrite(buffer, 1, n, stdout) != n) {
                failed = 1;
                break;
            }
        }
        if (compressed) failed |= LZ4F_isError(LZ4F_readClose(frame));
        failed |= ferror(in) || fflush(stdout) != 0;
    }
    fclose(in);
    return failed;
}
