#!/usr/bin/env python3
"""Add an in-app log HTTP server so the PC can pull the VM logs over usbmux.

Problem: Documents/winvm.log (QEMU / DXMT / Metal validation output) lives in the app
container, which the PC cannot reach (house_arrest refuses this TrollStore install with
InstallationLookupFailed; afc only sees /var/mobile/Media).  So far the log could only
be seen by launching the app through `dvt launch --stream` or by copying the file on the
iPad by hand.

Fix: on 127.0.0.1:18123 the app now serves its Documents folder read-only:

    pymobiledevice3 usbmux forward 18123 18123          (on the PC, usbmuxd -> device TCP)
    curl http://127.0.0.1:18123/list                    name<TAB>size per Documents entry
    curl http://127.0.0.1:18123/winvm.log               the current log
    curl http://127.0.0.1:18123/winvm.prev.log          the previous run

Any other path = Documents/<path>.  Loopback only, read-only, ".." rejected.  Started
from -[WinIOSBridge init] so it is reachable as soon as the app is open (also before the
VM starts); WINIOS_NO_LOG_HTTP=1 disables it.

Idempotent.  Usage: python3 apply_logsrv.py <src-root>
"""
import pathlib
import sys

INC_ANCHOR = "#include <unistd.h>\n"
INC_ADD = (
    "#include <sys/socket.h>\n"
    "#include <netinet/in.h>\n"
    "#include <arpa/inet.h>\n"
    "#include <pthread.h>\n"
    "#include <errno.h>\n"
    "#include <stdint.h>\n"
    "#include <string.h>\n"
)

CAP_END_ANCHOR = '''    fprintf(stderr, "winvm.log: stderr captured (mirrored to os_log)\\n");
}
'''

LOGHTTP_BLOCK = r'''/* ---- Log HTTP server (ours) ----------------------------------------------------------
   Serves the files in Documents read-only on 127.0.0.1:18123 so the PC can pull them over
   usbmux without touching the iPad:
       pymobiledevice3 usbmux forward 18123 18123
       curl http://127.0.0.1:18123/list
       curl http://127.0.0.1:18123/winvm.log
   "/list" = one "name<TAB>size" line per Documents entry; any other path is served as
   Documents/<path>.  Loopback only, read-only, no "..".  WINIOS_NO_LOG_HTTP turns it off. */
#define WINIOS_LOG_HTTP_PORT 18123
static char winios_log_http_docs[1024];
static void winios_log_http_reply(int fd, int code, const char *ctype, const void *body, size_t len) {
    char hdr[256];
    int n = snprintf(hdr, sizeof hdr,
                     "HTTP/1.0 %d %s\r\nContent-Type: %s\r\nContent-Length: %zu\r\nConnection: close\r\n\r\n",
                     code, code == 200 ? "OK" : (code == 404 ? "Not Found" : "Bad Request"), ctype, len);
    if (n > 0) {
        ssize_t off = 0;
        while (off < n) { ssize_t w = write(fd, hdr + off, (size_t)(n - off)); if (w <= 0) break; off += w; }
    }
    if (body && len) {
        ssize_t off = 0;
        while (off < (ssize_t)len) { ssize_t w = write(fd, (const char *)body + off, len - (size_t)off); if (w <= 0) break; off += w; }
    }
}
static void winios_log_http_conn(int fd) {
    @autoreleasepool {
        char req[1024];
        ssize_t n = read(fd, req, sizeof req - 1);
        if (n <= 0) return;
        req[n] = 0;
        char method[8], path[512];
        if (sscanf(req, "%7s %511s", method, path) != 2) return;
        char *q = strchr(path, '?');
        if (q) *q = 0;
        NSString *docs = [NSString stringWithUTF8String:winios_log_http_docs];
        if (strcmp(path, "/ping") == 0) { winios_log_http_reply(fd, 200, "text/plain", "pong\n", 5); return; }
        if (strcmp(path, "/list") == 0) {
            NSArray<NSString *> *items = [[[NSFileManager defaultManager] contentsOfDirectoryAtPath:docs error:nil]
                sortedArrayUsingSelector:@selector(compare:)];
            NSMutableString *out = [NSMutableString string];
            for (NSString *it in items) {
                NSDictionary *a = [[NSFileManager defaultManager] attributesOfItemAtPath:[docs stringByAppendingPathComponent:it] error:nil];
                [out appendFormat:@"%@\t%llu\n", it, [a[NSFileSize] unsignedLongLongValue]];
            }
            NSData *d = [out dataUsingEncoding:NSUTF8StringEncoding];
            winios_log_http_reply(fd, 200, "text/plain; charset=utf-8", d.bytes, d.length);
            return;
        }
        const char *rel = path[0] == '/' ? path + 1 : path;
        NSString *name = [NSString stringWithUTF8String:rel];
        if (!name.length || [name containsString:@".."]) {
            winios_log_http_reply(fd, 400, "text/plain", "bad path\n", 9);
            return;
        }
        NSString *full = [docs stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if (![[NSFileManager defaultManager] fileExistsAtPath:full isDirectory:&isDir] || isDir) {
            winios_log_http_reply(fd, 404, "text/plain", "not found\n", 10);
            return;
        }
        NSData *d = [NSData dataWithContentsOfFile:full];
        if (!d) { winios_log_http_reply(fd, 404, "text/plain", "unreadable\n", 11); return; }
        winios_log_http_reply(fd, 200, [name hasSuffix:@".png"] ? "image/png" : "application/octet-stream", d.bytes, d.length);
    }
}
static void *winios_log_http_main(void *arg) {
    int srv = (int)(intptr_t)arg;
    for (;;) {
        int c = accept(srv, NULL, NULL);
        if (c < 0) { if (errno == EINTR) continue; break; }
        winios_log_http_conn(c);
        close(c);
    }
    return NULL;
}
static void winios_log_http_start(NSString *docs) {
    static int started;
    if (started) return;
    started = 1;
    if (getenv("WINIOS_NO_LOG_HTTP")) return;
    strlcpy(winios_log_http_docs, docs.fileSystemRepresentation, sizeof winios_log_http_docs);
    int s = socket(AF_INET, SOCK_STREAM, 0);
    if (s < 0) return;
    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in a;
    memset(&a, 0, sizeof a);
    a.sin_family = AF_INET;
    a.sin_port = htons(WINIOS_LOG_HTTP_PORT);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(s, (struct sockaddr *)&a, sizeof a) != 0 || listen(s, 16) != 0) { close(s); return; }
    pthread_t th;
    if (pthread_create(&th, NULL, winios_log_http_main, (void *)(intptr_t)s) == 0) pthread_detach(th);
    else close(s);
}
'''

INIT_ANCHOR = '''        [nc addObserver:self selector:@selector(onAudioInterruption:) name:AVAudioSessionInterruptionNotification object:nil];
    }
    return self;
}'''
INIT_NEW = '''        [nc addObserver:self selector:@selector(onAudioInterruption:) name:AVAudioSessionInterruptionNotification object:nil];
    }
    winios_log_http_start([self documentsPath]);
    return self;
}'''


def patch(root: str) -> int:
    root = pathlib.Path(root)
    bridge = root / "ios/Sources/Native/winios_bridge.m"
    s = bridge.read_text(encoding="utf-8")

    # 1) headers
    if "#include <sys/socket.h>" not in s:
        assert INC_ANCHOR in s, "unistd.h include anchor not found (apply_stderrlog.py must run first)"
        s = s.replace(INC_ANCHOR, INC_ANCHOR + INC_ADD, 1)
        print("patched: includes sys/socket.h etc.")
    else:
        print("already patched: includes")

    # 2) the log HTTP server, right after winios_capture_stderr
    if "winios_log_http_start" not in s:
        assert CAP_END_ANCHOR in s, "winios_capture_stderr end anchor not found"
        assert s.count(CAP_END_ANCHOR) == 1, "winios_capture_stderr end not unique"
        s = s.replace(CAP_END_ANCHOR, CAP_END_ANCHOR + LOGHTTP_BLOCK, 1)
        print("patched: inserted winios_log_http_* after winios_capture_stderr")
    else:
        print("already patched: winios_log_http_start")

    # 3) start it from -[WinIOSBridge init]
    if "winios_log_http_start([self documentsPath]);" not in s:
        assert INIT_ANCHOR in s, "WinIOSBridge init end anchor not found"
        s = s.replace(INIT_ANCHOR, INIT_NEW, 1)
        print("patched: -[WinIOSBridge init] calls winios_log_http_start")
    else:
        print("already patched: init call")

    bridge.write_text(s, encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(patch(sys.argv[1] if len(sys.argv) > 1 else "."))