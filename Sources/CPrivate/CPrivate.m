// SwiftPM needs one source file per C target; declarations live in include/CPrivate.h.
#import "CPrivate.h"

static const int vscreenSandboxFilterNone = 0;
static const int vscreenSandboxFilterPath = 1;
static const int vscreenSandboxCheckNoReport = 0x40000000;

int vscreen_sandbox_check_any(pid_t pid) {
    return sandbox_check(pid, NULL, vscreenSandboxFilterNone);
}

int vscreen_sandbox_check_path(pid_t pid, const char *operation, const char *path) {
    return sandbox_check(pid, operation, vscreenSandboxFilterPath | vscreenSandboxCheckNoReport, path);
}
