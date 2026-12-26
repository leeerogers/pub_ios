#ifndef CONCORD_IOS_H
#define CONCORD_IOS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ConcordIosOptions {
    uint32_t worker_threads;
    uint64_t memory_limit;
    uint64_t memory_safety_margin;
} ConcordIosOptions;

typedef bool (*ConcordDeliverCallback)(
    void * _Nullable context,
    const uint8_t * _Nullable data,
    size_t len
);

typedef void (*ConcordReleaseCallback)(void * _Nullable context);

/// Starts the Concord core once per process. Returns 0 when running, -1 on failure.
int32_t concord_start(const ConcordIosOptions * _Nullable options);

/// Reports iOS system memory pressure: 0 = none, 2 = warning, 3 = critical.
void concord_memory_pressure(int32_t level);

/// Opens an in-process JSON-RPC 2.0 session backed by C callbacks. Returns 0 on failure.
uint64_t concord_open_callback(
    ConcordDeliverCallback _Nonnull deliver,
    void * _Nullable context,
    ConcordReleaseCallback _Nullable release
);

/// Sends one UTF-8 JSON-RPC 2.0 message to `session`. Returns 1 when queued, 0 when closed/invalid.
int32_t concord_send(
    uint64_t session,
    const uint8_t * _Nullable data,
    size_t len
);

/// Closes an open session.
void concord_close(uint64_t session);

/// Adopts a duplicated utun file descriptor; Concord takes ownership and closes it when stopped.
/// Returns the handle (> 0) for `tun.start` (`{"kind":"inherited","handle":...}`), or 0 on failure.
uint64_t concord_adopt_fd(int32_t fd);

/// Optional Unix domain socket listener for cross-process IPC.
int32_t concord_listen(const char * _Nullable path, const char * _Nullable token);
void concord_listen_stop(void);

/// Locates the active Apple `com.apple.net.utun_control` socket descriptor in the current
/// PacketTunnel extension process without requiring `<sys/kern_control.h>` (omitted from iPhoneOS.sdk).
struct concord_ctl_info {
    uint32_t ctl_id;
    char ctl_name[96];
};

struct concord_sockaddr_ctl {
    uint8_t sc_len;
    uint8_t sc_family;
    uint16_t ss_sysaddr;
    uint32_t sc_id;
    uint32_t sc_unit;
    uint32_t sc_reserved[5];
};

#define CONCORD_CTLIOCGINFO _IOWR('N', 3, struct concord_ctl_info)
#ifndef AF_SYSTEM
#define AF_SYSTEM 32
#endif

static inline int32_t concord_find_utun_fd(void) {
    struct concord_ctl_info info;
    memset(&info, 0, sizeof(info));
    strncpy(info.ctl_name, "com.apple.net.utun_control", sizeof(info.ctl_name) - 1);

    for (int32_t fd = 0; fd <= 1024; ++fd) {
        struct concord_sockaddr_ctl addr;
        socklen_t len = (socklen_t)sizeof(addr);
        memset(&addr, 0, sizeof(addr));
        if (getpeername(fd, (struct sockaddr *)&addr, &len) != 0) {
            continue;
        }
        if (addr.sc_family != AF_SYSTEM) {
            continue;
        }
        if (info.ctl_id == 0) {
            if (ioctl(fd, CONCORD_CTLIOCGINFO, &info) != 0) {
                continue;
            }
        }
        if (addr.sc_id == info.ctl_id) {
            return fd;
        }
    }
    return -1;
}

#ifdef __cplusplus
}
#endif

#endif /* CONCORD_IOS_H */
