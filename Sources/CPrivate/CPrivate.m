// SwiftPM needs one source file per C target; declarations live in include/CPrivate.h.
#import "CPrivate.h"
#include <bsm/libbsm.h>
#include <libproc.h>
#include <sys/socket.h>
#include <sys/un.h>

static const int vscreenSandboxFilterNone = 0;
static const int vscreenSandboxFilterPath = 1;
static const int vscreenSandboxCheckNoReport = 0x40000000;

int vscreen_sandbox_check_any(pid_t pid) {
    return sandbox_check(pid, NULL, vscreenSandboxFilterNone);
}

int vscreen_sandbox_check_path(pid_t pid, const char *operation, const char *path) {
    return sandbox_check(pid, operation, vscreenSandboxFilterPath | vscreenSandboxCheckNoReport, path);
}

struct vscreen_uniqidentifierinfo {
    uint8_t p_uuid[16];
    uint64_t p_uniqueid;
    uint64_t p_puniqueid;
    int32_t p_idversion;
    int32_t p_orig_ppidversion;
    uint64_t p_reserve2;
    uint64_t p_reserve3;
};

static const int vscreenProcPidUniqIdentifierInfo = 17;

int vscreen_peer_token(int fd, audit_token_t *token) {
    socklen_t length = sizeof(*token);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, token, &length) != 0) return -1;
    return length == sizeof(*token) ? 0 : -1;
}

int vscreen_sandbox_check_token_any(const audit_token_t *token) {
    return sandbox_check_by_audit_token(*token, NULL, vscreenSandboxFilterNone);
}

int vscreen_sandbox_check_token_path(const audit_token_t *token, const char *operation, const char *path) {
    return sandbox_check_by_audit_token(*token, operation, vscreenSandboxFilterPath | vscreenSandboxCheckNoReport, path);
}

pid_t vscreen_audit_token_pid(const audit_token_t *token) {
    return audit_token_to_pid(*token);
}

int vscreen_audit_token_pidversion(const audit_token_t *token) {
    return audit_token_to_pidversion(*token);
}

int vscreen_pid_version(pid_t pid, int *version) {
    struct vscreen_uniqidentifierinfo info;
    int size = (int)sizeof(info);
    if (proc_pidinfo(pid, vscreenProcPidUniqIdentifierInfo, 0, &info, size) != size) return -1;
    *version = info.p_idversion;
    return 0;
}
