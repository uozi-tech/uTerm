#include <CoreFoundation/CoreFoundation.h>
#include <Security/AuthorizationPlugin.h>
#include <Security/AuthorizationTags.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <os/log.h>
#include <poll.h>
#include <pwd.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/kauth.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/ucred.h>
#include <sys/un.h>
#include <unistd.h>

#define UTERM_UNLOCK_TIMEOUT_MS 150
#define UTERM_UNLOCK_REQUEST "UTERM_UNLOCK_V1\n"
#define UTERM_UNLOCK_ALLOW   "ALLOW\n"

typedef struct {
    const AuthorizationCallbacks *callbacks;
} UTermPlugin;

typedef struct {
    UTermPlugin *plugin;
    AuthorizationEngineRef engine;
} UTermMechanism;

static os_log_t uterm_unlock_log(void) {
    static os_log_t log = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        log = os_log_create("com.uozi.uTerm.LockUnlock", "plugin");
    });
    return log;
}

static int64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static int poll_until(int fd, short events, int64_t deadline) {
    for (;;) {
        int64_t rem = deadline - monotonic_ms();
        if (rem <= 0) {
            return 0;
        }
        int timeout_ms = rem > (int64_t)INT_MAX ? INT_MAX : (int)rem;
        struct pollfd pfd = { .fd = fd, .events = events, .revents = 0 };
        int pr = poll(&pfd, 1, timeout_ms);
        if (pr < 0 && errno == EINTR) {
            continue;
        }
        return pr;
    }
}

static bool resolve_console_user(const UTermMechanism *mech,
                                 uid_t *out_uid,
                                 gid_t *out_gid,
                                 char *out_home,
                                 size_t home_cap) {
    if (!mech || !mech->plugin || !mech->plugin->callbacks ||
        !out_uid || !out_gid || !out_home || home_cap == 0) {
        return false;
    }

    // Active GUI console user via SystemConfiguration is the sole authoritative identity.
    uid_t console_uid = 0;
    gid_t console_gid = 0;
    CFStringRef console_name = SCDynamicStoreCopyConsoleUser(NULL, &console_uid, &console_gid);
    if (!console_name) {
        return false;
    }
    CFRelease(console_name);
    if (console_uid == 0) {
        return false;
    }

    // If the authorization context specifies a username, it must match console_uid exactly.
    AuthorizationContextFlags flags = 0;
    const AuthorizationValue *value = NULL;
    if (mech->plugin->callbacks->GetContextValue(mech->engine, kAuthorizationEnvironmentUsername, &flags, &value) == errAuthorizationSuccess &&
        value && value->data && value->length > 0) {
        if (value->length >= 256) {
            return false;
        }
        char username[256];
        memcpy(username, value->data, value->length);
        username[value->length] = '\0';
        if (username[0] != '\0') {
            char ctx_buf[4096];
            struct passwd ctx_pwd;
            struct passwd *ctx_result = NULL;
            if (getpwnam_r(username, &ctx_pwd, ctx_buf, sizeof(ctx_buf), &ctx_result) != 0 ||
                ctx_result == NULL ||
                ctx_result->pw_uid != console_uid) {
                return false;
            }
        }
    }

    char pw_buf[4096];
    struct passwd pwd;
    struct passwd *result = NULL;
    if (getpwuid_r(console_uid, &pwd, pw_buf, sizeof(pw_buf), &result) != 0 ||
        result == NULL ||
        result->pw_uid != console_uid ||
        !result->pw_dir || result->pw_dir[0] != '/') {
        return false;
    }

    if (strlcpy(out_home, result->pw_dir, home_cap) >= home_cap) {
        return false;
    }
    *out_uid = console_uid;
    *out_gid = console_gid;
    return true;
}

static bool query_uterm_unlock_grant(uid_t console_uid, gid_t console_gid, const char *home_dir) {
    char sock_path[sizeof(((struct sockaddr_un *)0)->sun_path)];
    int n = snprintf(sock_path, sizeof(sock_path), "%s/Library/Application Support/uTerm/lu/s", home_dir);
    if (n <= 0 || (size_t)n >= sizeof(sock_path)) {
        return false;
    }

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return false;
    }

    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

    int cur_flags = fcntl(fd, F_GETFL, 0);
    if (cur_flags < 0 || fcntl(fd, F_SETFL, cur_flags | O_NONBLOCK) < 0) {
        close(fd);
        return false;
    }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlcpy(addr.sun_path, sock_path, sizeof(addr.sun_path)) >= sizeof(addr.sun_path)) {
        close(fd);
        return false;
    }

    int64_t deadline = monotonic_ms() + UTERM_UNLOCK_TIMEOUT_MS;

    // Temporarily assume the console user's thread credentials while traversing the user's home
    // directory for lstat() and connect(), then immediately restore process credentials.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (pthread_setugid_np(console_uid, console_gid) != 0) {
        close(fd);
        return false;
    }

    struct stat st;
    bool stat_ok = (lstat(sock_path, &st) == 0) &&
                   S_ISSOCK(st.st_mode) &&
                   st.st_uid == console_uid &&
                   (st.st_mode & (S_IWGRP | S_IWOTH)) == 0;

    int connect_rc = -1;
    int connect_errno = 0;
    if (stat_ok) {
        connect_rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
        if (connect_rc != 0) {
            connect_errno = errno;
        }
    }

    (void)pthread_setugid_np(KAUTH_UID_NONE, KAUTH_GID_NONE);
#pragma clang diagnostic pop

    if (!stat_ok) {
        os_log_info(uterm_unlock_log(), "grant socket not ready or invalid permissions");
        close(fd);
        return false;
    }

    if (connect_rc != 0) {
        if (connect_errno != EINPROGRESS && connect_errno != EAGAIN) {
            os_log_info(uterm_unlock_log(), "grant socket connect failed errno=%{public}d", connect_errno);
            close(fd);
            return false;
        }
        if (poll_until(fd, POLLOUT, deadline) <= 0) {
            os_log_error(uterm_unlock_log(), "grant socket connect timed out");
            close(fd);
            return false;
        }
        int sock_err = 0;
        socklen_t err_len = sizeof(sock_err);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &sock_err, &err_len) != 0 || sock_err != 0) {
            os_log_error(uterm_unlock_log(), "grant socket SO_ERROR=%{public}d", sock_err);
            close(fd);
            return false;
        }
    }

    // Verify the listening peer genuinely runs as the active console user.
    struct xucred cred;
    socklen_t cred_len = sizeof(cred);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &cred_len) != 0 ||
        cred_len != sizeof(cred) ||
        cred.cr_version != XUCRED_VERSION ||
        cred.cr_uid != console_uid) {
        os_log_error(uterm_unlock_log(), "grant socket peer UID mismatch");
        close(fd);
        return false;
    }

    // Send request
    const char *req = UTERM_UNLOCK_REQUEST;
    size_t req_len = strlen(req);
    size_t sent = 0;
    while (sent < req_len) {
        if (poll_until(fd, POLLOUT, deadline) <= 0) {
            close(fd);
            return false;
        }
        ssize_t w = send(fd, req + sent, req_len - sent, 0);
        if (w <= 0) {
            if (w < 0 && (errno == EAGAIN || errno == EINTR)) {
                continue;
            }
            close(fd);
            return false;
        }
        sent += (size_t)w;
    }

    // Read response (bounded by the same strict 150 ms total deadline)
    char resp[32];
    size_t got = 0;
    while (got < sizeof(resp) - 1) {
        if (poll_until(fd, POLLIN, deadline) <= 0) {
            break;
        }
        ssize_t r = recv(fd, resp + got, sizeof(resp) - 1 - got, 0);
        if (r > 0) {
            got += (size_t)r;
            resp[got] = '\0';
            if (strchr(resp, '\n') != NULL) {
                break;
            }
        } else if (r == 0) {
            break;
        } else if (errno == EAGAIN || errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
    close(fd);

    resp[got] = '\0';
    bool allowed = strcmp(resp, UTERM_UNLOCK_ALLOW) == 0;
    os_log_info(uterm_unlock_log(), "grant query completed allowed=%{public}d", allowed ? 1 : 0);
    return allowed;
}

static OSStatus plugin_destroy(AuthorizationPluginRef inPlugin) {
    free(inPlugin);
    return errAuthorizationSuccess;
}

static OSStatus mechanism_create(AuthorizationPluginRef inPlugin,
                                 AuthorizationEngineRef inEngine,
                                 AuthorizationMechanismId mechanismId,
                                 AuthorizationMechanismRef *outMechanism) {
    if (!inPlugin || !inEngine || !mechanismId || !outMechanism) {
        return errAuthorizationInternal;
    }
    if (strcmp(mechanismId, "invoke") != 0) {
        return errAuthorizationInternal;
    }
    UTermMechanism *mech = (UTermMechanism *)calloc(1, sizeof(UTermMechanism));
    if (!mech) {
        return errAuthorizationInternal;
    }
    mech->plugin = (UTermPlugin *)inPlugin;
    mech->engine = inEngine;
    *outMechanism = mech;
    return errAuthorizationSuccess;
}

static OSStatus mechanism_invoke(AuthorizationMechanismRef inMechanism) {
    UTermMechanism *mech = (UTermMechanism *)inMechanism;
    if (!mech || !mech->plugin || !mech->plugin->callbacks) {
        return errAuthorizationInternal;
    }

    uid_t console_uid = 0;
    gid_t console_gid = 0;
    char home_dir[512];
    bool allow = false;
    if (resolve_console_user(mech, &console_uid, &console_gid, home_dir, sizeof(home_dir))) {
        allow = query_uterm_unlock_grant(console_uid, console_gid, home_dir);
    }

    return mech->plugin->callbacks->SetResult(
        mech->engine,
        allow ? kAuthorizationResultAllow : kAuthorizationResultDeny
    );
}

static OSStatus mechanism_deactivate(AuthorizationMechanismRef inMechanism) {
    UTermMechanism *mech = (UTermMechanism *)inMechanism;
    if (!mech || !mech->plugin || !mech->plugin->callbacks) {
        return errAuthorizationInternal;
    }
    return mech->plugin->callbacks->DidDeactivate(mech->engine);
}

static OSStatus mechanism_destroy(AuthorizationMechanismRef inMechanism) {
    free(inMechanism);
    return errAuthorizationSuccess;
}

static const AuthorizationPluginInterface g_plugin_interface = {
    .version = kAuthorizationPluginInterfaceVersion,
    .PluginDestroy = plugin_destroy,
    .MechanismCreate = mechanism_create,
    .MechanismInvoke = mechanism_invoke,
    .MechanismDeactivate = mechanism_deactivate,
    .MechanismDestroy = mechanism_destroy,
};

__attribute__((visibility("default")))
OSStatus AuthorizationPluginCreate(const AuthorizationCallbacks *callbacks,
                                   AuthorizationPluginRef *outPlugin,
                                   const AuthorizationPluginInterface **outPluginInterface) {
    if (!callbacks || !outPlugin || !outPluginInterface) {
        return errAuthorizationInternal;
    }
    if (callbacks->version < kAuthorizationCallbacksVersion ||
        !callbacks->SetResult || !callbacks->DidDeactivate || !callbacks->GetContextValue) {
        return errAuthorizationInternal;
    }
    UTermPlugin *plugin = (UTermPlugin *)calloc(1, sizeof(UTermPlugin));
    if (!plugin) {
        return errAuthorizationInternal;
    }
    plugin->callbacks = callbacks;
    *outPlugin = plugin;
    *outPluginInterface = &g_plugin_interface;
    return errAuthorizationSuccess;
}
