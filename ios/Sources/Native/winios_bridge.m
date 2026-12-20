/* SPDX-License-Identifier: GPL-2.0-or-later */
#import "winios_bridge.h"
#include "virtio_gpu3d.h"

#include "hvsparse.h"
#include "fb_display.h"
#include <sys/sysctl.h>
#include "share.h"
#include "winios_jit.h"
#include "winios_pairjit.h"
#include "winvm.h"

#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#include <mach/mach_time.h>
#include <time.h> /* v23: clock_gettime/nanosleep for bench */
#include <os/lock.h>
#include <os/log.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <pthread.h>
#include <errno.h>
#include <stdint.h>
#include <string.h>
#include <sys/resource.h>
#include <dirent.h>
#include <sys/stat.h>
#include <sys/time.h> /* v25: SO_RCVTIMEO */
#include <dlfcn.h>
#include <spawn.h>
#include <sys/wait.h>

static WinIOSBridge *s_shared_bridge = nil;

@interface WinIOSBridge () {
    BOOL _vmRunning;
    BOOL _unpacking;
    double _unpackProgress;
    NSString *_vmStatus;
    dispatch_queue_t _diagQueue;
    dispatch_source_t _diagTimer;
    CFAbsoluteTime _bootStartTime;
    uint64_t _configuredRamMB;
    int _configuredCPUs;
    CAMetalLayer *__weak _pendingLayer;
    uint64_t _diagTickCount;
    uint64_t _lastMachTicks;
    uint64_t _lastWfiTicks;
    double _lastWfiIdlePct;

    os_unfair_lock _metricsLock;
    CGSize _screenSizePts;
    uint32_t _gpuPrefW, _gpuPrefH;
    CGSize _displayViewPts;
    uint64_t _gpuPrefToken;
    BOOL _hiDPIDisplay;
    CGFloat _screenScale;
    NSInteger _hingeStatus;
    double _hingeAngleDegrees;
}
- (void)handleVMExitWithReason:(NSString *)reason;
- (void)updateUnpackProgress:(double)frac;
- (void)startDiagTimer;
- (void)stopDiagTimer;
@end

static void vm_exit_trampoline(int reason) {
    NSString *r = [NSString stringWithUTF8String:hv_winvm_reason_name(reason)];
    dispatch_async(dispatch_get_main_queue(), ^{
        [s_shared_bridge handleVMExitWithReason:r];
    });
}

typedef struct UnpackCtx {
    __unsafe_unretained WinIOSBridge *bridge;
    CFAbsoluteTime lastUpdate;
} UnpackCtx;

static void unpack_progress_cb(uint64_t done, uint64_t total, void *opaque) {
    UnpackCtx *ctx = (UnpackCtx *)opaque;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (done < total && now - ctx->lastUpdate < 0.2) return;
    ctx->lastUpdate = now;
    double frac = total ? (double)done / (double)total : 0.0;
    WinIOSBridge *b = ctx->bridge;
    dispatch_async(dispatch_get_main_queue(), ^{
        [b updateUnpackProgress:frac];
    });
}

/* On the device stderr goes nowhere useful (LiveContainer hands the app a pipe nobody reads): keep
   it in Documents/winvm.log (the previous run in winvm.prev.log) so a problem can be read
   afterwards. Set WINIOS_CONSOLE to leave stderr on the console instead. */
/* Documents/env.txt: KEY=VALUE lines set as environment variables before the machine starts, for
   switching diagnostics on a device that cannot be launched with an environment (LiveContainer).
   Lines starting with # are ignored. */
static void winios_load_env_file(NSString *docs) {
    NSString *text = [NSString stringWithContentsOfFile:[docs stringByAppendingPathComponent:@"env.txt"]
                                               encoding:NSUTF8StringEncoding error:nil];
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        NSRange eq = [line rangeOfString:@"="];
        if (!line.length || [line hasPrefix:@"#"] || eq.location == NSNotFound || eq.location == 0) continue;
        setenv([line substringToIndex:eq.location].UTF8String, [line substringFromIndex:eq.location + 1].UTF8String, 1);
    }
}

/* What the device's GPU offers, once per run, for comparing devices from their logs. */
/* v20: why is there no Metal device?  Diagnose, do not guess: uid, env, the per-user
   Darwin cache/temp dirs Metal would use, and Metal's own device list (looked up with dlsym so
   this never adds a link dependency). */
static void winios_log_metal_diag(void) {
    fprintf(stderr, "metal-diag: uid=%d euid=%d TMPDIR=%s HOME=%s\n", (int)getuid(), (int)geteuid(),
            getenv("TMPDIR") ?: "(null)", getenv("HOME") ?: "(null)");
    char cbuf[512];
    errno = 0;
    size_t n = confstr(_CS_DARWIN_USER_CACHE_DIR, cbuf, sizeof cbuf);
    if (n > 0) { int wrc = access(cbuf, W_OK | X_OK); fprintf(stderr, "metal-diag: darwin_user_cache_dir=%s access=%d errno=%d\n", cbuf, wrc, errno); }
    errno = 0;
    n = confstr(_CS_DARWIN_USER_TEMP_DIR, cbuf, sizeof cbuf);
    if (n > 0) { int wrc = access(cbuf, W_OK | X_OK); fprintf(stderr, "metal-diag: darwin_user_temp_dir=%s access=%d errno=%d\n", cbuf, wrc, errno); }
    NSArray *(*copyAll)(void) = (NSArray *(*)(void))dlsym(RTLD_DEFAULT, "MTLCopyAllDevices");
    if (copyAll) {
        @try {
            NSArray *a = copyAll();
            fprintf(stderr, "metal-diag: MTLCopyAllDevices -> %lu\n", (unsigned long)(a ? a.count : 0));
        } @catch (id e) {
            fprintf(stderr, "metal-diag: MTLCopyAllDevices threw\n");
        }
    } else {
        fprintf(stderr, "metal-diag: MTLCopyAllDevices symbol absent\n");
    }
}

static void winios_log_gpu_caps(void) {
    id<MTLDevice> d = MTLCreateSystemDefaultDevice();
    if (!d) { fprintf(stderr, "metal: no device\n"); winios_log_metal_diag(); return; }
    int fam = 0;
    for (int f = 1; f <= 12; f++) if ([d supportsFamily:(MTLGPUFamily)(1000 + f)]) fam = f; /* MTLGPUFamilyApple1 = 1001 */
    fprintf(stderr, "metal: %s apple%d bc=%d float32filter=%d rwtier=%d argbuf=%d maxbuf=%lluMB unified=%d\n",
            d.name.UTF8String, fam, (int)d.supportsBCTextureCompression, (int)d.supports32BitFloatFiltering,
            (int)d.readWriteTextureSupport, (int)d.argumentBuffersSupport,
            (unsigned long long)(d.maxBufferLength >> 20), (int)d.hasUnifiedMemory);
}

static int winios_log_to_file;
/* Reader for the stderr pipe (ours): copies every byte to winvm.log and mirrors each
   complete line to os_log, so the log can also be followed live with syslog live. */
static void winios_stderr_pump(int logfd, int readfd) {
    static char buf[4096];
    static char line[1000];
    size_t llen = 0;
    for (;;) {
        ssize_t n = read(readfd, buf, sizeof buf);
        if (n <= 0) break;
        if (logfd >= 0) {
            ssize_t off = 0;
            while (off < n) {
                ssize_t w = write(logfd, buf + off, (size_t)(n - off));
                if (w <= 0) break;
                off += w;
            }
        }
        for (ssize_t i = 0; i < n; i++) {
            char c = buf[i];
            if (c == '\n' || llen >= sizeof line - 1) {
                line[llen] = 0;
                os_log(OS_LOG_DEFAULT, "[winvm] %{public}s", line);
                llen = 0;
            } else if (c != '\r') {
                line[llen++] = c;
            }
        }
    }
}
static void winios_capture_stderr(NSString *docs) {
    static int done;
    if (done) return;
    done = 1;
    if (getenv("WINIOS_CONSOLE")) return; /* a developer reading devicectl --console */
    NSString *log = [docs stringByAppendingPathComponent:@"winvm.log"];
    NSString *prev = [docs stringByAppendingPathComponent:@"winvm.prev.log"];
    rename(log.fileSystemRepresentation, prev.fileSystemRepresentation);
    int logfd = open(log.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    int p[2];
    if (logfd < 0 || pipe(p) != 0) {
        if (logfd >= 0) close(logfd);
        return;
    }
    if (p[1] != STDERR_FILENO) {
        dup2(p[1], STDERR_FILENO);
        close(p[1]);
    }
    setvbuf(stderr, NULL, _IOLBF, 0);
    winios_log_to_file = 1;
    int rfd = p[0];
    dispatch_queue_t q = dispatch_queue_create("me.ammaar.windowsios.stderr", DISPATCH_QUEUE_SERIAL);
    dispatch_async(q, ^{ winios_stderr_pump(logfd, rfd); });
    fprintf(stderr, "winvm.log: stderr captured (mirrored to os_log)\n");
}
/* ---- Log HTTP server (ours) ----------------------------------------------------------
   v25: log HTTP read/write control channel.  Serves Documents/ on 127.0.0.1:18123 (and
   0.0.0.0:18124 on the LAN) and now also WRITES, so the PC can drive diagnostics and repairs
   inside Windows without touching the iPad:
       GET    /list                  one "name<TAB>size" line per Documents entry
       GET    /ping                  "pong"
       GET    /<path>                file contents (Documents/<path>)
       PUT|POST /<path>              body (Content-Length, <= 64 MiB) -> Documents/<path>
       DELETE /<path>                remove Documents/<path>
   One detached thread per connection with a 20 s socket timeout: in v14-v24 the single
   accept->read loop blocked in read() forever as soon as one client stalled.
   WINIOS_NO_LOG_HTTP turns both servers off. */
#define WINIOS_LOG_HTTP_PORT 18123
#define WINIOS_LOG_HTTP_LAN_PORT 18124
#define WINIOS_HTTP_MAX_BODY (64u << 20)
static char winios_log_http_docs[1024];
static void winios_log_http_reply(int fd, int code, const char *ctype, const void *body, size_t len) {
    const char *reason = code == 200 ? "OK" : code == 201 ? "Created" : code == 204 ? "No Content"
                       : code == 400 ? "Bad Request" : code == 404 ? "Not Found"
                       : code == 405 ? "Method Not Allowed" : code == 413 ? "Payload Too Large"
                       : "Internal Server Error";
    char hdr[256];
    int n = snprintf(hdr, sizeof hdr,
                     "HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %zu\r\nConnection: close\r\n\r\n",
                     code, reason, ctype, len);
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
        struct timeval tv = { 20, 0 };
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
        NSMutableData *req = [NSMutableData data];
        char buf[16384];
        NSInteger hdrEnd = -1;
        size_t contentLength = 0;
        NSData *sep = [NSData dataWithBytes:"\r\n\r\n" length:4];
        for (;;) {
            if (hdrEnd >= 0 && req.length >= (NSUInteger)hdrEnd + 4 + contentLength) break;
            ssize_t n = read(fd, buf, sizeof buf);
            if (n <= 0) break;
            [req appendBytes:buf length:(NSUInteger)n];
            if (hdrEnd < 0) {
                NSRange r = [req rangeOfData:sep options:0 range:NSMakeRange(0, req.length)];
                if (r.location != NSNotFound) {
                    hdrEnd = (NSInteger)r.location;
                    NSString *head = [[NSString alloc] initWithBytes:req.bytes length:(NSUInteger)hdrEnd encoding:NSISOLatin1StringEncoding];
                    for (NSString *line in [head componentsSeparatedByString:@"\r\n"]) {
                        NSRange c = [line rangeOfString:@":"];
                        if (c.location != NSNotFound &&
                            [[[line substringToIndex:c.location] lowercaseString] isEqualToString:@"content-length"])
                            contentLength = (size_t)strtoull([[line substringFromIndex:c.location + 1] UTF8String], NULL, 10);
                    }
                    if (contentLength > WINIOS_HTTP_MAX_BODY) {
                        winios_log_http_reply(fd, 413, "text/plain", "too large\n", 10);
                        return;
                    }
                    if ([head.lowercaseString rangeOfString:@"100-continue"].location != NSNotFound) {
                        const char *cont = "HTTP/1.1 100 Continue\r\n\r\n";
                        ssize_t w = write(fd, cont, strlen(cont));
                        (void)w;
                    }
                } else if (req.length > 65536) {
                    return;
                }
            }
        }
        if (hdrEnd < 0) return;
        NSString *head = [[NSString alloc] initWithBytes:req.bytes length:(NSUInteger)hdrEnd encoding:NSISOLatin1StringEncoding];
        NSArray<NSString *> *lines = [head componentsSeparatedByString:@"\r\n"];
        NSArray<NSString *> *parts = lines.count ? [lines[0] componentsSeparatedByString:@" "] : @[];
        if (parts.count < 2) return;
        NSString *method = [parts[0] uppercaseString];
        NSString *path = parts[1];
        NSRange q = [path rangeOfString:@"?"];
        if (q.location != NSNotFound) path = [path substringToIndex:q.location];
        NSString *docs = [NSString stringWithUTF8String:winios_log_http_docs];
        NSFileManager *fm = [NSFileManager defaultManager];
        if ([path isEqualToString:@"/ping"]) { winios_log_http_reply(fd, 200, "text/plain", "pong\n", 5); return; }
        if ([path isEqualToString:@"/list"]) {
            NSArray<NSString *> *items = [[fm contentsOfDirectoryAtPath:docs error:nil]
                sortedArrayUsingSelector:@selector(compare:)];
            NSMutableString *out = [NSMutableString string];
            for (NSString *it in items) {
                NSDictionary *a = [fm attributesOfItemAtPath:[docs stringByAppendingPathComponent:it] error:nil];
                [out appendFormat:@"%@\t%llu\n", it, [a[NSFileSize] unsignedLongLongValue]];
            }
            NSData *d = [out dataUsingEncoding:NSUTF8StringEncoding];
            winios_log_http_reply(fd, 200, "text/plain; charset=utf-8", d.bytes, d.length);
            return;
        }
        NSString *rel = [path hasPrefix:@"/"] ? [path substringFromIndex:1] : path;
        if (!rel.length || [rel containsString:@".."] || [rel hasPrefix:@"/"]) {
            winios_log_http_reply(fd, 400, "text/plain", "bad path\n", 9);
            return;
        }
        NSString *full = [docs stringByAppendingPathComponent:rel];
        if ([method isEqualToString:@"PUT"] || [method isEqualToString:@"POST"]) {
            NSUInteger bodyOff = (NSUInteger)hdrEnd + 4;
            NSUInteger avail = req.length > bodyOff ? req.length - bodyOff : 0;
            if (avail < contentLength) {
                winios_log_http_reply(fd, 400, "text/plain", "short body\n", 11);
                return;
            }
            NSData *body = [NSData dataWithBytes:(const uint8_t *)req.bytes + bodyOff length:contentLength];
            [fm createDirectoryAtPath:[full stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
            NSError *err = nil;
            if ([body writeToFile:full options:NSDataWritingAtomic error:&err]) {
                NSString *ok = [NSString stringWithFormat:@"ok %zu\n", contentLength];
                winios_log_http_reply(fd, 200, "text/plain", ok.UTF8String, ok.length);
            } else {
                NSString *msg = [NSString stringWithFormat:@"write failed: %@\n", err.localizedDescription ?: @"?"];
                winios_log_http_reply(fd, 500, "text/plain", msg.UTF8String, strlen(msg.UTF8String));
            }
            return;
        }
        if ([method isEqualToString:@"DELETE"]) {
            NSError *err = nil;
            if ([fm removeItemAtPath:full error:&err]) {
                winios_log_http_reply(fd, 200, "text/plain", "deleted\n", 8);
            } else {
                NSString *msg = [NSString stringWithFormat:@"delete failed: %@\n", err.localizedDescription ?: @"?"];
                winios_log_http_reply(fd, 404, "text/plain", msg.UTF8String, strlen(msg.UTF8String));
            }
            return;
        }
        if (![method isEqualToString:@"GET"] && ![method isEqualToString:@"HEAD"]) {
            winios_log_http_reply(fd, 405, "text/plain", "GET/PUT/DELETE only\n", 21);
            return;
        }
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) {
            winios_log_http_reply(fd, 404, "text/plain", "not found\n", 10);
            return;
        }
        NSData *d = [NSData dataWithContentsOfFile:full];
        if (!d) { winios_log_http_reply(fd, 404, "text/plain", "unreadable\n", 11); return; }
        winios_log_http_reply(fd, 200, [rel hasSuffix:@".png"] ? "image/png" : "application/octet-stream", d.bytes, d.length);
    }
}
static void *winios_log_http_thread(void *arg) {
    int c = (int)(intptr_t)arg;
    winios_log_http_conn(c);
    close(c);
    return NULL;
}
static void *winios_log_http_main(void *arg) {
    int srv = (int)(intptr_t)arg;
    for (;;) {
        int c = accept(srv, NULL, NULL);
        if (c < 0) { if (errno == EINTR) continue; break; }
        pthread_t th;
        pthread_attr_t at;
        pthread_attr_init(&at);
        pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
        pthread_attr_setstacksize(&at, 512 * 1024);
        if (pthread_create(&th, &at, winios_log_http_thread, (void *)(intptr_t)c) != 0) {
            winios_log_http_conn(c);
            close(c);
        }
        pthread_attr_destroy(&at);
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
    if (bind(s, (struct sockaddr *)&a, sizeof a) != 0 || listen(s, 64) != 0) { close(s); return; }
    pthread_t th;
    if (pthread_create(&th, NULL, winios_log_http_main, (void *)(intptr_t)s) == 0) pthread_detach(th);
    else close(s);
}
/* v19: same Documents server on 0.0.0.0:18124 so the PC can pull the logs over the local Wi-Fi
   when usbmux is down (127.0.0.1:18123 stays as it was). */
static void winios_log_http_lan_start(NSString *docs) {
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
    a.sin_port = htons(WINIOS_LOG_HTTP_LAN_PORT);
    a.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(s, (struct sockaddr *)&a, sizeof a) != 0 || listen(s, 64) != 0) { close(s); return; }
    pthread_t th;
    if (pthread_create(&th, NULL, winios_log_http_main, (void *)(intptr_t)s) == 0) pthread_detach(th);
    else close(s);
    fprintf(stderr, "winios: log HTTP also on 0.0.0.0:%d\n", WINIOS_LOG_HTTP_LAN_PORT);
}

/* ---- fd budget (ours) ----------------------------------------------------------------
   iPadOS starts an app with a small RLIMIT_NOFILE; the 3D stack (one kqueue per Neptune
   event, one pipe per exported event fd, one shm fd per shared texture) runs it out in the
   first minute of a 3D boot: kqueue()/pipe()/shm_open()/slirp/ctx-create/blob-create then
   all fail with EMFILE -> laggy 3D, black browser, and the guard "ok" write fails too.
   Raise the soft limit as far as the hard limit allows (10240) and keep reporting both. */
static int winios_fd_count(void) {
    DIR *d = opendir("/dev/fd");
    if (!d) return -1;
    int n = 0;
    struct dirent *e;
    while ((e = readdir(d)) != NULL) {
        if (e->d_name[0] == '.') continue; /* ".", ".." (and the dir fd is not listed on Darwin) */
        n++;
    }
    closedir(d);
    return n;
}
static void winios_nofile_report(const char *where) {
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) != 0) {
        fprintf(stderr, "winvm: nofile[%s] getrlimit failed: %s (open fds %d)\n", where, strerror(errno), winios_fd_count());
        return;
    }
    fprintf(stderr, "winvm: nofile[%s] cur=%llu max=%llu open_fds=%d\n", where,
            (unsigned long long)rl.rlim_cur, (unsigned long long)rl.rlim_max, winios_fd_count());
}
static void winios_raise_nofile(const char *where) {
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) != 0) return;
    const rlim_t want = 10240;
    if (rl.rlim_cur < want) {
        rlim_t target = want;
        if (rl.rlim_max != RLIM_INFINITY && rl.rlim_max < want) {
            struct rlimit up = { want, want };
            if (setrlimit(RLIMIT_NOFILE, &up) == 0) {
                target = want;
                rl.rlim_cur = want;
                rl.rlim_max = want;
            } else {
                target = rl.rlim_max; /* only the soft limit can be raised up to the hard limit */
            }
        }
        if (rl.rlim_cur < want) {
            struct rlimit n = { target, rl.rlim_max };
            if (setrlimit(RLIMIT_NOFILE, &n) != 0) {
                fprintf(stderr, "winvm: nofile[%s] setrlimit(%llu) failed: %s\n", where,
                        (unsigned long long)target, strerror(errno));
            }
        }
    }
    winios_nofile_report(where);
}

/* ---- guest jobs through the WinKit helper (ours) --------------------------------------------
   WinKit's helper inside Windows (cli_setup.ps1) polls http://10.0.2.4/agent_job.txt every 1.5 s,
   runs "<id>\r\n<command line>" once per new id, and PUTs http://10.0.2.4/agent_alive.txt every
   ~9 s.  Used for the two things only Windows can do after a growDisk:
     - disk_grow_pending.txt -> run grow.ps1: extend C: to the end of the grown disk;
     - windiag_sent.txt absent -> run windiag.ps1 once: Windows-side diagnostics (disk / installer
       services / Store / Bluetooth / not-OK PnP devices) -> Shared/windiag.txt.               */
static const char *kWiniosGrowScript = "# WindowsiOS grow.ps1: extend C: to fill the grown disk. Posted by the app through the WinKit helper.\n$ErrorActionPreference = 'Continue'\n$u = 'http://10.0.2.4'\nfunction PutLog($text) {\n    try {\n        $f = Join-Path $env:TEMP 'winios_grow_result.txt'\n        [IO.File]::WriteAllText($f, $text)\n        Invoke-WebRequest -UseBasicParsing -Method Put -Uri \"$u/disk_grow_result.txt\" -InFile $f -TimeoutSec 15 | Out-Null\n    } catch {}\n}\n$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)\nif (-not $admin) {\n    try {\n        Start-Process powershell.exe -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command \"irm http://10.0.2.4/grow.ps1 | iex\"' -ErrorAction Stop\n    } catch {\n        PutLog (\"elevate_failed: \" + $_.Exception.Message + \"`r`nERROR: could not get administrator rights\")\n    }\n    return\n}\n$o = New-Object System.Collections.Generic.List[string]\nfunction Say($t) { $script:o.Add([string]$t); PutLog ($script:o -join \"`r`n\") }\ntry {\n    $c = Get-Partition -DriveLetter C -ErrorAction Stop\n    $d = $c | Get-Disk\n    Say (\"admin=1 disk=\" + $d.Size + \" c=\" + $c.Size)\n    $parts = Get-Partition -DiskNumber $d.Number | ForEach-Object { \"$($_.PartitionNumber):$($_.Type):$($_.Size):$($_.DriveLetter)\" }\n    Say (\"parts=\" + ($parts -join ' '))\n    $rec = Get-Partition -DiskNumber $d.Number | Where-Object { $_.Offset -ge ($c.Offset + $c.Size) -and $_.Type -eq 'Recovery' }\n    if ($rec) {\n        reagentc /disable | Out-Null\n        foreach ($p in $rec) { Remove-Partition -DiskNumber $d.Number -PartitionNumber $p.PartitionNumber -Confirm:$false -ErrorAction SilentlyContinue; Say (\"removed recovery partition \" + $p.PartitionNumber) }\n        $c = Get-Partition -DriveLetter C -ErrorAction Stop\n    }\n    $max = (Get-PartitionSupportedSize -DriveLetter C -ErrorAction Stop).SizeMax\n    Say (\"max=\" + $max)\n    if ($max -gt ($c.Size + 64MB)) {\n        Resize-Partition -DriveLetter C -Size $max -ErrorAction Stop\n        Say (\"resized c=\" + (Get-Partition -DriveLetter C).Size)\n    } else {\n        Say \"nothing to grow (C: already fills the disk)\"\n    }\n    Say \"done\"\n} catch {\n    Say (\"ERROR: \" + $_.Exception.Message)\n}\n";
static const char *kWiniosDiagScript = "# WindowsiOS windiag.ps1: one-shot Windows report -> PUT http://10.0.2.4/windiag.txt\n$ErrorActionPreference = 'SilentlyContinue'\n$u = 'http://10.0.2.4'\n$o = New-Object System.Collections.Generic.List[string]\nfunction Say($t) { $script:o.Add([string]$t) }\nSay (\"time=\" + (Get-Date -Format s))\ntry { $os = Get-CimInstance Win32_OperatingSystem; Say (\"win=\" + $os.Caption + \"|\" + $os.Version + \"|\" + $os.BuildNumber + \"|free_phys_mb=\" + [int]($os.FreePhysicalMemory/1024)) } catch { Say (\"win=ERR\") }\ntry { Get-Volume | ForEach-Object { Say (\"vol \" + $_.DriveLetter + \"|\" + $_.FileSystem + \"|size=\" + $_.Size + \"|free=\" + $_.SizeRemaining) } } catch {}\ntry { Get-Disk | ForEach-Object { Say (\"disk \" + $_.Number + \"|\" + $_.PartitionStyle + \"|\" + $_.Size + \"|\" + $_.OperationalStatus) } } catch {}\ntry { Get-Partition | ForEach-Object { Say (\"part \" + $_.DiskNumber + \":\" + $_.PartitionNumber + \"|\" + $_.Type + \"|\" + $_.Size + \"|\" + $_.DriveLetter) } } catch {}\nforeach ($s in 'msiserver','InstallService','AppXSvc','ClipSVC','StateRepository','StorSvc','TrustedInstaller','wuauserv','UsoSvc','BFE','bthserv','BluetoothUserService','DeviceInstall','DsmSvc') {\n  try { $x = Get-Service $s -ErrorAction Stop; Say (\"svc \" + $s + \"=\" + $x.Status + \"/\" + $x.StartType) } catch { Say (\"svc \" + $s + \"=MISSING\") }\n}\ntry { $w = Get-Command winget -ErrorAction Stop; Say (\"winget=\" + $w.Source) } catch { Say \"winget=MISSING\" }\ntry { Get-AppxPackage | Where-Object { $_.Name -match 'DesktopAppInstaller|WindowsStore|StorePurchaseApp|AppInstaller' } | ForEach-Object { Say (\"appx \" + $_.Name + \"|\" + $_.Version + \"|\" + $_.Status) } } catch {}\ntry { Get-PnpDevice -PresentOnly | Where-Object { $_.Status -ne 'OK' } | ForEach-Object { Say (\"pnp!\" + $_.Class + \"|\" + $_.FriendlyName + \"|\" + $_.Status + \"|\" + $_.Problem) } } catch {}\ntry { Get-PnpDevice -Class Bluetooth -PresentOnly | ForEach-Object { Say (\"bt|\" + $_.FriendlyName + \"|\" + $_.Status) } } catch {}\ntry { Get-Service | Where-Object { $_.Name -match 'Install|Store|Bluetooth|bth' } | ForEach-Object { Say (\"svc2 \" + $_.Name + \"=\" + $_.Status + \"/\" + $_.StartType) } } catch {}\ntry { Get-WinEvent -FilterHashtable @{LogName='Application'; Level=2; StartTime=(Get-Date).AddDays(-14)} -MaxEvents 30 -ErrorAction Stop | ForEach-Object { $m = ($_.Message -replace '\\s+',' '); if ($m.Length -gt 200) { $m = $m.Substring(0,200) }; Say (\"apperr \" + $_.TimeCreated.ToString('MM-dd HH:mm') + \"|\" + $_.ProviderName + \"|\" + $m) } } catch { Say \"apperr none\" }\ntry { Get-WinEvent -FilterHashtable @{LogName='System'; Level=2; StartTime=(Get-Date).AddDays(-14)} -MaxEvents 20 -ErrorAction Stop | ForEach-Object { $m = ($_.Message -replace '\\s+',' '); if ($m.Length -gt 200) { $m = $m.Substring(0,200) }; Say (\"syserr \" + $_.TimeCreated.ToString('MM-dd HH:mm') + \"|\" + $_.ProviderName + \"|\" + $m) } } catch { Say \"syserr none\" }\ntry { Say (\"enablelua=\" + ((Get-ItemProperty 'HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Policies\\System' -Name EnableLUA -ErrorAction SilentlyContinue).EnableLUA)) } catch {}\ntry { Say (\"user=\" + $env:USERNAME + \" admin=\" + ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) } catch {}\ntry { $f = Join-Path $env:TEMP 'windiag.txt'; [IO.File]::WriteAllText($f, ($script:o -join \"`r`n\")); Invoke-WebRequest -UseBasicParsing -Method Put -Uri \"$u/windiag.txt\" -InFile $f -TimeoutSec 20 | Out-Null } catch {}\n";
static double g_winiosGrowJobSentAt = 0; /* CFAbsoluteTime of the last grow job posted to the helper */

static double g_winiosGrowUacBoostAt = 0; /* CFAbsoluteTime of the last Alt+Y (UAC Yes) sent for the grow job */
static int g_winiosGrowUacBoosts = 0; /* Alt+Y presses sent for the current grow job */

/* ---- TrollStore root helper (ours, v14) ------------------------------------------------
   TrollStore 2 ships trollstorehelper inside TrollStore.app.  Run as uid 0 (persona override,
   like TrollStore's own spawnRoot) it can
       install force <ipa>     install an IPA (terminates this app, replaces the bundle, registers it)
       enable-jit <bundle>     ptrace attach + detach -> CS_DEBUGGED -> winios_jit_acquire()
   Needs platform-application / no-sandbox / persona-mgmt / absolute-path read-write on this app. */
#define WINIOS_POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1
extern int posix_spawnattr_set_persona_np(const posix_spawnattr_t * __restrict, uid_t, uint32_t);
extern int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t * __restrict, uid_t);
extern int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t * __restrict, uid_t);

static NSString *g_winios_ts_diag = nil; /* v16: TrollStore helper discovery diagnostics */

static NSString *winios_ts_probe(NSString *path, NSMutableString *diag) {
    if (!path.length) return nil;
    struct stat st;
    memset(&st, 0, sizeof st);
    int se = stat(path.fileSystemRepresentation, &st);
    if (se == 0 && S_ISREG(st.st_mode)) {
        /* v17: do NOT require access(X_OK) here.  A sandboxed process gets EPERM from
           access(X_OK) on another app's bundle even when the file is 755; posix_spawn
           reports the real error if exec is denied. */
        int ae = access(path.fileSystemRepresentation, X_OK);
        [diag appendFormat:@"  + %@ exists=1 mode=%o accessX=%d(errno %d)\n",
            path, (unsigned)(st.st_mode & 07777), ae, (ae == 0) ? 0 : errno];
        return path;
    }
    if ([path containsString:@"CCBC89C2"]) {
        [diag appendFormat:@"  x %@ exists=0 stat=%d errno=%d\n", path, se, errno];
    }
    return nil;
}

static NSString *winios_trollstore_helper_path(void) {
    static NSString *cached = nil;
    if (cached) return cached;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableString *diag = [NSMutableString string];
    NSMutableArray<NSString *> *cands = [NSMutableArray array];
    /* 1) bundle-container roots (both /private/var and /var spellings) */
    NSArray<NSString *> *roots = @[
        @"/private/var/containers/Bundle/Application",
        @"/var/containers/Bundle/Application",
        @"/private/var/mobile/Containers/Bundle/Application",
        @"/var/mobile/Containers/Bundle/Application"];
    for (NSString *root in roots) {
        NSError *e = nil;
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:root error:&e];
        [diag appendFormat:@"list %@ -> %ld%s%@\n", root, (long)items.count, e ? " err=" : "", e ? e.localizedDescription : @""];
        for (NSString *d in items) {
            NSString *h = [[root stringByAppendingPathComponent:d] stringByAppendingPathComponent:@"TrollStore.app/trollstorehelper"];
            if (![cands containsObject:h]) [cands addObject:h];
        }
    }
    /* 2) LaunchServices: installed-app list (MobileCoreServices private framework) */
    @try {
        void *ls = dlopen("/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
        if (!ls) ls = dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
        if (ls) {
            Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
            id ws = wsCls ? [(id)wsCls performSelector:NSSelectorFromString(@"defaultWorkspace")] : nil;
            NSArray *apps = nil;
            if (ws && [ws respondsToSelector:NSSelectorFromString(@"allInstalledApplications")]) {
                apps = [ws performSelector:NSSelectorFromString(@"allInstalledApplications")];
            }
            [diag appendFormat:@"LSApplicationWorkspace ws=%d apps=%ld\n", ws != nil, (long)apps.count];
            for (id p in apps) {
                NSString *bid = [p performSelector:NSSelectorFromString(@"bundleIdentifier")];
                NSURL *u = [p performSelector:NSSelectorFromString(@"bundleURL")];
                if (![bid isKindOfClass:[NSString class]] || ![u isKindOfClass:[NSURL class]]) continue;
                if ([bid isEqualToString:@"com.opa334.trollstore"] || [u.lastPathComponent isEqualToString:@"TrollStore.app"]) {
                    NSString *h = [u.path stringByAppendingPathComponent:@"trollstorehelper"];
                    [diag appendFormat:@"  LS %@ -> %@\n", bid, h];
                    if (h && ![cands containsObject:h]) [cands addObject:h];
                }
            }
        } else {
            [diag appendString:@"LS: MobileCoreServices dlopen failed\n"];
        }
    } @catch (NSException *ex) {
        [diag appendFormat:@"LS exception %@\n", ex.reason];
    }
    /* 3) known-good fallback on this iPad */
    for (NSString *fb in @[@"/private/var/containers/Bundle/Application/CCBC89C2-B756-480B-A332-1898FA30E752/TrollStore.app/trollstorehelper"]) {
        if (![cands containsObject:fb]) [cands addObject:fb];
    }
    NSString *found = nil;
    for (NSString *c in cands) {
        found = winios_ts_probe(c, diag);
        if (found) break;
    }
    [diag appendFormat:@"candidates=%ld found=%s\n", (long)cands.count, found ? found.UTF8String : "(nil)"];
    g_winios_ts_diag = diag;
    fprintf(stderr, "[winios] trollstore helper discovery:\n%s\n", diag.UTF8String);
    os_log(OS_LOG_DEFAULT, "[winios-helper] %{public}s", diag.UTF8String);
    cached = found;
    return found;
}

/* Runs the helper with the root persona.  Returns its exit status (< 0: could not run) and the
   combined stdout+stderr in *outText.  Synchronous: call from a background queue. */
static int winios_run_trollstore_helper(NSArray<NSString *> *args, NSString **outText) {
    NSString *helper = winios_trollstore_helper_path();
    if (!helper) {
        NSString *d = g_winios_ts_diag ?: @"";
        if (d.length > 1200) d = [d substringToIndex:1200];
        if (outText) *outText = [@"trollstorehelper not found\n" stringByAppendingString:d];
        fprintf(stderr, "[winios] trollstorehelper not found\n");
        return -1;
    }
    int fds[2];
    if (pipe(fds) != 0) { if (outText) *outText = [NSString stringWithUTF8String:strerror(errno)]; return -1; }
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, fds[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&fa, fds[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&fa, fds[0]);
    posix_spawn_file_actions_addclose(&fa, fds[1]);
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_set_persona_np(&attr, 99, WINIOS_POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
    posix_spawnattr_set_persona_uid_np(&attr, 0);
    posix_spawnattr_set_persona_gid_np(&attr, 0);
    NSUInteger n = args.count + 1;
    char **argv = (char **)calloc(n + 1, sizeof(char *));
    argv[0] = strdup(helper.UTF8String);
    for (NSUInteger i = 1; i < n; i++) argv[i] = strdup(args[i - 1].UTF8String);
    pid_t pid = 0;
    int se = posix_spawn(&pid, helper.UTF8String, &fa, &attr, argv, NULL);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&fa);
    for (NSUInteger i = 0; i < n; i++) free(argv[i]);
    free(argv);
    if (se != 0) {
        close(fds[0]); close(fds[1]);
        if (outText) *outText = [NSString stringWithFormat:@"posix_spawn failed: errno=%d (%s) helper=%@", se, strerror(se), helper];
        return -1;
    }
    close(fds[1]);
    NSMutableData *out = [NSMutableData data];
    char buf[4096];
    ssize_t r;
    while ((r = read(fds[0], buf, sizeof buf)) > 0) [out appendBytes:buf length:(NSUInteger)r];
    close(fds[0]);
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    if (outText) *outText = [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] ?: @"";
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return -1;
}

/* v17: one-line proof of whether the sandbox is really off (file open / exec check / dir list). */
static NSString *winios_sandbox_probe(NSString *helperPath) {
    NSMutableString *d = [NSMutableString string];
    const char *hp = helperPath.length ? helperPath.fileSystemRepresentation
        : "/private/var/containers/Bundle/Application/CCBC89C2-B756-480B-A332-1898FA30E752/TrollStore.app/trollstorehelper";
    errno = 0;
    int fd = open(hp, O_RDONLY);
    int e1 = (fd < 0) ? errno : 0;
    if (fd >= 0) close(fd);
    [d appendFormat:@"open(helper)=%d errno=%d(%s) ", (fd >= 0), e1, strerror(e1)];
    errno = 0;
    fd = open("/etc/hosts", O_RDONLY);
    int e2 = (fd < 0) ? errno : 0;
    if (fd >= 0) close(fd);
    [d appendFormat:@"open(/etc/hosts)=%d errno=%d(%s) ", (fd >= 0), e2, strerror(e2)];
    NSError *le = nil;
    NSArray *apps = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:@"/Applications" error:&le];
    [d appendFormat:@"listdir(/Applications)=%ld ", (long)apps.count];
    errno = 0;
    int ax = access(hp, X_OK);
    int e3 = (ax == 0) ? 0 : errno;
    [d appendFormat:@"accessX=%d errno=%d(%s)", ax, e3, strerror(e3)];
    return d;
}

/* v18: when the app runs unsandboxed (container-required=false), HOME is /var/mobile and
   NSDocumentDirectory resolves to /var/mobile/Documents.  The real app data container still
   exists; find it via the container manager metadata plist (MCMMetadataIdentifier == bundle
   id) and keep every machine file, the pairing file, logs and updates in <container>/Documents. */
static NSString *winios_container_documents_path(void) {
    static NSString *cached = nil;
    static BOOL probed = NO;
    if (probed) return cached;
    probed = YES;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *bid = [NSBundle mainBundle].bundleIdentifier ?: @"me.ammaar.windowsios";
    NSString *base = @"/private/var/mobile/Containers/Data/Application";
    NSArray *entries = [fm contentsOfDirectoryAtPath:base error:NULL];
    for (NSString *u in entries) {
        NSString *dir = [base stringByAppendingPathComponent:u];
        NSData *d = [NSData dataWithContentsOfFile:
            [dir stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"]];
        if (!d) continue;
        id pl = [NSPropertyListSerialization propertyListWithData:d options:0 format:NULL error:NULL];
        if (![pl isKindOfClass:[NSDictionary class]]) continue;
        NSString *ident = ((NSDictionary *)pl)[@"MCMMetadataIdentifier"];
        if ([ident isKindOfClass:[NSString class]] && [ident isEqualToString:bid]) {
            NSString *docs = [dir stringByAppendingPathComponent:@"Documents"];
            BOOL isDir = NO;
            if ([fm fileExistsAtPath:docs isDirectory:&isDir] && isDir) { cached = docs; return cached; }
        }
    }
    return nil;
}

/* ---- v19: runtime dirs (unsandboxed TMPDIR/HOME) ----------------------------------------
   With container-required=false the process env is TMPDIR=/var/tmp, HOME=/var/mobile.  The
   3D renderer (virtio_gpu3d.c reads TMPDIR for its shm_open redirection), the guest RAM
   backing file and the share socket must live in our own container, as they did while the
   app was sandboxed.  Pin both to the data container found above. */
static NSString *winios_runtime_tmp_dir(void) {
    static NSString *cached = nil;
    static BOOL probed = NO;
    if (probed) return cached;
    probed = YES;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *cands = [NSMutableArray array];
    NSString *docs = winios_container_documents_path();
    if (docs.length) {
        NSString *root = [docs stringByDeletingLastPathComponent];
        if (root.length) [cands addObject:[root stringByAppendingPathComponent:@"tmp"]];
        [cands addObject:[docs stringByAppendingPathComponent:@"tmp"]];
    }
    NSString *sysTmp = NSTemporaryDirectory();
    if (sysTmp.length) [cands addObject:[sysTmp stringByAppendingPathComponent:@"winios"]];
    for (NSString *d in cands) {
        if (!d.length) continue;
        if (![fm createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil]) continue;
        if (access(d.fileSystemRepresentation, W_OK | X_OK) != 0) continue;
        NSString *probe = [d stringByAppendingPathComponent:@"winios_probe.tmp"];
        if ([@"ok" writeToFile:probe atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
            [fm removeItemAtPath:probe error:nil];
            cached = d;
            break;
        }
    }
    return cached;
}

static void winios_pin_runtime_dirs(void) {
    NSString *tmp = winios_runtime_tmp_dir();
    if (tmp.length) {
        NSString *withSlash = [tmp hasSuffix:@"/"] ? tmp : [tmp stringByAppendingString:@"/"];
        setenv("TMPDIR", withSlash.fileSystemRepresentation, 1);
    }
    NSString *docs = winios_container_documents_path();
    if (docs.length) {
        NSString *root = [docs stringByDeletingLastPathComponent];
        if (root.length) setenv("HOME", root.fileSystemRepresentation, 1);
    }
}

@implementation WinIOSBridge

+ (WinIOSBridge *)shared {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_shared_bridge = [[WinIOSBridge alloc] init];
    });
    return s_shared_bridge;
}

- (instancetype)init {
    winios_raise_nofile("bridge-init");
    /* Metal validation layer OFF (ours): on iPadOS 16 it aborts the app on DXMT's
       A8 render-target pipelines ("MTLPixelFormatA8Unorm is not color renderable"). */
    setenv("MTL_DEBUG_LAYER", "0", 1);
    setenv("MTL_SHADER_VALIDATION", "0", 1);
    if ((self = [super init])) {
        winios_pin_runtime_dirs(); /* v19: TMPDIR/HOME back inside our data container */
        _vmStatus = @"Idle";
        _metricsLock = OS_UNFAIR_LOCK_INIT;
        _screenSizePts = CGSizeZero;
        _screenScale = 3.0;
        _hingeStatus = 0;
        _hingeAngleDegrees = -1.0;
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        BOOL safariDefault = ([ud objectForKey:@"winios.safariOAuthV2"] == nil) ? YES : [ud boolForKey:@"winios.safariOAuthV2"];
        hv_share_set_url_handler_enabled(safariDefault ? 1 : 0);
        /* Default ON: give the guest the iPad's native pixel size (crisp text); an explicit
           toggle-off stored in Settings still wins. */
        _hiDPIDisplay = [ud objectForKey:@"winios.hiDPIDisplay"] ? [ud boolForKey:@"winios.hiDPIDisplay"] : YES;
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        _diagQueue = dispatch_queue_create("me.ammaar.windowsios.diag", attr);
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        /* iOS refuses GPU work from the background while this app keeps running there (audio):
           everything Windows drew meanwhile was lost (missing tray, Start menu, text). So the guest
           CPUs stop as the app leaves the front and go on when it is back. */
        [nc addObserver:self selector:@selector(onAppInactive:) name:UIApplicationWillResignActiveNotification object:nil];
        [nc addObserver:self selector:@selector(onAppActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
        [nc addObserver:self selector:@selector(onAppBackgroundOrTerminate:) name:UIApplicationDidEnterBackgroundNotification object:nil];
        [nc addObserver:self selector:@selector(onAppBackgroundOrTerminate:) name:UIApplicationWillTerminateNotification object:nil];
        [nc addObserver:self selector:@selector(onAudioInterruption:) name:AVAudioSessionInterruptionNotification object:nil];
    }
    winios_log_http_start([self documentsPath]);
    winios_log_http_lan_start([self documentsPath]);
    [self runSelfTestIfRequested];
    return self;
}

/* ---- v16 self test (USB trigger, no touch needed) --------------------------------------
   PC writes /var/mobile/Media/Downloads/winios_selftest.txt ("all" | "helper" | "pair" |
   "diag"), then (re)launches the app.  1.5 s after bridge init the bridge logs helper
   discovery, runs `trollstorehelper enable-jit <bundle>` and the pairing-file internal JIT,
   appending results to Documents/jitdebug.log:
       pymobiledevice3 usbmux forward 18123 18123
       curl http://127.0.0.1:18123/jitdebug.log
   The flag file is deleted first, so the test runs once per flag drop. */
- (void)selfTestLog:(NSString *)line {
    NSString *p = [[self documentsPath] stringByAppendingPathComponent:@"jitdebug.log"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableData *d = [NSMutableData data];
    NSData *old = [NSData dataWithContentsOfFile:p];
    if (old) [d appendData:old];
    [d appendData:[[NSString stringWithFormat:@"%@\n", line] dataUsingEncoding:NSUTF8StringEncoding]];
    [fm createFileAtPath:p contents:d attributes:nil];
    fprintf(stderr, "[winios-selftest] %s\n", line.UTF8String);
    os_log(OS_LOG_DEFAULT, "[winios-selftest] %{public}s", line.UTF8String);
}
- (void)runSelfTestNow:(NSString *)mode {
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = @"HH:mm:ss";
    NSString *ts = [df stringFromDate:[NSDate date]];
    if (![mode isEqualToString:@"pair"] && ![mode isEqualToString:@"helper"] && ![mode isEqualToString:@"diag"]) {
        mode = @"all";
    }
    [self selfTestLog:[NSString stringWithFormat:@"[%@] selftest mode=%@ begin (isJITLive=%d isDebuggerAttached=%d)", ts, mode, self.isJITLive, self.isDebuggerAttached]];
    NSString *h = winios_trollstore_helper_path();
    [self selfTestLog:[NSString stringWithFormat:@"helper=%@\n%@", h ?: @"(nil)", g_winios_ts_diag ?: @""]];
    [self selfTestLog:[NSString stringWithFormat:@"sandboxprobe: %@", winios_sandbox_probe(h)]];
    [self selfTestLog:[NSString stringWithFormat:@"docs=%@", [self documentsPath]]];
    [self selfTestLog:[NSString stringWithFormat:@"rtdirs: tmp=%@ (TMPDIR env=%s) HOME env=%s", winios_runtime_tmp_dir(), getenv("TMPDIR") ?: "(null)", getenv("HOME") ?: "(null)"]];
    if ([mode isEqualToString:@"helper"] || [mode isEqualToString:@"all"]) {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"me.ammaar.windowsios";
        NSString *r = [self runTrollStoreHelper:@[@"enable-jit", bid]];
        [self selfTestLog:[NSString stringWithFormat:@"runTrollStoreHelper enable-jit -> %@", r]];
        for (int i = 0; i < 15 && !self.isDebuggerAttached; i++) usleep(200000);
        [self selfTestLog:[NSString stringWithFormat:@"after helper: isDebuggerAttached=%d isJITLive=%d", self.isDebuggerAttached, self.isJITLive]];
        if (self.isDebuggerAttached && !self.isJITLive) {
            BOOL got = [self tryAcquireJIT:YES];
            [self selfTestLog:[NSString stringWithFormat:@"tryAcquireJIT -> %d isJITLive=%d status=%@", got, self.isJITLive, self.jitStatusText ?: @""]];
        }
    }
    if (([mode isEqualToString:@"pair"] || [mode isEqualToString:@"all"]) && !self.isJITLive) {
        NSString *pp = nil;
        for (NSString *c in @[@"/var/mobile/Media/Downloads/pairing.mobiledevicepairing", @"/var/mobile/Media/Downloads/pairing.plist"]) {
            if ([[NSFileManager defaultManager] fileExistsAtPath:c]) { pp = c; break; }
        }
        if (!pp) pp = [[self documentsPath] stringByAppendingPathComponent:@"pairing.mobiledevicepairing"];
        [self selfTestLog:[NSString stringWithFormat:@"pairing path=%@ exists=%d", pp, [[NSFileManager defaultManager] fileExistsAtPath:pp]]];
        NSString *r = [self enableJITWithPairingFile:pp];
        [self selfTestLog:[NSString stringWithFormat:@"enableJITWithPairingFile -> %@", r]];
        for (int i = 0; i < 15 && !self.isDebuggerAttached; i++) usleep(200000);
        [self selfTestLog:[NSString stringWithFormat:@"after pair: isDebuggerAttached=%d isJITLive=%d", self.isDebuggerAttached, self.isJITLive]];
        if (self.isDebuggerAttached && !self.isJITLive) {
            BOOL got = [self tryAcquireJIT:YES];
            [self selfTestLog:[NSString stringWithFormat:@"tryAcquireJIT -> %d isJITLive=%d status=%@", got, self.isJITLive, self.jitStatusText ?: @""]];
        }
    }
    [self selfTestLog:[NSString stringWithFormat:@"selftest mode=%@ end (isJITLive=%d isDebuggerAttached=%d)", mode, self.isJITLive, self.isDebuggerAttached]];
}
- (void)runSelfTestIfRequested {
    NSString *flag = @"/var/mobile/Media/Downloads/winios_selftest.txt";
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:flag]) return;
    NSString *mode = [NSString stringWithContentsOfFile:flag encoding:NSUTF8StringEncoding error:nil];
    if (!mode) mode = @"all";
    [fm removeItemAtPath:flag error:nil];
    mode = [mode stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self runSelfTestNow:mode];
    });
}

- (void)configureAudioSessionAndMicPermission {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    AVAudioSessionCategoryOptions opts = AVAudioSessionCategoryOptionDefaultToSpeaker |
                                         AVAudioSessionCategoryOptionAllowBluetooth |
                                         AVAudioSessionCategoryOptionAllowBluetoothA2DP |
                                         AVAudioSessionCategoryOptionMixWithOthers;
    NSError *err = nil;
    if (![session setCategory:AVAudioSessionCategoryPlayAndRecord mode:AVAudioSessionModeDefault options:opts error:&err]) {
        /* Fallback to Playback if PlayAndRecord temporarily rejected before permission */
        [session setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
    }
    [session setPreferredSampleRate:48000.0 error:nil];
    [session setPreferredIOBufferDuration:0.010 error:nil];
    [session setActive:YES error:nil];

    if (@available(iOS 17.0, *)) {
        [AVAudioApplication requestRecordPermissionWithCompletionHandler:^(BOOL granted) {
            if (granted) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    AVAudioSession *s = [AVAudioSession sharedInstance];
                    [s setCategory:AVAudioSessionCategoryPlayAndRecord mode:AVAudioSessionModeDefault options:opts error:nil];
                    [s setActive:YES error:nil];
                });
            }
        }];
    }
}

- (void)onAudioInterruption:(NSNotification *)note {
    NSNumber *typeNum = note.userInfo[AVAudioSessionInterruptionTypeKey];
    if (typeNum && typeNum.unsignedIntegerValue == AVAudioSessionInterruptionTypeEnded) {
        [[AVAudioSession sharedInstance] setActive:YES error:nil];
    }
}

- (void)onAppInactive:(NSNotification *)note {
    (void)note;
    if (_vmRunning && !getenv("WINIOS_RUN_IN_BACKGROUND")) {
        hv_winvm_set_paused(1);
        fprintf(stderr, "winvm: paused (app not in front)\n");
        { /* 3D boot guard: leaving the app while the 3D VM still runs is a user exit, not a crash */
            NSString *gp = [[self documentsPath] stringByAppendingPathComponent:@"gpu3d_guard6.txt"];
            NSString *g = [[NSString stringWithContentsOfFile:gp encoding:NSUTF8StringEncoding error:nil]
                stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if ([g isEqualToString:@"armed"]) {
                BOOL ok = [@"ok\n" writeToFile:gp atomically:YES encoding:NSUTF8StringEncoding error:nil];
                fprintf(stderr, "winvm: gpu3d guard: left the app while running -> %s\n", ok ? "settled" : "ok write FAILED");
            }
        }
    }
}

- (void)onAppActive:(NSNotification *)note {
    (void)note;
    if (_vmRunning) {
        hv_winvm_set_paused(0);
        fprintf(stderr, "winvm: resumed\n");
    }
}

- (void)onAppBackgroundOrTerminate:(NSNotification *)note {
    (void)note;
    if (_vmRunning) {
        dispatch_async(_diagQueue, ^{
            hv_winvm_flush_disks();
        });
    }
}

- (void)notifyChanged {
    if ([NSThread isMainThread]) {
        if (self.onStateChanged) self.onStateChanged();
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.onStateChanged) self.onStateChanged();
        });
    }
}

- (void)updateScreenSize:(CGSize)size scale:(CGFloat)scale {
    os_unfair_lock_lock(&_metricsLock);
    _screenSizePts = size;
    if (scale > 0.0) _screenScale = scale;
    os_unfair_lock_unlock(&_metricsLock);
}

/* Points -> a mode virtio-gpu accepts: at least 960x600 (scaled up, aspect kept), even sizes. */
static void winios_gpu_mode_for(CGSize pts, uint32_t *w, uint32_t *h) {
    double fw = pts.width, fh = pts.height;
    if (fw < 1 || fh < 1) { *w = *h = 0; return; }
    /* A phone's view is only ~400 points wide: Windows needs about 960x600 to be usable. */
    double up = fmax(960.0 / fw, 600.0 / fh);
    if (up > 1.0) { fw *= up; fh *= up; }
    *w = ((uint32_t)fw) & ~1u;
    *h = ((uint32_t)fh) & ~1u;
}

/* The size the guest should use, where the guest-side setup script reads it (http://10.0.2.4/res.txt). */
- (void)publishWantedResolution:(uint32_t)w height:(uint32_t)h {
    if (!w || !h) return;
    NSString *dir = [[self documentsPath] stringByAppendingPathComponent:@"Shared"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    [[NSString stringWithFormat:@"%ux%u", w, h] writeToFile:[dir stringByAppendingPathComponent:@"res.txt"]
                                                 atomically:YES encoding:NSASCIIStringEncoding error:nil];
}

- (BOOL)hiDPIDisplay {
    return _hiDPIDisplay;
}

- (void)setHiDPIDisplay:(BOOL)on {
    _hiDPIDisplay = on;
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:@"winios.hiDPIDisplay"];
    os_unfair_lock_lock(&_metricsLock);
    CGSize pts = _displayViewPts;
    os_unfair_lock_unlock(&_metricsLock);
    if (pts.width > 0) [self updateDisplayViewSize:pts];
}

- (void)updateDisplayViewSize:(CGSize)size {
    uint32_t w = 0, h = 0;
    os_unfair_lock_lock(&_metricsLock);
    _displayViewPts = size;
    CGFloat scale = _screenScale > 0 ? _screenScale : 2.0;
    os_unfair_lock_unlock(&_metricsLock);
    CGSize px = _hiDPIDisplay ? CGSizeMake(size.width * scale, size.height * scale) : size;
    winios_gpu_mode_for(px, &w, &h);
    if (!w || !h) return;
    os_unfair_lock_lock(&_metricsLock);
    BOOL changed = (w != _gpuPrefW || h != _gpuPrefH);
    _gpuPrefW = w;
    _gpuPrefH = h;
    os_unfair_lock_unlock(&_metricsLock);
    if (!changed || !_vmRunning) return;
    /* Layout passes (bars appearing, rotation animations) change the view size for a moment:
       tell the guest only once a size has held for 1.5 s, or Windows keeps re-moding. */
    uint64_t token = ++_gpuPrefToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (token != self->_gpuPrefToken || !self->_vmRunning) return;
        os_unfair_lock_lock(&self->_metricsLock);
        uint32_t fw = self->_gpuPrefW, fh = self->_gpuPrefH;
        os_unfair_lock_unlock(&self->_metricsLock);
        hv_winvm_set_preferred_display(fw, fh);
        [self publishWantedResolution:fw height:fh];
    });
}

- (void)updateHingeStatus:(NSInteger)status angleDegrees:(double)angleDegrees {
    os_unfair_lock_lock(&_metricsLock);
    _hingeStatus = status;
    _hingeAngleDegrees = angleDegrees;
    os_unfair_lock_unlock(&_metricsLock);
}

- (void)installTrapGuard {
    winios_jit_install_trap_handler();
    [[UIApplication sharedApplication] setIdleTimerDisabled:YES];
    [self configureAudioSessionAndMicPermission];
    UIScreen *mainScreen = [UIScreen mainScreen];
    [self updateScreenSize:mainScreen.bounds.size scale:mainScreen.scale];
    [self notifyChanged];
}

- (BOOL)tryAcquireJIT:(BOOL)detachAfter {
    BOOL ok = winios_jit_acquire(winios_jit_configured_bytes(), detachAfter);
    dispatch_async(_diagQueue, ^{
        [self writeDiagnosticsSnapshot];
    });
    [self notifyChanged];
    return ok;
}

- (BOOL)isJITLive {
    return winios_jit_is_live();
}

- (BOOL)isDebuggerAttached {
    return winios_jit_is_debugger_attached();
}

- (BOOL)isVMRunning {
    return _vmRunning;
}

- (BOOL)isUnpacking {
    return _unpacking;
}

- (double)unpackProgress {
    return _unpackProgress;
}

- (NSString *)jitStatusText {
    return [NSString stringWithUTF8String:winios_jit_status_text()];
}

- (NSString *)vmStatusText {
    return _vmStatus;
}

- (uint32_t)framebufferWidth {
    uint32_t w = 0, h = 0;
    if (_vmRunning && hv_winvm_display_size(&w, &h) == 0) return w;
    return 0;
}

- (uint32_t)framebufferHeight {
    uint32_t w = 0, h = 0;
    if (_vmRunning && hv_winvm_display_size(&w, &h) == 0) return h;
    return 0;
}

- (uint64_t)presentedFrames {
    return _vmRunning ? hv_winvm_display_frames() : 0;
}

- (uint64_t)availableMemoryMB {
    return (uint64_t)(winios_available_memory_bytes() >> 20);
}

- (BOOL)usbKeyboardReady {
    if (!_vmRunning) return NO;
    int kr = 0;
    hv_winvm_usb_stats(&kr, NULL, NULL);
    return kr != 0;
}

- (BOOL)usbTabletReady {
    if (!_vmRunning) return NO;
    int tr = 0;
    hv_winvm_usb_stats(NULL, &tr, NULL);
    return tr != 0;
}

- (uint64_t)usbEventsDelivered {
    if (!_vmRunning) return 0;
    uint64_t d = 0;
    hv_winvm_usb_stats(NULL, NULL, &d);
    return d;
}

- (NSString *)documentsPath {
    NSString *containerDocs = winios_container_documents_path();
    if (containerDocs.length) return containerDocs;
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
}

/* The device's model identifier, e.g. "iPad17,1". */
static NSString *winios_model_identifier(void) {
    char buf[64] = {0};
    size_t len = sizeof buf - 1;
    if (sysctlbyname("hw.machine", buf, &len, NULL, 0) != 0 || !buf[0]) return @"Apple";
    return @(buf);
}

/* Its marketing name. iOS has no public way to ask, so: the identifiers of recent devices, else
   "iPad (iPad99,9)". */
static NSString *winios_model_name(NSString *ident) {
    static NSDictionary<NSString *, NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @{
            @"iPhone15,4": @"iPhone 15", @"iPhone15,5": @"iPhone 15 Plus",
            @"iPhone16,1": @"iPhone 15 Pro", @"iPhone16,2": @"iPhone 15 Pro Max",
            @"iPhone17,1": @"iPhone 16 Pro", @"iPhone17,2": @"iPhone 16 Pro Max",
            @"iPhone17,3": @"iPhone 16", @"iPhone17,4": @"iPhone 16 Plus", @"iPhone17,5": @"iPhone 16e",
            @"iPhone18,1": @"iPhone 17 Pro", @"iPhone18,2": @"iPhone 17 Pro Max",
            @"iPhone19,2": @"iPhone 18 Pro",
            @"iPad13,4": @"iPad Pro 11-inch (M1)", @"iPad13,5": @"iPad Pro 11-inch (M1)",
            @"iPad13,6": @"iPad Pro 11-inch (M1)", @"iPad13,7": @"iPad Pro 11-inch (M1)",
            @"iPad13,8": @"iPad Pro 12.9-inch (M1)", @"iPad13,9": @"iPad Pro 12.9-inch (M1)",
            @"iPad13,10": @"iPad Pro 12.9-inch (M1)", @"iPad13,11": @"iPad Pro 12.9-inch (M1)",
            @"iPad13,16": @"iPad Air (M1)", @"iPad13,17": @"iPad Air (M1)",
            @"iPad14,3": @"iPad Pro 11-inch (M2)", @"iPad14,4": @"iPad Pro 11-inch (M2)",
            @"iPad14,5": @"iPad Pro 12.9-inch (M2)", @"iPad14,6": @"iPad Pro 12.9-inch (M2)",
            @"iPad14,8": @"iPad Air 11-inch (M2)", @"iPad14,9": @"iPad Air 11-inch (M2)",
            @"iPad14,10": @"iPad Air 13-inch (M2)", @"iPad14,11": @"iPad Air 13-inch (M2)",
            @"iPad16,3": @"iPad Pro 11-inch (M4)", @"iPad16,4": @"iPad Pro 11-inch (M4)",
            @"iPad16,5": @"iPad Pro 13-inch (M4)", @"iPad16,6": @"iPad Pro 13-inch (M4)",
            @"iPad17,1": @"iPad Pro 11-inch (M5)", @"iPad17,2": @"iPad Pro 11-inch (M5)",
            @"iPad17,3": @"iPad Pro 13-inch (M5)", @"iPad17,4": @"iPad Pro 13-inch (M5)",
        };
    });
    NSString *n = names[ident];
    if (n) return n;
    NSString *kind = [ident hasPrefix:@"iPad"] ? @"iPad" : [ident hasPrefix:@"iPhone"] ? @"iPhone" : @"Apple device";
    return [NSString stringWithFormat:@"%@ (%@)", kind, ident];
}

/* Which machine the launch page picked: "Win11" (default) or "Arch" (Arch Linux ARM). Each has its
   own folder under Documents/Machines with the same file names (code.fd, vars.fd, windows11.*). */
static BOOL winios_machine_is_linux(void) {
    return [[[NSUserDefaults standardUserDefaults] stringForKey:@"winios.machine"] isEqualToString:@"Arch"];
}

/* One of the app's raw-DEFLATE resources (scripts/build_arch_installer.py) unpacked to a file. */
static NSString *winios_unpack_resource(NSString *name, NSString *dst) {
    NSString *src = [[NSBundle mainBundle] pathForResource:name ofType:@"z"];
    if (!src) return [NSString stringWithFormat:@"the app has no %@", name];
    NSData *z = [NSData dataWithContentsOfFile:src options:NSDataReadingMappedIfSafe error:nil];
    NSError *err = nil;
    NSData *raw = [z decompressedDataUsingAlgorithm:NSDataCompressionAlgorithmZlib error:&err];
    if (!raw) return [NSString stringWithFormat:@"unpacking %@: %@", name, err.localizedDescription];
    if (![raw writeToFile:dst options:NSDataWritingAtomic error:&err])
        return [NSString stringWithFormat:@"writing %@: %@", dst.lastPathComponent, err.localizedDescription];
    return nil;
}

/* A new Arch Linux machine, installed by the machine itself: the firmware, a blank (sparse) system disk
   of sizeGB and the installer disk (installer.img), which the firmware starts while the system disk is
   blank. The installer downloads Arch Linux ARM, then the installed system's first boot adds the desktop
   and the GPU drivers; both report to Documents/Shared/arch_install_status.txt. nil when ready. */
- (nullable NSString *)prepareArchInstallWithSizeGB:(NSUInteger)sizeGB {
    if (!winios_machine_is_linux()) return @"not the Arch machine";
    if (_vmRunning) return @"the machine is running";
    NSString *dir = [self machineDirectory];
    NSString *disk = [dir stringByAppendingPathComponent:@"windows11.img"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:disk]) return @"there is a system disk already";
    NSString *e;
    if ((e = winios_unpack_resource(@"arch-code.fd", [dir stringByAppendingPathComponent:@"code.fd"]))) return e;
    if ((e = winios_unpack_resource(@"arch-vars.fd", [dir stringByAppendingPathComponent:@"vars.fd"]))) return e;
    if ((e = winios_unpack_resource(@"arch-installer.img", [dir stringByAppendingPathComponent:@"installer.img"]))) return e;
    int fd = open(disk.fileSystemRepresentation, O_CREAT | O_EXCL | O_RDWR, 0644);
    if (fd < 0 || ftruncate(fd, (off_t)MAX(sizeGB, 8u) << 30) != 0) {
        NSString *msg = [NSString stringWithFormat:@"creating the system disk: %s", strerror(errno)];
        if (fd >= 0) close(fd);
        unlink(disk.fileSystemRepresentation);
        return msg;
    }
    close(fd);
    NSString *shared = [[self documentsPath] stringByAppendingPathComponent:@"Shared"];
    [[NSFileManager defaultManager] createDirectoryAtPath:shared withIntermediateDirectories:YES attributes:nil error:nil];
    [@"0 waiting to start\n" writeToFile:[shared stringByAppendingPathComponent:@"arch_install_status.txt"]
                             atomically:YES encoding:NSUTF8StringEncoding error:nil];
    return nil;
}

- (void)setDisplayFrameRate:(NSInteger)fps {
    hv_fb_metal_set_fps((int)fps);
}

/* The installation's last report ("<percent> <message>", or "error ..."), nil when there is none. */
- (nullable NSString *)archInstallStatus {
    NSString *f = [[[self documentsPath] stringByAppendingPathComponent:@"Shared"] stringByAppendingPathComponent:@"arch_install_status.txt"];
    NSString *t = [NSString stringWithContentsOfFile:f encoding:NSUTF8StringEncoding error:nil];
    t = [t stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return t.length ? t : nil;
}

/* Is a new Arch installation still under way (the installer disk is there, or the first boot has not finished)? */
- (BOOL)archInstallPending {
    if (!winios_machine_is_linux()) return NO;
    if ([[NSFileManager defaultManager] fileExistsAtPath:[[self machineDirectory] stringByAppendingPathComponent:@"installer.img"]]) return YES;
    NSString *st = [self archInstallStatus];
    return st && ![st hasPrefix:@"100"];
}

- (NSString *)machineDirectory {
    NSString *docs = [self documentsPath];
    if (winios_machine_is_linux()) {
        /* WINIOS_ARCH_DIR: another folder for Arch (testing a fresh installation next to a used one) */
        const char *alt = getenv("WINIOS_ARCH_DIR");
        NSString *archDir = [docs stringByAppendingPathComponent:alt && *alt ? @(alt) : @"Machines/Arch"];
        [[NSFileManager defaultManager] createDirectoryAtPath:archDir withIntermediateDirectories:YES attributes:nil error:nil];
        return archDir;
    }
    NSString *win11Dir = [docs stringByAppendingPathComponent:@"Machines/Win11"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:[win11Dir stringByAppendingPathComponent:@"code.fd"]]) {
        return win11Dir;
    }
    if ([fm fileExistsAtPath:[docs stringByAppendingPathComponent:@"code.fd"]]) {
        return docs;
    }
    [fm createDirectoryAtPath:win11Dir withIntermediateDirectories:YES attributes:nil error:nil];
    return win11Dir;
}

- (BOOL)hasRawDiskImageAt:(NSString *)dir {
    NSString *raw = [dir stringByAppendingPathComponent:@"windows11.img"];
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:raw error:nil];
    return attrs && [attrs fileSize] >= (64ull << 20);
}

- (BOOL)needsSparseUnpack {
    NSString *dir = [self machineDirectory];
    NSString *sparse = [dir stringByAppendingPathComponent:@"windows11.hvsparse"];
    return [[NSFileManager defaultManager] fileExistsAtPath:sparse];
}

- (BOOL)hasProvisionedMachine {
    NSString *dir = [self machineDirectory];
    NSFileManager *fm = [NSFileManager defaultManager];
    /* WINIOS_ARCH_PREPARE_GB (testing): set up a new installation when the Arch folder has no system disk */
    const char *prep = getenv("WINIOS_ARCH_PREPARE_GB");
    if (prep && winios_machine_is_linux() && !_vmRunning &&
        ![fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"windows11.img"]]) {
        NSString *e = [self prepareArchInstallWithSizeGB:(NSUInteger)atoi(prep)];
        fprintf(stderr, "winvm: new Arch installation: %s\n", e ? e.UTF8String : "prepared");
    }
    if (![fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"code.fd"]]) return NO;
    if (![fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"vars.fd"]]) return NO;
    return [self hasRawDiskImageAt:dir] || [self needsSparseUnpack];
}

- (void)updateUnpackProgress:(double)frac {
    _unpackProgress = frac;
    _vmStatus = [NSString stringWithFormat:@"Unpacking Windows11SG NVMe image (%.0f%%)...", frac * 100.0];
    dispatch_async(_diagQueue, ^{
        [self writeDiagnosticsSnapshot];
    });
    [self notifyChanged];
}

- (void)bindMetalLayer:(nullable CAMetalLayer *)layer {
    _pendingLayer = layer;
    if (_vmRunning) {
        hv_winvm_set_display_layer((__bridge void *)layer);
    }
}

- (void)prepareAndStartWithLayer:(nullable CAMetalLayer *)layer {
    if (layer) _pendingLayer = layer;
    if (_vmRunning || _unpacking) return;

    if (!self.isJITLive) {
        [self tryAcquireJIT:YES];
        if (!self.isJITLive) {
            _vmStatus = @"Waiting for TXM JIT (attach StikDebug or launch_on_duo.sh)";
            dispatch_async(_diagQueue, ^{ [self writeDiagnosticsSnapshot]; });
            [self notifyChanged];
            return;
        }
    }

    if (![self hasProvisionedMachine]) {
        _vmStatus = @"Import the machine's files (code.fd, vars.fd and the disk) on the launch page";
        dispatch_async(_diagQueue, ^{ [self writeDiagnosticsSnapshot]; });
        [self notifyChanged];
        return;
    }

    NSString *dir = [self machineDirectory];
    if ([self needsSparseUnpack]) {
        _unpacking = YES;
        _unpackProgress = 0.0;
        _vmStatus = @"Unpacking Windows11SG NVMe image (0%)...";
        dispatch_async(_diagQueue, ^{ [self writeDiagnosticsSnapshot]; });
        [self notifyChanged];

        NSString *src = [dir stringByAppendingPathComponent:@"windows11.hvsparse"];
        NSString *dst = [dir stringByAppendingPathComponent:@"windows11.img"];
        NSString *tmpDst = [dir stringByAppendingPathComponent:@"windows11.img.unpacking"];

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            unlink(tmpDst.fileSystemRepresentation);
            unlink(dst.fileSystemRepresentation);
            UnpackCtx ctx = {.bridge = self, .lastUpdate = 0};
            int rc = hv_sparse_unpack(src.fileSystemRepresentation, tmpDst.fileSystemRepresentation, unpack_progress_cb, &ctx);
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_unpacking = NO;
                if (rc == 0) {
                    unlink(dst.fileSystemRepresentation);
                    rename(tmpDst.fileSystemRepresentation, dst.fileSystemRepresentation);
                    unlink(src.fileSystemRepresentation);
                    self->_unpackProgress = 1.0;
                    [self startConfiguredVMInDirectory:dir];
                } else {
                    unlink(tmpDst.fileSystemRepresentation);
                    self->_vmStatus = @"Error: failed to unpack windows11.hvsparse";
                    dispatch_async(self->_diagQueue, ^{ [self writeDiagnosticsSnapshot]; });
                    [self notifyChanged];
                }
            });
        });
        return;
    }

    [self startConfiguredVMInDirectory:dir];
}

- (void)startConfiguredVMInDirectory:(NSString *)dir {
    if (_vmRunning) return;
    [self configureAudioSessionAndMicPermission];

    WinIosDualMapping jit = winios_jit_mapping();
    if (!jit.rx_addr || !jit.rw_addr) {
        _vmStatus = @"Error: JIT region missing";
        [self notifyChanged];
        return;
    }

    NSString *winiosTmp = winios_runtime_tmp_dir();
    NSString *ramBacking = [(winiosTmp ?: NSTemporaryDirectory()) stringByAppendingPathComponent:@"win11_guest_ram.bin"];
    winios_load_env_file([self documentsPath]);
    winios_pin_runtime_dirs(); /* v19: again after env.txt, in case it touched TMPDIR/HOME */
    BOOL linuxGuest = winios_machine_is_linux();
    /* Linux: its console on the serial port goes to the log (winvm.log), the boot can be followed there. */
    if (linuxGuest) setenv("HV_SERIAL_STDERR", "1", 1);
    if (getenv("HV_SMBIOS_SKU") && !strcmp(getenv("HV_SMBIOS_SKU"), "WINIOS-CLI")) unsetenv("HV_SMBIOS_SKU"); /* the former command-line mode */
    winios_capture_stderr([self documentsPath]);
    winios_raise_nofile("vm-start");
    winios_log_gpu_caps();
    /* A running Windows keeps the screen on: auto-lock would suspend the whole machine. */
    dispatch_async(dispatch_get_main_queue(), ^{ UIApplication.sharedApplication.idleTimerDisabled = YES; });
    setenv("HV_RAM_FILE", ramBacking.fileSystemRepresentation, 1);

    uint64_t preallocBytes = 0;
    void *preallocRam = winios_jit_guest_ram(&preallocBytes);
    uint64_t ramMB = 3072;
    if (preallocRam && preallocBytes >= (1024ull << 20)) {
        ramMB = preallocBytes >> 20;
    } else {
        uint64_t availMB = [self availableMemoryMB];
        if (availMB >= 5000) ramMB = 4096;
        else if (availMB >= 4200) ramMB = 3584;
        else if (availMB < 3400 && availMB > 1800) ramMB = (availMB - 768) & ~127ull;
        else if (availMB <= 1800) ramMB = 2048;
    }

    NSString *sharedDir = [[self documentsPath] stringByAppendingPathComponent:@"Shared"];
    [[NSFileManager defaultManager] createDirectoryAtPath:sharedDir withIntermediateDirectories:YES attributes:nil error:nil];
    /* Keep AF_UNIX sun_path well under Darwin's 104-byte limit (~82 bytes vs 106 bytes) */
    NSString *rawTmp = [(winiosTmp ?: NSTemporaryDirectory()) stringByReplacingOccurrencesOfString:@"/private/var/" withString:@"/var/"];
    NSString *shareSock = [rawTmp stringByAppendingPathComponent:@"s"];
    unlink(shareSock.fileSystemRepresentation);

    NSString *codePath = [dir stringByAppendingPathComponent:@"code.fd"];
    NSString *varsPath = [dir stringByAppendingPathComponent:@"vars.fd"];
    NSString *diskPath = [dir stringByAppendingPathComponent:@"windows11.img"];
    /* Optional read-only second disk (e.g. drivers.img with NetKVM) shown to Windows as an extra drive. */
    NSString *disk1Path = [dir stringByAppendingPathComponent:@"drivers.img"];
    BOOL hasDisk1 = [[NSFileManager defaultManager] fileExistsAtPath:disk1Path];
    if (winios_machine_is_linux()) {
        /* The installer disk: started by the firmware while the system disk is blank. Once the installer
           has put the system on it (it reports 75 or more), it is not needed any more. */
        NSString *inst = [dir stringByAppendingPathComponent:@"installer.img"];
        hasDisk1 = [[NSFileManager defaultManager] fileExistsAtPath:inst];
        disk1Path = inst;
        NSString *st = [self archInstallStatus];
        if (hasDisk1 && st && st.intValue >= 75 && ![st hasPrefix:@"error"]) {
            [[NSFileManager defaultManager] removeItemAtPath:inst error:nil];
            hasDisk1 = NO;
            fprintf(stderr, "winvm: Arch installer done (%s): its disk is removed\n", st.UTF8String);
        }
    }
    /* The app carries the WinKit disk itself (winkit.img, put in by scripts/embed_gpu3d.sh): used when
       none was imported, or when the imported one is older than the app's, so a new app brings its
       scripts and drivers along. */
    NSString *bundledKit = [[NSBundle mainBundle] pathForResource:@"winkit" ofType:@"img"];
    if (bundledKit && !winios_machine_is_linux()) { /* Windows drivers and scripts: nothing for Linux */
        NSDate *mine = [[NSFileManager defaultManager] attributesOfItemAtPath:bundledKit error:nil][NSFileModificationDate];
        NSDate *theirs = hasDisk1 ? [[NSFileManager defaultManager] attributesOfItemAtPath:disk1Path error:nil][NSFileModificationDate] : nil;
        if (!hasDisk1 || (mine && theirs && [mine compare:theirs] == NSOrderedDescending)) {
            fprintf(stderr, "winvm: WinKit disk from the app (%s)\n", hasDisk1 ? "the imported one is older" : "none imported");
            disk1Path = bundledKit;
            hasDisk1 = YES;
        }
    }

    _configuredRamMB = ramMB;
    _configuredCPUs = 4;

    /* virtio-gpu 3D: virglrenderer + DXMT frameworks embedded in the app (see virtio_gpu3d.c). */
    NSString *fwDir = [[NSBundle mainBundle] privateFrameworksPath];
    NSString *vrPath = [fwDir stringByAppendingPathComponent:@"virglrenderer.1.framework/virglrenderer.1"];
    /* Opt-in while the Windows 3D driver is unfinished: Documents/gpu3d.on turns it on. */
    NSString *gpu3dFlag = [[self documentsPath] stringByAppendingPathComponent:@"gpu3d.on"];
    /* Two places: Documents/gpu3d.on, and Documents/Shared/gpu3d.on which the guest can write
       (http://10.0.2.4/), so the Windows-side setup can switch host 3D on by itself. 3D is on when
       either file exists and does not say "off". */
    BOOL gpu3dOn = NO;
    for (NSString *flag in @[gpu3dFlag, [[[self documentsPath] stringByAppendingPathComponent:@"Shared"]
                                            stringByAppendingPathComponent:@"gpu3d.on"]]) {
        NSString *t = [[[NSString stringWithContentsOfFile:flag encoding:NSUTF8StringEncoding error:nil]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
        if (t != nil && ![t hasPrefix:@"off"] && ![t hasPrefix:@"0"]) gpu3dOn = YES;
    }
    /* ---- 3D boot guard (ours): a 3D-enabled boot that never settles before the app goes away
       leaves "armed" behind; the next boot then stays on the 2D device until the user deletes
       Documents/gpu3d_guard6.txt. Keeps a bad 3D state from turning into a crash loop. ---- */
    NSString *guardPath = [[self documentsPath] stringByAppendingPathComponent:@"gpu3d_guard6.txt"];
    BOOL gpu3dBoot3D = NO;
    if (!winios_machine_is_linux()) {
        NSString *g = [[NSString stringWithContentsOfFile:guardPath encoding:NSUTF8StringEncoding error:nil]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (gpu3dOn && g.length && ![g isEqualToString:@"ok"]) {
            if ([g isEqualToString:@"armed"]) {
                [@"tripped\n" writeToFile:guardPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
            }
            gpu3dOn = NO;
            fprintf(stderr, "winvm: gpu3d guard active (state %s) -> booting on the 2D device\n", g.UTF8String);
        } else if (!gpu3dOn) {
            [[NSFileManager defaultManager] removeItemAtPath:guardPath error:nil];
        }
        if (gpu3dOn) {
            [@"armed\n" writeToFile:guardPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
            gpu3dBoot3D = YES;
        }
    }
    /* Linux: always 3D. Its Mesa (virgl driver) draws OpenGL through virglrenderer's VIRGL capset,
       which this renderer runs on ANGLE/Metal; nothing has to be installed on the guest side first. */
    if (winios_machine_is_linux()) gpu3dOn = getenv("HV_NO_GPU3D") == NULL;
    /* Venus: Vulkan 1.4 for Linux guests, run on the host's Vulkan through the manifests the app
       carries. MoltenVK by default: KosmicKrisp hangs the app when the guest starts Vulkan (and
       trips a Metal validation assert: linear 2D-array textures). OpenGL stays on virgl.
       HV_NO_VENUS=1 turns it off, HV_VK_DRIVER=kosmickrisp picks the other driver. */
    if (winios_machine_is_linux() && !getenv("HV_NO_VENUS")) setenv("HV_GPU3D_VENUS", "1", 0);
    if (winios_machine_is_linux()) {
        NSString *icd = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"vulkan/icd.d"];
        const char *drv = getenv("HV_VK_DRIVER");
        NSString *json = [icd stringByAppendingPathComponent:(drv && !strcmp(drv, "kosmickrisp")) ? @"kosmickrisp_mesa_icd.json" : @"MoltenVK_icd.json"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:json]) setenv("VK_DRIVER_FILES", json.fileSystemRepresentation, 0);
    }
    if (fwDir && [[NSFileManager defaultManager] fileExistsAtPath:vrPath] && gpu3dOn) {
        NSString *dxmt = [fwDir stringByAppendingPathComponent:@"dxmt-native.framework/dxmt-native"];
        setenv("HV_GPU3D_FRAMEWORKS", fwDir.fileSystemRepresentation, 1);
        setenv("NPT_BACKEND", "dxmt", 0);
        setenv("NPT_D3D11_LIBRARY_PATH", dxmt.fileSystemRepresentation, 0);
        setenv("NPT_DXGI_LIBRARY_PATH", dxmt.fileSystemRepresentation, 0);
        setenv("NPT_D3D12_LIBRARY_PATH", dxmt.fileSystemRepresentation, 0);
        setenv("DXMT_LOG_LEVEL", winios_log_to_file ? "warn" : "none", 0);
        /* The renderer says why something failed; Linux guests (OpenGL through virgl) make it warn on
           every texture upload, so only errors for them. */
        setenv("VIRGL_LOG_LEVEL", winios_machine_is_linux() ? "error" : "warning", 0);
        if (winios_log_to_file) setenv("DXMT_LOG_PATH", [self documentsPath].fileSystemRepresentation, 0);
        /* Metal on iOS has no logic ops, which D3D 11.1 requires: a driver claiming 11.1 without them is
           rejected by the D3D11 runtime (DXGI_ERROR_DRIVER_INTERNAL_ERROR). */
        setenv("DXMT_CONFIG", "d3d11.maxFeatureLevel=11_0", 0);
        uint64_t winBytes = 0;
        void *win = winios_gpu_window(&winBytes);
        if (win) hv_vgpu3d_set_window(win, winBytes);
    }

    /* The CPU name Windows shows: Documents/cpu_name.txt if present, else from the device's chip. */
    {
        NSString *nameFile = [[self documentsPath] stringByAppendingPathComponent:@"cpu_name.txt"];
        NSString *cpuName = [[NSString stringWithContentsOfFile:nameFile encoding:NSUTF8StringEncoding error:nil]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (cpuName.length) setenv("HV_CPU_NAME", cpuName.UTF8String, 1);
    }

    /* The screen's refresh rate (Settings > Refresh rate): what the virtual display's EDID offers the guest.
       Linux only: Windows' display driver drops a preferred mode that is not 60 Hz, and with it the
       screen's own resolution, so Windows always gets 60. */
    {
        NSInteger hz = [[NSUserDefaults standardUserDefaults] integerForKey:@"winios.fps"];
        if (hz <= 0) hz = (NSInteger)MIN(120, (NSInteger)[UIScreen mainScreen].maximumFramesPerSecond); /* v27: default hz follows the screen (120 ProMotion), as VMViewModel.frameRate does since v23 */
        if (hz < 30) hz = 30;
        if (hz > 120) hz = 120;
        setenv("HV_DISPLAY_HZ", [NSString stringWithFormat:@"%ld", (long)hz].UTF8String, 1);
    }

    /* The machine's product name (what fastfetch shows as Host, Windows as the system model): the device
       it runs on. Documents/product_name.txt overrides it. */
    {
        NSString *nameFile = [[self documentsPath] stringByAppendingPathComponent:@"product_name.txt"];
        NSString *product = [[NSString stringWithContentsOfFile:nameFile encoding:NSUTF8StringEncoding error:nil]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *model = winios_model_identifier();
        if (!product.length) product = winios_model_name(model);
        setenv("HV_SMBIOS_PRODUCT", product.UTF8String, 1);
        setenv("HV_SMBIOS_MODEL", model.UTF8String, 1);
    }

    /* A vCPU waiting for an interrupt spins briefly before it sleeps: wake-ups (input, vsync, IPIs)
       then cost microseconds, not a scheduler round trip. */
    setenv("HV_WFI_SPIN", "40", 0);

    HvWinVmConfig cfg = {
        .code_fd = codePath.fileSystemRepresentation,
        .vars_fd = varsPath.fileSystemRepresentation,
        .disk0 = diskPath.fileSystemRepresentation,
        .disk1 = hasDisk1 ? disk1Path.fileSystemRepresentation : NULL,
        .share_dir = sharedDir.fileSystemRepresentation,
        .share_sock = shareSock.fileSystemRepresentation,
        .ncpus = _configuredCPUs,
        .ram_mb = _configuredRamMB,
        .jit_bytes = jit.size,
        .jit_rx = jit.rx_addr,
        .jit_rw = jit.rw_addr,
        .prealloc_ram = preallocRam,
        .no_net = 0,
        .enable_sound = 1,
        .log = 0,
        .stats_interval = getenv("HV_STATS") ? atoi(getenv("HV_STATS")) : 0, /* seconds between engine stats lines on stderr */
    };

    char err[256] = {0};
    if (hv_winvm_create(&cfg, err, sizeof err) != 0) {
        _vmStatus = [NSString stringWithFormat:@"VM create failed: %s", err];
        dispatch_async(_diagQueue, ^{ [self writeDiagnosticsSnapshot]; });
        [self notifyChanged];
        return;
    }

    os_unfair_lock_lock(&_metricsLock);
    uint32_t gpuW = _gpuPrefW, gpuH = _gpuPrefH;
    os_unfair_lock_unlock(&_metricsLock);
    if (gpuW && gpuH) hv_winvm_set_preferred_display(gpuW, gpuH); /* before the driver starts: no event needed */
    [self publishWantedResolution:gpuW height:gpuH];

    CAMetalLayer *layer = _pendingLayer;
    if (layer) {
        hv_winvm_set_display_layer((__bridge void *)layer);
    }

    _vmRunning = YES;
    _bootStartTime = CFAbsoluteTimeGetCurrent();
    _diagTickCount = 0;
    _lastMachTicks = mach_absolute_time();
    _lastWfiTicks = 0;
    _lastWfiIdlePct = 0.0;
    _vmStatus = [NSString stringWithFormat:@"Running %@ (%d vCPUs, %llu MB RAM)",
                 winios_machine_is_linux() ? @"Arch Linux ARM" : @"Windows11SG ARM64", _configuredCPUs, _configuredRamMB];
    [[UIApplication sharedApplication] setIdleTimerDisabled:YES];

    hv_winvm_start(1, vm_exit_trampoline);

    { /* v23: scripted pointer motion for input-latency / frame-rate measurement.
         Launch with --env WINIOS_BENCH_SECS=25 [--env WINIOS_BENCH_DELAY=20] */
        const char *bs = getenv("WINIOS_BENCH_SECS");
        if (bs && atoi(bs) > 0) {
            int secs = atoi(bs);
            double delay = getenv("WINIOS_BENCH_DELAY") ? atof(getenv("WINIOS_BENCH_DELAY")) : 20.0;
            if (delay < 0) delay = 0;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * (double)NSEC_PER_SEC)),
                           dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                extern double sin(double);
                const double kTwoPi = 6.283185307179586;
                struct timespec t0;
                clock_gettime(CLOCK_MONOTONIC, &t0);
                fprintf(stderr, "bench: pointer start %d s (delay %.0f s)\n", secs, delay);
                for (;;) {
                    struct timespec tn;
                    clock_gettime(CLOCK_MONOTONIC, &tn);
                    double el = (double)(tn.tv_sec - t0.tv_sec) + (double)(tn.tv_nsec - t0.tv_nsec) * 1e-9;
                    if (el >= (double)secs) break;
                    double x = 0.5 + 0.36 * sin(kTwoPi * 0.33 * el);
                    double y = 0.5 + 0.26 * sin(kTwoPi * 0.21 * el + 1.1);
                    hv_winvm_tablet(x, y, 0, 0);
                    struct timespec ts = {0, 8333333}; /* ~120 Hz */
                    nanosleep(&ts, NULL);
                }
                fprintf(stderr, "bench: pointer done\n");
            });
        }
    }

    [self startDiagTimer];
    if (gpu3dBoot3D) {
        __weak typeof(self) gws = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30ull * NSEC_PER_SEC)), _diagQueue, ^{
            typeof(self) gss = gws;
            if (gss && gss->_vmRunning) {
                BOOL ok = [@"ok\n" writeToFile:guardPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
                fprintf(stderr, "winvm: gpu3d guard: 3D boot settled%s\n", ok ? ", 3D allowed next time" : " but guard write FAILED");
            }
        });
    }
    dispatch_async(_diagQueue, ^{ [self writeDiagnosticsSnapshot]; });
    [self notifyChanged];
}

- (void)startDiagTimer {
    [self stopDiagTimer];
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _diagQueue);
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                              8ull * NSEC_PER_SEC,
                              1ull * NSEC_PER_SEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf onDiagTickBackground];
    });
    _diagTimer = timer;
    dispatch_resume(timer);
}

- (void)stopDiagTimer {
    if (_diagTimer) {
        dispatch_source_cancel(_diagTimer);
        _diagTimer = nil;
    }
}

/* Recovery aid (no working guest display): Documents/type.request holds one command line; the app
   opens the Run box, types it, starts it elevated and accepts the UAC prompt. Runs on a worker thread. */
static void winios_key(uint8_t usage, int shift) {
    if (shift) { hv_winvm_key_hid(0xe1, 1); usleep(30000); }
    hv_winvm_key_hid(usage, 1); usleep(45000);
    hv_winvm_key_hid(usage, 0); usleep(30000);
    if (shift) { hv_winvm_key_hid(0xe1, 0); usleep(30000); }
}

static void winios_type_run(NSString *text) {
    int plain = [text hasPrefix:@"!"]; /* "!": plain Enter, no elevation */
    int direct = [text hasPrefix:@">"]; /* ">": typed where the cursor is (a console), no Run box */
    if (plain || direct) text = [text substringFromIndex:1];
    if (direct) {
        plain = 1;
    } else {
        winios_key(0x29, 0); /* Esc: wake the screen / close a stray box */
        sleep(1);
        hv_winvm_key_hid(0xe3, 1); usleep(40000);            /* Win+R */
        hv_winvm_key_hid(0x15, 1); usleep(50000);
        hv_winvm_key_hid(0x15, 0); usleep(30000);
        hv_winvm_key_hid(0xe3, 0);
        sleep(7);
    }
    const char *c = text.UTF8String;
    for (; *c; c++) {
        char ch = *c;
        if (ch >= 'a' && ch <= 'z') winios_key((uint8_t)(0x04 + ch - 'a'), 0);
        else if (ch >= 'A' && ch <= 'Z') winios_key((uint8_t)(0x04 + ch - 'A'), 1);
        else if (ch >= '1' && ch <= '9') winios_key((uint8_t)(0x1e + ch - '1'), 0);
        else if (ch == '0') winios_key(0x27, 0);
        else if (ch == ' ') winios_key(0x2c, 0);
        else if (ch == '-') winios_key(0x2d, 0);
        else if (ch == '_') winios_key(0x2d, 1);
        else if (ch == '.') winios_key(0x37, 0);
        else if (ch == '/') winios_key(0x38, 0);
        else if (ch == '|') winios_key(0x31, 1);
        else if (ch == '"') winios_key(0x34, 1);
        else if (ch == ':') winios_key(0x33, 1);
        else if (ch == ';') winios_key(0x33, 0);
        else if (ch == '=') winios_key(0x2e, 0);
    }
    sleep(1);
    if (plain) {
        winios_key(0x28, 0);
        return;
    }
    hv_winvm_key_hid(0xe0, 1); usleep(30000);            /* Ctrl+Shift+Enter: run elevated */
    hv_winvm_key_hid(0xe1, 1); usleep(30000);
    hv_winvm_key_hid(0x28, 1); usleep(60000);
    hv_winvm_key_hid(0x28, 0); usleep(30000);
    hv_winvm_key_hid(0xe1, 0); hv_winvm_key_hid(0xe0, 0);
    for (int i = 0; i < 6; i++) {                        /* Alt+Y: Yes on the UAC prompt, whenever it shows */
        sleep(7);
        hv_winvm_key_hid(0xe2, 1); usleep(40000);
        hv_winvm_key_hid(0x1c, 1); usleep(60000);
        hv_winvm_key_hid(0x1c, 0); usleep(30000);
        hv_winvm_key_hid(0xe2, 0);
    }
}

/* Guest jobs: see the comment over kWiniosGrowScript / kWiniosDiagScript.  Called every diag tick
   (8 s) while the VM runs. */
- (void)serviceGuestJobs {
    NSString *docs = [self documentsPath];
    NSString *shared = [docs stringByAppendingPathComponent:@"Shared"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:shared withIntermediateDirectories:YES attributes:nil error:nil];
    /* v25: Shared/uac.hold (touched over the HTTP PUT channel) — while it is fresh (< 30 s) press
       Alt+Y every 2.5 s so a UAC prompt raised inside Windows is accepted automatically. */
    {
        NSDate *uacDate = [fm attributesOfItemAtPath:[shared stringByAppendingPathComponent:@"uac.hold"] error:nil][NSFileModificationDate];
        if (uacDate && (CFAbsoluteTimeGetCurrent() - uacDate.timeIntervalSinceReferenceDate) < 30.0) {
            static CFAbsoluteTime lastUacYes;
            CFAbsoluteTime uacNow = CFAbsoluteTimeGetCurrent();
            if (uacNow - lastUacYes > 2.5) {
                lastUacYes = uacNow;
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    hv_winvm_key_hid(0xe2, 1); usleep(30000);
                    hv_winvm_key_hid(0x1c, 1); usleep(50000);
                    hv_winvm_key_hid(0x1c, 0); usleep(20000);
                    hv_winvm_key_hid(0xe2, 0);
                });
            }
        }
    }
    NSDate *aliveDate = [fm attributesOfItemAtPath:[shared stringByAppendingPathComponent:@"agent_alive.txt"] error:nil][NSFileModificationDate];
    BOOL helperAlive = aliveDate && (CFAbsoluteTimeGetCurrent() - aliveDate.timeIntervalSinceReferenceDate) < 45.0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

    /* 1) disk grow: extend C: inside Windows.
       v14: pending/status live in the machine folder (Documents/Machines/Win11), where
       VMViewModel.growDisk writes them.  Until v13 this looked in Documents only, so a grow
       request was never seen and C: stayed at its old size on the grown disk. */
    NSString *machineDir = [self machineDirectory];
    NSString *pendPath = [machineDir stringByAppendingPathComponent:@"disk_grow_pending.txt"];
    if (![fm fileExistsAtPath:pendPath]) {
        NSString *oldPend = [docs stringByAppendingPathComponent:@"disk_grow_pending.txt"]; /* older layout */
        if ([fm fileExistsAtPath:oldPend]) pendPath = oldPend;
    }
    /* one-time migration: a disk that is already grown (>= 64 GB) but has no grow result yet lost
       its request to the old path bug -> ask for it once (until Windows reports a result). */
    if (![fm fileExistsAtPath:pendPath]) {
        NSString *diskPath = [machineDir stringByAppendingPathComponent:@"windows11.img"];
        NSString *statusPath = [machineDir stringByAppendingPathComponent:@"disk_grow_status.txt"];
        NSDictionary *da = [fm attributesOfItemAtPath:diskPath error:nil];
        unsigned long long diskSize = [da[NSFileSize] unsignedLongLongValue];
        if (da && diskSize >= (64ull << 30) && ![fm fileExistsAtPath:statusPath]) {
            NSString *gb = [NSString stringWithFormat:@"%llu\n", diskSize >> 30];
            if ([gb writeToFile:[machineDir stringByAppendingPathComponent:@"disk_grow_pending.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
                pendPath = [machineDir stringByAppendingPathComponent:@"disk_grow_pending.txt"];
                fprintf(stderr, "winvm: disk grow: disk is %llu GB but C: was never extended (old pending-path bug): asking once\n", diskSize >> 30);
            }
        }
    }
    NSString *pend = [NSString stringWithContentsOfFile:pendPath encoding:NSUTF8StringEncoding error:nil];
    if (pend) {
        NSString *resPath = [shared stringByAppendingPathComponent:@"disk_grow_result.txt"];
        NSString *resTxt = [NSString stringWithContentsOfFile:resPath encoding:NSUTF8StringEncoding error:nil];
        NSString *resTrim = [resTxt stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        BOOL final = resTrim.length && ([resTrim hasSuffix:@"done"] || [resTrim rangeOfString:@"ERROR"].location != NSNotFound);
        if (final) {
            [resTxt writeToFile:[machineDir stringByAppendingPathComponent:@"disk_grow_status.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
            NSString *tail = resTrim;
            NSRange r = [tail rangeOfString:@"\n" options:NSBackwardsSearch];
            if (r.location != NSNotFound) tail = [tail substringFromIndex:r.location + 1];
            fprintf(stderr, "winvm: disk grow finished in Windows: %s\n", tail.UTF8String);
            [fm removeItemAtPath:pendPath error:nil];
            [fm removeItemAtPath:resPath error:nil];
            g_winiosGrowJobSentAt = 0;
            g_winiosGrowUacBoostAt = 0;
            g_winiosGrowUacBoosts = 0;
        } else if (helperAlive && (now - g_winiosGrowJobSentAt > 120.0)) {
            [[NSString stringWithUTF8String:kWiniosGrowScript] writeToFile:[shared stringByAppendingPathComponent:@"grow.ps1"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
            NSString *job = [NSString stringWithFormat:@"%@\r\ncurl.exe -s -o %%TEMP%%\\grow.ps1 http://10.0.2.4/grow.ps1 & start \"\" /min powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File %%TEMP%%\\grow.ps1\r\n", [[NSUUID UUID] UUIDString]];
            [job writeToFile:[shared stringByAppendingPathComponent:@"agent_job.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
            g_winiosGrowJobSentAt = now;
            g_winiosGrowUacBoostAt = 0;
            g_winiosGrowUacBoosts = 0;
            fprintf(stderr, "winvm: disk grow: asked the WinKit helper to extend C: (target %s GB)\n",
                    [pend stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].UTF8String);
        } else if (g_winiosGrowJobSentAt > 0 && helperAlive &&
                   now - g_winiosGrowJobSentAt > 14.0 && now - g_winiosGrowUacBoostAt > 4.0 && g_winiosGrowUacBoosts < 10) {
            /* grow.ps1 needs administrator rights; the WinKit helper runs as the desktop user, so
               Windows shows a UAC prompt (是(Y) / Yes).  Press Alt+Y for it, a few times. */
            g_winiosGrowUacBoosts++;
            g_winiosGrowUacBoostAt = now;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                hv_winvm_key_hid(0xe2, 1); usleep(40000);
                hv_winvm_key_hid(0x1c, 1); usleep(60000);
                hv_winvm_key_hid(0x1c, 0); usleep(30000);
                hv_winvm_key_hid(0xe2, 0);
            });
            fprintf(stderr, "winvm: disk grow: pressed Alt+Y for the UAC prompt (%d)\n", g_winiosGrowUacBoosts);
        }
    }

    /* 2) one-shot Windows diagnostics after this build is installed (result: Shared/windiag.txt) */
    NSString *sentPath = [docs stringByAppendingPathComponent:@"windiag_sent.txt"];
    if (helperAlive && ![fm fileExistsAtPath:sentPath]) {
        [[NSString stringWithUTF8String:kWiniosDiagScript] writeToFile:[shared stringByAppendingPathComponent:@"windiag.ps1"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        NSString *job = [NSString stringWithFormat:@"%@\r\ncurl.exe -s -o %%TEMP%%\\windiag.ps1 http://10.0.2.4/windiag.ps1 & start \"\" /min powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File %%TEMP%%\\windiag.ps1\r\n", [[NSUUID UUID] UUIDString]];
        [job writeToFile:[shared stringByAppendingPathComponent:@"agent_job.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [@"sent\n" writeToFile:sentPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        fprintf(stderr, "winvm: diagnostics: asked the WinKit helper to write Shared/windiag.txt\n");
    }
}

/* ---- one-shot boot fix (ours): no more blue "Your PC couldn't turn off properly" screen ----------------
   After this build is installed, once the WinKit helper is alive inside Windows, publish bootfix.ps1 and
   post a job (agent_job.txt): bcdedit bootstatuspolicy ignoreallfailures + recoveryenabled No +
   powercfg /h off (no fast startup / hibernation) -> Boot Manager stops showing the 0xc0000001 recovery
   screen after the app was closed without shutting Windows down.  Result: Shared/bootfix_result.txt. */
static const char *kWiniosBootFixScript = "# WindowsiOS bootfix.ps1: stop the blue \"Recovery - Your PC couldn't turn off properly\" (0xc0000001)\n# screen that Boot Manager shows after the app was closed without shutting Windows down.\n$ErrorActionPreference = 'Continue'\n$u = 'http://10.0.2.4'\nfunction PutLog($text) {\n    try {\n        $f = Join-Path $env:TEMP 'winios_bootfix_result.txt'\n        [IO.File]::WriteAllText($f, $text)\n        Invoke-WebRequest -UseBasicParsing -Method Put -Uri \"$u/bootfix_result.txt\" -InFile $f -TimeoutSec 15 | Out-Null\n    } catch {}\n}\n$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)\nif (-not $admin) {\n    try {\n        Start-Process powershell.exe -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command \"irm http://10.0.2.4/bootfix.ps1 | iex\"' -ErrorAction Stop\n    } catch {\n        PutLog (\"elevate_failed: \" + $_.Exception.Message + \"`r`nERROR: could not get administrator rights\")\n    }\n    return\n}\n$o = New-Object System.Collections.Generic.List[string]\nfunction Say($t) { $script:o.Add([string]$t); PutLog ($script:o -join \"`r`n\") }\ntry {\n    Say (\"admin=1 user=\" + $env:USERNAME)\n    $b = & bcdedit.exe /enum '{default}' 2>&1 | Out-String\n    Say (\"before: \" + (($b -replace \"\\s+\", \" \").Trim()))\n    $r1 = & bcdedit.exe /set '{default}' bootstatuspolicy IgnoreAllFailures 2>&1 | Out-String\n    Say (\"set bootstatuspolicy: \" + ($r1 -replace \"\\s+\", \" \").Trim())\n    $r2 = & bcdedit.exe /set '{default}' recoveryenabled No 2>&1 | Out-String\n    Say (\"set recoveryenabled: \" + ($r2 -replace \"\\s+\", \" \").Trim())\n    $r3 = & bcdedit.exe /set '{default}' bootmenupolicy Standard 2>&1 | Out-String\n    Say (\"set bootmenupolicy: \" + ($r3 -replace \"\\s+\", \" \").Trim())\n    $h = & powercfg.exe /h off 2>&1 | Out-String\n    Say (\"powercfg /h off: \" + ($h -replace \"\\s+\", \" \").Trim())\n    try {\n        Set-ItemProperty -Path 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Power' -Name HiberbootEnabled -Value 0 -Type DWord -ErrorAction Stop\n        Say \"fast startup off\"\n    } catch { Say (\"fast startup: \" + $_.Exception.Message) }\n    $a = & bcdedit.exe /enum '{default}' 2>&1 | Out-String\n    Say (\"after: \" + (($a -replace \"\\s+\", \" \").Trim()))\n    Say \"done\"\n} catch {\n    Say (\"ERROR: \" + $_.Exception.Message)\n}\n";

/* Guest job 3: one-shot boot fix (see kWiniosBootFixScript).  Called every diag tick while Windows runs. */
- (void)serviceBootFix {
    NSString *docs = [self documentsPath];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *sentPath = [docs stringByAppendingPathComponent:@"bootfix_sent.txt"];
    if ([fm fileExistsAtPath:sentPath]) return;
    NSString *shared = [docs stringByAppendingPathComponent:@"Shared"];
    [fm createDirectoryAtPath:shared withIntermediateDirectories:YES attributes:nil error:nil];
    NSDate *aliveDate = [fm attributesOfItemAtPath:[shared stringByAppendingPathComponent:@"agent_alive.txt"] error:nil][NSFileModificationDate];
    BOOL helperAlive = aliveDate && (CFAbsoluteTimeGetCurrent() - aliveDate.timeIntervalSinceReferenceDate) < 45.0;
    if (!helperAlive) return;
    [[NSString stringWithUTF8String:kWiniosBootFixScript] writeToFile:[shared stringByAppendingPathComponent:@"bootfix.ps1"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSString *job = [NSString stringWithFormat:@"%@\r\ncurl.exe -s -o %%TEMP%%\\bootfix.ps1 http://10.0.2.4/bootfix.ps1 & start \"\" /min powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File %%TEMP%%\\bootfix.ps1\r\n", [[NSUUID UUID] UUIDString]];
    [job writeToFile:[shared stringByAppendingPathComponent:@"agent_job.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [@"sent\n" writeToFile:sentPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    fprintf(stderr, "winvm: bootfix: asked the WinKit helper to ignore boot failures / disable fast startup\n");
}


/* ours (v14): run TrollStore's root helper; returns "rc=<exit status>\n<output>".
   install force <ipa>: installs an IPA over this app (the helper ends this process).  enable-jit
   <bundle>: ptrace attach/detach -> CS_DEBUGGED.  Blocking: call from a background queue. */
- (NSString *)runTrollStoreHelper:(NSArray<NSString *> *)args {
    NSString *out = nil;
    int rc = winios_run_trollstore_helper(args, &out);
    return [NSString stringWithFormat:@"rc=%d\n%@", rc, out ?: @""];
}


/* ours (v15): 内部 JIT —— 用配对文件在设备内部走 usbmuxd -> lockdownd -> debugserver，给本进程 CS_DEBUGGED。
   返回 "rc=<n>\n<说明>"；rc==0 之后调 tryAcquireJIT: 即可拿到 JIT 权限。阻塞，放后台队列。 */
- (NSString *)enableJITWithPairingFile:(NSString *)path {
    char status[512];
    status[0] = 0;
    const char *p = path.UTF8String ?: "";
    int rc = winios_pairjit_enable(p, status, sizeof(status));
    fprintf(stderr, "[winios] enableJITWithPairingFile: rc=%d %s\n", rc, status);
    return [NSString stringWithFormat:@"rc=%d\n%s", rc, status];
}


- (void)onDiagTickBackground {
    _diagTickCount++;
    if (_vmRunning) {
        /* Documents/serial.in (dropped in over USB): typed into the guest's serial console as is. */
        NSString *serialReq = [[self documentsPath] stringByAppendingPathComponent:@"serial.in"];
        NSData *serialData = [NSData dataWithContentsOfFile:serialReq];
        if (serialData.length) {
            unlink(serialReq.fileSystemRepresentation);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                hv_winvm_serial_send(serialData.bytes, serialData.length);
            });
        }
        NSString *typeReq = [[self documentsPath] stringByAppendingPathComponent:@"type.request"];
        NSString *text = [NSString stringWithContentsOfFile:typeReq encoding:NSUTF8StringEncoding error:nil];
        if (text.length) {
            unlink(typeReq.fileSystemRepresentation);
            text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ winios_type_run(text); });
        }
        /* Documents/pointer.request (testing over USB): lines "x y [buttons]", 0..1 across the screen,
           sent as tablet moves 16 ms apart, like a finger on the trackpad. */
        NSString *ptrReq = [[self documentsPath] stringByAppendingPathComponent:@"pointer.request"];
        NSString *ptr = [NSString stringWithContentsOfFile:ptrReq encoding:NSUTF8StringEncoding error:nil];
        if (ptr.length) {
            unlink(ptrReq.fileSystemRepresentation);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                for (NSString *line in [ptr componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
                    NSArray<NSString *> *f = [[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]
                        componentsSeparatedByString:@" "];
                    if (f.count < 2) continue;
                    hv_winvm_tablet(f[0].doubleValue, f[1].doubleValue, f.count > 2 ? (uint8_t)f[2].intValue : 0, 0);
                    usleep(16000);
                }
            });
        }
    }
    if (_vmRunning && !winios_machine_is_linux()) { [self serviceGuestJobs]; [self serviceBootFix]; }
    [self writeDiagnosticsSnapshot];
    if (_vmRunning) {
        if ((_diagTickCount % 4u) == 0u) {
            hv_winvm_flush_disks();
        }
        double uptime = CFAbsoluteTimeGetCurrent() - _bootStartTime;
        NSString *docs = [self documentsPath];
        /* Documents/screenshot.request (dropped in over USB) asks for one fresh latest_screen.png. */
        NSString *req = [docs stringByAppendingPathComponent:@"screenshot.request"];
        BOOL requested = unlink(req.fileSystemRepresentation) == 0;
        if (uptime <= 240.0 || requested || getenv("WINIOS_ALWAYS_SCREENSHOT") != NULL) {
            NSString *tmpPng = [docs stringByAppendingPathComponent:@"latest_screen.png.tmp"];
            NSString *dstPng = [docs stringByAppendingPathComponent:@"latest_screen.png"];
            if (hv_winvm_save_png(tmpPng.fileSystemRepresentation) == 0) {
                rename(tmpPng.fileSystemRepresentation, dstPng.fileSystemRepresentation);
            }
        }
    }
    [self notifyChanged];
}

- (void)writeDiagnosticsSnapshot {
    NSString *docs = [self documentsPath];
    NSString *statusFile = [docs stringByAppendingPathComponent:@"boot_status.txt"];
    BOOL running = _vmRunning;
    double uptime = running ? (CFAbsoluteTimeGetCurrent() - _bootStartTime) : 0.0;
    uint32_t w = [self framebufferWidth], h = [self framebufferHeight];
    uint64_t frames = [self presentedFrames];

    int kbdReady = 0, tabReady = 0;
    uint64_t usbDelivered = 0;
    uint64_t jitUsedBytes = 0, jitCapBytes = 0, jitFullFlushes = 0, wfiTicks = 0;
    double wfiIdlePct = _lastWfiIdlePct;
    if (running) {
        hv_winvm_usb_stats(&kbdReady, &tabReady, &usbDelivered);
        hv_winvm_engine_stats(&jitUsedBytes, &jitCapBytes, &jitFullFlushes, &wfiTicks);
        uint64_t nowMach = mach_absolute_time();
        if (_lastMachTicks > 0 && nowMach > _lastMachTicks && wfiTicks >= _lastWfiTicks && _configuredCPUs > 0) {
            double pct = 100.0 * (double)(wfiTicks - _lastWfiTicks) /
                         ((double)(nowMach - _lastMachTicks) * (double)_configuredCPUs);
            if (pct < 0.0) pct = 0.0;
            if (pct > 100.0) pct = 100.0;
            wfiIdlePct = pct;
            _lastWfiIdlePct = pct;
        }
        _lastMachTicks = nowMach;
        _lastWfiTicks = wfiTicks;
    }

    os_unfair_lock_lock(&_metricsLock);
    CGSize pt = _screenSizePts;
    CGFloat scale = _screenScale;
    NSInteger hingeStatus = _hingeStatus;
    double hingeDeg = _hingeAngleDegrees;
    os_unfair_lock_unlock(&_metricsLock);

    char gpuLine[768] = "none";
    if (running && hv_winvm_gpu_status(gpuLine, sizeof gpuLine) < 0) snprintf(gpuLine, sizeof gpuLine, "none");

    NSString *txt = [NSString stringWithFormat:
        @"vm_running: %@\n"
        @"vm_status: %@\n"
        @"jit_live: %@\n"
        @"jit_status: %@\n"
        @"uptime_sec: %.1f\n"
        @"cpus: %d\n"
        @"ram_mb: %llu\n"
        @"avail_mem_mb: %llu\n"
        @"jit_used_mb: %.1f\n"
        @"jit_cap_mb: %.0f\n"
        @"jit_full_flushes: %llu\n"
        @"wfi_idle_pct: %.1f\n"
        @"fb_size: %ux%u\n"
        @"frames_presented: %llu\n"
        @"usb_kbd_ready: %d\n"
        @"usb_tab_ready: %d\n"
        @"usb_delivered: %llu\n"
        @"share_up: %d\n"
        @"oauth_safari: %d\n"
        @"hinge_status: %ld\n"
        @"hinge_angle_deg: %.1f\n"
        @"screen_pts: %.0fx%.0f @%.0fx\n"
        @"gpu: %s\n"
        @"gpu_hidpi: %d\n",
        running ? @"true" : @"false",
        _vmStatus ?: @"",
        self.isJITLive ? @"true" : @"false",
        self.jitStatusText ?: @"",
        uptime,
        _configuredCPUs,
        _configuredRamMB,
        [self availableMemoryMB],
        (double)jitUsedBytes / (1024.0 * 1024.0),
        (double)jitCapBytes / (1024.0 * 1024.0),
        jitFullFlushes,
        wfiIdlePct,
        w, h,
        frames,
        kbdReady,
        tabReady,
        usbDelivered,
        running ? hv_winvm_share_up() : 0,
        hv_share_url_handler_enabled(),
        (long)hingeStatus,
        hingeDeg,
        pt.width, pt.height, scale,
        gpuLine,
        (int)_hiDPIDisplay];
    { /* ours: open-fd count + RLIMIT_NOFILE (the 3D stack runs out of fds otherwise) */
        struct rlimit rl;
        unsigned long long cur = 0, mx = 0;
        if (getrlimit(RLIMIT_NOFILE, &rl) == 0) { cur = (unsigned long long)rl.rlim_cur; mx = (unsigned long long)rl.rlim_max; }
        char extra[128];
        snprintf(extra, sizeof extra, "open_fds: %d\nnofile_cur: %llu\nnofile_max: %llu\n", winios_fd_count(), cur, mx);
        txt = [txt stringByAppendingString:[NSString stringWithUTF8String:extra]];
    }
    { /* v19: runtime dirs / tmp writability (unsandboxed TMPDIR pointed to /var/tmp) */
        const char *td = getenv("TMPDIR"), *hm = getenv("HOME");
        NSString *rt = winios_runtime_tmp_dir();
        int wok = rt.length ? access(rt.fileSystemRepresentation, W_OK | X_OK) : -1;
        char extra2[1024];
        snprintf(extra2, sizeof extra2, "env_tmpdir: %s\nenv_home: %s\nruntime_tmp: %s\nruntime_tmp_writable: %d\n",
                 td ? td : "(null)", hm ? hm : "(null)", rt ? rt.UTF8String : "(null)", wok);
        txt = [txt stringByAppendingString:[NSString stringWithUTF8String:extra2]];
    }
    { /* v23: presenter fps / refresh target / input latency diagnostics */
        int tfps = hv_fb_metal_fps();
        static uint64_t lastFrames; static double lastT;
        double fpsShown = 0;
        double nowT = CFAbsoluteTimeGetCurrent();
        if (running) {
            if (lastT > 0 && nowT > lastT && frames >= lastFrames)
                fpsShown = (double)(frames - lastFrames) / (nowT - lastT);
            lastFrames = frames; lastT = nowT;
        } else { lastT = 0; lastFrames = 0; }
        uint64_t tq = 0, tc = 0, td = 0, kd = 0, lav = 0, lmx = 0, lls = 0; uint32_t tb = 0;
        if (running) hv_winvm_input_stats(&tq, &tc, &td, &kd, &tb, &lav, &lmx, &lls);
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        char extra3[768];
        snprintf(extra3, sizeof extra3,
                 "present_fps: %.1f\npresent_target_fps: %d\n"
                 "input: tab_q=%llu tab_coal=%llu tab_delivered=%llu kbd_delivered=%llu backlog=%u lat_avg_us=%llu lat_max_us=%llu lat_last_us=%llu\n"
                 "defaults: fps=%ld jit_mb=%ld ram_mb=%ld direct_touch=%d autostart=%d\n",
                 fpsShown, tfps,
                 (unsigned long long)tq, (unsigned long long)tc, (unsigned long long)td, (unsigned long long)kd, tb,
                 (unsigned long long)lav, (unsigned long long)lmx, (unsigned long long)lls,
                 (long)[ud integerForKey:@"winios.fps"], (long)[ud integerForKey:@"winios.jitMB"],
                 (long)[ud integerForKey:@"winios.ramMB"],
                 [ud boolForKey:@"winios.directTouch"] ? 1 : 0, [ud boolForKey:@"winios.autoStart"] ? 1 : 0);
        txt = [txt stringByAppendingString:[NSString stringWithUTF8String:extra3]];
    }
    [txt writeToFile:statusFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (void)handleVMExitWithReason:(NSString *)reason {
    { /* 3D boot guard: a normal VM exit (guest shutdown) counts as a settled 3D boot */
        NSString *gp = [[self documentsPath] stringByAppendingPathComponent:@"gpu3d_guard6.txt"];
        NSString *g = [[NSString stringWithContentsOfFile:gp encoding:NSUTF8StringEncoding error:nil]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if ([g isEqualToString:@"armed"]) {
            [@"ok\n" writeToFile:gp atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
    }
    _vmRunning = NO;
    [self stopDiagTimer];
    [[UIApplication sharedApplication] setIdleTimerDisabled:NO];
    _vmStatus = [NSString stringWithFormat:@"Stopped (%@)", reason];
    dispatch_async(_diagQueue, ^{ [self writeDiagnosticsSnapshot]; });
    [self notifyChanged];
}

- (void)sendTabletNormalizedX:(double)x y:(double)y buttons:(uint8_t)buttons wheel:(int8_t)wheel {
    if (!_vmRunning) return;
    hv_winvm_tablet(x, y, buttons, wheel);
}

- (void)sendKeyHid:(uint8_t)usage down:(BOOL)down {
    if (!_vmRunning) return;
    hv_winvm_key_hid(usage, down ? 1 : 0);
}

- (void)tapKeyHid:(uint8_t)usage {
    if (!_vmRunning) return;
    hv_winvm_key_hid(usage, 1);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(35 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        hv_winvm_key_hid(usage, 0);
    });
}

- (void)sendKeyComboWithModifiers:(NSArray<NSNumber *> *)modifiers key:(uint8_t)usage {
    if (!_vmRunning) return;
    for (NSNumber *m in modifiers) {
        hv_winvm_key_hid((uint8_t)m.unsignedCharValue, 1);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(18 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        if (usage != 0) hv_winvm_key_hid(usage, 1);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(38 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            if (usage != 0) hv_winvm_key_hid(usage, 0);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                for (NSNumber *m in [modifiers reverseObjectEnumerator]) {
                    hv_winvm_key_hid((uint8_t)m.unsignedCharValue, 0);
                }
            });
        });
    });
}

- (void)sendWindowsKey {
    [self tapKeyHid:0xe3]; /* Left GUI / Windows key */
}

- (void)sendEscape {
    [self tapKeyHid:0x29]; /* Escape */
}

- (void)sendAltTab {
    [self sendKeyComboWithModifiers:@[@(0xe2)] key:0x2b];
}

- (void)sendCtrlAltDel {
    if (!_vmRunning) return;
    hv_winvm_send_ctrl_alt_del();
}

- (void)pressPowerButton {
    if (!_vmRunning) return;
    hv_winvm_power_button();
}

- (void)flushDisks {
    if (!_vmRunning) return;
    hv_winvm_flush_disks();
}

- (void)stopVM {
    if (!_vmRunning) return;
    hv_winvm_stop();
}

- (BOOL)useSafariForGuestLinks {
    return hv_share_url_handler_enabled() != 0;
}

- (void)setUseSafariForGuestLinks:(BOOL)useSafariForGuestLinks {
    hv_share_set_url_handler_enabled(useSafariForGuestLinks ? 1 : 0);
    [[NSUserDefaults standardUserDefaults] setBool:useSafariForGuestLinks forKey:@"winios.safariOAuthV2"];
}

- (nullable NSString *)takeGuestOpenURL {
    char *raw = hv_share_take_open_url();
    if (!raw) return nil;
    NSString *s = [NSString stringWithUTF8String:raw];
    free(raw);
    return s;
}

- (BOOL)takeGuestOAuthDone {
    return hv_share_take_oauth_done() != 0;
}

@end
