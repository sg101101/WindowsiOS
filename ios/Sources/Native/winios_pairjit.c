/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * winios_pairjit.c - ours (v15): "内部 JIT" with a pairing file.
 *
 * On the device itself: /var/run/usbmuxd -> lockdownd (StartSession + TLS with the pairing record's
 * host identity) -> StartService com.apple.debugserver.DVTSecureSocketProxy -> debugserver RSP
 * "vAttach;<our pid>" then "D".  The kernel then has CS_DEBUGGED set on this process, so
 * winios_jit_acquire() can map the writable+executable code cache.
 *
 * A debugger attach stops every thread of the attached process, so the attach/detach pair is sent
 * from a forked child (own process, keeps running while we are stopped).  The parent only waits
 * for CS_DEBUGGED to appear.
 */
#include "winios_pairjit.h"

#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <Security/SecureTransport.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#define PJ_LOG(fmt, ...) do { fprintf(stderr, "[pairjit] " fmt "\n", ##__VA_ARGS__); fflush(stderr); } while (0)

static void pj_setmsg(char *buf, size_t n, const char *fmt, ...) {
    if (!buf || n == 0) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, n, fmt, ap);
    va_end(ap);
}

/* ---------------- byte helpers ---------------- */

static void put32le(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xff);
    p[1] = (uint8_t)((v >> 8) & 0xff);
    p[2] = (uint8_t)((v >> 16) & 0xff);
    p[3] = (uint8_t)((v >> 24) & 0xff);
}
static uint32_t get32le(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static int fd_write_all(int fd, const void *buf, size_t n) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t off = 0;
    while (off < n) {
        ssize_t w = write(fd, p + off, n - off);
        if (w < 0) { if (errno == EINTR) continue; return -1; }
        if (w == 0) return -1;
        off += (size_t)w;
    }
    return 0;
}
static int fd_read_exact(int fd, void *buf, size_t n) {
    uint8_t *p = (uint8_t *)buf;
    size_t off = 0;
    while (off < n) {
        ssize_t r = read(fd, p + off, n - off);
        if (r < 0) { if (errno == EINTR) continue; return -1; }
        if (r == 0) return -1;
        off += (size_t)r;
    }
    return 0;
}

/* ---------------- CoreFoundation helpers ---------------- */

static CFTypeRef pj_dict_get(CFDictionaryRef d, const char *k1, const char *k2) {
    CFTypeRef v = NULL;
    if (k1) {
        CFStringRef key = CFStringCreateWithCString(NULL, k1, kCFStringEncodingUTF8);
        if (key) { v = CFDictionaryGetValue(d, key); CFRelease(key); }
        if (v) return v;
    }
    if (k2) {
        CFStringRef key = CFStringCreateWithCString(NULL, k2, kCFStringEncodingUTF8);
        if (key) { v = CFDictionaryGetValue(d, key); CFRelease(key); }
    }
    return v;
}

static char *pj_copy_cstring(CFTypeRef v) {
    if (!v || CFGetTypeID(v) != CFStringGetTypeID()) return NULL;
    CFStringRef s = (CFStringRef)v;
    CFIndex n = CFStringGetMaximumSizeForEncoding(CFStringGetLength(s), kCFStringEncodingUTF8) + 1;
    char *p = (char *)malloc((size_t)n);
    if (!p) return NULL;
    if (!CFStringGetCString(s, p, n, kCFStringEncodingUTF8)) { free(p); return NULL; }
    return p;
}

static uint8_t *pj_copy_bytes(CFTypeRef v, size_t *outLen) {
    *outLen = 0;
    if (!v) return NULL;
    CFTypeID t = CFGetTypeID(v);
    if (t == CFDataGetTypeID()) {
        CFIndex n = CFDataGetLength((CFDataRef)v);
        uint8_t *p = (uint8_t *)malloc((size_t)n + 1);
        if (!p) return NULL;
        if (n > 0) memcpy(p, CFDataGetBytePtr((CFDataRef)v), (size_t)n);
        p[n] = 0;
        *outLen = (size_t)n;
        return p;
    }
    if (t == CFStringGetTypeID()) {
        char *s = pj_copy_cstring(v);
        if (!s) return NULL;
        *outLen = strlen(s);
        return (uint8_t *)s;
    }
    return NULL;
}

/* ---------------- PEM / DER ---------------- */

static int pj_b64val(int c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
}

static const uint8_t *pj_memfind(const uint8_t *hay, size_t n, const char *needle) {
    size_t m = strlen(needle);
    if (m == 0 || n < m) return NULL;
    for (size_t i = 0; i + m <= n; i++) {
        if (memcmp(hay + i, needle, m) == 0) return hay + i;
    }
    return NULL;
}

/* PEM (-----BEGIN ...----- base64 -----END ...-----) -> DER.  A value that already is DER is copied. */
static uint8_t *pj_pem_to_der(const uint8_t *in, size_t n, size_t *outLen) {
    *outLen = 0;
    const uint8_t *begin = pj_memfind(in, n, "-----BEGIN");
    if (!begin) {
        uint8_t *copy = (uint8_t *)malloc(n + 1);
        if (!copy) return NULL;
        memcpy(copy, in, n);
        copy[n] = 0;
        *outLen = n;
        return copy;
    }
    const uint8_t *p = begin;
    const uint8_t *end = in + n;
    while (p < end && *p != '\n') p++;
    if (p < end) p++;
    const uint8_t *stop = pj_memfind(p, (size_t)(end - p), "-----END");
    if (!stop) stop = end;
    size_t cap = (size_t)(stop - p) * 3 / 4 + 16;
    uint8_t *out = (uint8_t *)malloc(cap);
    if (!out) return NULL;
    size_t o = 0;
    int quad[4];
    int qn = 0;
    for (const uint8_t *q = p; q < stop; q++) {
        int c = *q;
        if (c == '\r' || c == '\n' || c == ' ' || c == '\t') continue;
        if (c == '=') break;
        int v = pj_b64val(c);
        if (v < 0) continue;
        quad[qn++] = v;
        if (qn == 4) {
            out[o++] = (uint8_t)((quad[0] << 2) | (quad[1] >> 4));
            out[o++] = (uint8_t)(((quad[1] & 15) << 4) | (quad[2] >> 2));
            out[o++] = (uint8_t)(((quad[2] & 3) << 6) | quad[3]);
            qn = 0;
        }
    }
    if (qn == 3) {
        out[o++] = (uint8_t)((quad[0] << 2) | (quad[1] >> 4));
        out[o++] = (uint8_t)(((quad[1] & 15) << 4) | (quad[2] >> 2));
    } else if (qn == 2) {
        out[o++] = (uint8_t)((quad[0] << 2) | (quad[1] >> 4));
    }
    *outLen = o;
    return out;
}

typedef struct { uint8_t tag; const uint8_t *val; size_t len; const uint8_t *next; } PjTlv;

static bool pj_der_read(const uint8_t *p, const uint8_t *end, PjTlv *out) {
    if (p >= end) return false;
    uint8_t tag = *p++;
    if (p >= end) return false;
    size_t len = 0;
    if (*p < 0x80) {
        len = *p++;
    } else {
        int nb = *p++ & 0x7f;
        if (nb == 0 || nb > 4 || p + nb > end) return false;
        for (int i = 0; i < nb; i++) len = (len << 8) | *p++;
    }
    if (p + len > end) return false;
    out->tag = tag;
    out->val = p;
    out->len = len;
    out->next = p + len;
    return true;
}

/* PKCS#8 PrivateKeyInfo -> inner PKCS#1 RSAPrivateKey (an already PKCS#1 input is copied as is). */
static uint8_t *pj_pkcs1_from_key_der(const uint8_t *der, size_t n, size_t *outLen) {
    *outLen = 0;
    PjTlv outer, t1, t2, t3;
    const uint8_t *end = der + n;
    if (pj_der_read(der, end, &outer) && outer.tag == 0x30) {
        const uint8_t *p = outer.val;
        const uint8_t *oe = outer.val + outer.len;
        if (pj_der_read(p, oe, &t1) && t1.tag == 0x02) {              /* version INTEGER */
            if (pj_der_read(t1.next, oe, &t2) && t2.tag == 0x30) {    /* AlgorithmIdentifier */
                if (pj_der_read(t2.next, oe, &t3) && t3.tag == 0x04) { /* OCTET STRING */
                    uint8_t *k = (uint8_t *)malloc(t3.len + 1);
                    if (k) {
                        memcpy(k, t3.val, t3.len);
                        k[t3.len] = 0;
                        *outLen = t3.len;
                    }
                    return k;
                }
            }
        }
    }
    uint8_t *copy = (uint8_t *)malloc(n + 1);
    if (copy) {
        memcpy(copy, der, n);
        copy[n] = 0;
        *outLen = n;
    }
    return copy;
}

/* ---------------- identity (cert + private key from the pairing record) ---------------- */

static SecIdentityRef pj_create_identity(const uint8_t *certPem, size_t certLen,
                                         const uint8_t *keyPem, size_t keyLen,
                                         char *note, size_t noteLen) {
    size_t cd = 0, kd = 0, k1 = 0;
    uint8_t *certDer = pj_pem_to_der(certPem, certLen, &cd);
    uint8_t *keyDer = pj_pem_to_der(keyPem, keyLen, &kd);
    if (!certDer || cd == 0) { pj_setmsg(note, noteLen, "HostCertificate is not valid PEM/DER"); free(certDer); free(keyDer); return NULL; }
    if (!keyDer || kd == 0) { pj_setmsg(note, noteLen, "HostPrivateKey is not valid PEM/DER"); free(certDer); free(keyDer); return NULL; }
    uint8_t *pk1 = pj_pkcs1_from_key_der(keyDer, kd, &k1);
    if (!pk1 || k1 == 0) { pj_setmsg(note, noteLen, "HostPrivateKey DER unreadable"); free(certDer); free(keyDer); free(pk1); return NULL; }

    CFDataRef certData = CFDataCreate(NULL, certDer, (CFIndex)cd);
    SecCertificateRef cert = certData ? SecCertificateCreateWithData(NULL, certData) : NULL;
    if (certData) CFRelease(certData);
    if (!cert) { pj_setmsg(note, noteLen, "SecCertificateCreateWithData failed"); free(certDer); free(keyDer); free(pk1); return NULL; }

    CFDataRef keyData = CFDataCreate(NULL, pk1, (CFIndex)k1);
    SecKeyRef key = NULL;
    if (keyData) {
        int bits = 2048;
        CFNumberRef bitsNum = CFNumberCreate(NULL, kCFNumberIntType, &bits);
        const void *keys[3] = { kSecAttrKeyType, kSecAttrKeyClass, kSecAttrKeySizeInBits };
        const void *vals[3] = { kSecAttrKeyTypeRSA, kSecAttrKeyClassPrivate, bitsNum };
        CFDictionaryRef attrs = CFDictionaryCreate(NULL, keys, vals, 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFErrorRef err = NULL;
        if (attrs) key = SecKeyCreateWithData(keyData, attrs, &err);
        if (!key) {
            PJ_LOG("SecKeyCreateWithData(2048) failed code=%ld", err ? (long)CFErrorGetCode(err) : -1L);
            if (err) { CFRelease(err); err = NULL; }
            const void *keys2[2] = { kSecAttrKeyType, kSecAttrKeyClass };
            const void *vals2[2] = { kSecAttrKeyTypeRSA, kSecAttrKeyClassPrivate };
            CFDictionaryRef attrs2 = CFDictionaryCreate(NULL, keys2, vals2, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            if (attrs2) key = SecKeyCreateWithData(keyData, attrs2, &err);
            if (!key) {
                PJ_LOG("SecKeyCreateWithData(auto) failed code=%ld", err ? (long)CFErrorGetCode(err) : -1L);
            }
            if (err) { CFRelease(err); err = NULL; }
            if (attrs2) CFRelease(attrs2);
        }
        if (attrs) CFRelease(attrs);
        if (bitsNum) CFRelease(bitsNum);
        CFRelease(keyData);
    }
    free(certDer);
    free(keyDer);
    free(pk1);
    if (!key) { pj_setmsg(note, noteLen, "SecKeyCreateWithData failed for HostPrivateKey"); CFRelease(cert); return NULL; }

    /* SecIdentityCreate: public API on iOS 11.2+ (Security/SecIdentity.h) */
    SecIdentityRef ident = SecIdentityCreate(NULL, cert, key);
    CFRelease(key);
    if (!ident) { pj_setmsg(note, noteLen, "SecIdentityCreate failed (key does not match cert?)"); CFRelease(cert); return NULL; }
    CFRelease(cert);
    return ident;
}

/* ---------------- usbmuxd (plist protocol, like libusbmuxd's "plist" client) ---------------- */

static int g_pj_last_errno = 0;
static int g_pj_mux_err[3] = {0, 0, 0};

static int pj_connect_unix(const char *path) {
    g_pj_last_errno = 0;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) { g_pj_last_errno = errno; return -1; }
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof(sa));
    sa.sun_family = AF_UNIX;
    strncpy(sa.sun_path, path, sizeof(sa.sun_path) - 1);
    if (connect(fd, (struct sockaddr *)&sa, sizeof(sa)) != 0) { g_pj_last_errno = errno; close(fd); return -1; }
    return fd;
}

static int pj_connect_tcp4(const char *ip, uint16_t port) {
    g_pj_last_errno = 0;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) { g_pj_last_errno = errno; return -1; }
    struct sockaddr_in sa;
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = htons(port);
    if (inet_pton(AF_INET, ip, &sa.sin_addr) != 1) { g_pj_last_errno = EINVAL; close(fd); return -1; }
    if (connect(fd, (struct sockaddr *)&sa, sizeof(sa)) != 0) { g_pj_last_errno = errno; close(fd); return -1; }
    return fd;
}

static void pj_set_timeouts(int fd, int sec) {
    struct timeval tv;
    tv.tv_sec = sec;
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
}

static int pj_mux_open(void) {
    g_pj_mux_err[0] = g_pj_mux_err[1] = g_pj_mux_err[2] = 0;
    int fd = pj_connect_unix("/var/run/usbmuxd");
    if (fd >= 0) { PJ_LOG("usbmuxd: unix /var/run/usbmuxd"); pj_set_timeouts(fd, 10); return fd; }
    g_pj_mux_err[0] = g_pj_last_errno ? g_pj_last_errno : -1;
    PJ_LOG("usbmuxd: unix /var/run/usbmuxd failed errno=%d (%s)", g_pj_last_errno, strerror(g_pj_last_errno));
    fd = pj_connect_tcp4("127.0.0.1", 27015);
    if (fd >= 0) { PJ_LOG("usbmuxd: tcp 127.0.0.1:27015"); pj_set_timeouts(fd, 10); return fd; }
    g_pj_mux_err[1] = g_pj_last_errno ? g_pj_last_errno : -1;
    PJ_LOG("usbmuxd: tcp 127.0.0.1:27015 failed errno=%d (%s)", g_pj_last_errno, strerror(g_pj_last_errno));
    struct ifaddrs *ifa = NULL;
    if (getifaddrs(&ifa) == 0) {
        for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
            if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET) continue;
            if (strcmp(p->ifa_name, "en0") != 0) continue;
            char ip[64];
            struct sockaddr_in *sin = (struct sockaddr_in *)(void *)p->ifa_addr;
            if (inet_ntop(AF_INET, &sin->sin_addr, ip, sizeof(ip))) {
                fd = pj_connect_tcp4(ip, 27015);
                if (fd >= 0) { PJ_LOG("usbmuxd: tcp %s:27015", ip); pj_set_timeouts(fd, 10); break; }
                g_pj_mux_err[2] = g_pj_last_errno ? g_pj_last_errno : -1;
                PJ_LOG("usbmuxd: tcp %s:27015 failed errno=%d (%s)", ip, g_pj_last_errno, strerror(g_pj_last_errno));
            }
        }
        freeifaddrs(ifa);
    }
    return fd;
}

static CFMutableDictionaryRef pj_mux_request(const char *type) {
    CFMutableDictionaryRef d = CFDictionaryCreateMutable(NULL, 8, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (!d) return NULL;
    CFStringRef s = CFStringCreateWithCString(NULL, type, kCFStringEncodingUTF8);
    if (s) { CFDictionarySetValue(d, CFSTR("MessageType"), s); CFRelease(s); }
    CFDictionarySetValue(d, CFSTR("ClientVersionString"), CFSTR("WindowsiOS-sg"));
    CFDictionarySetValue(d, CFSTR("ProgName"), CFSTR("WindowsiOS"));
    int ver = 3;
    CFNumberRef n = CFNumberCreate(NULL, kCFNumberIntType, &ver);
    if (n) { CFDictionarySetValue(d, CFSTR("kLibUSBMuxVersion"), n); CFRelease(n); }
    return d;
}

static int pj_mux_send(int fd, CFDictionaryRef dict, uint32_t tag) {
    CFDataRef x = CFPropertyListCreateData(NULL, dict, kCFPropertyListXMLFormat_v1_0, 0, NULL);
    if (!x) return -1;
    CFIndex n = CFDataGetLength(x);
    uint32_t total = 16 + (uint32_t)n;
    uint8_t hdr[16];
    put32le(hdr, total);
    put32le(hdr + 4, 1); /* version: plist */
    put32le(hdr + 8, 8); /* message: PLIST */
    put32le(hdr + 12, tag);
    int rc = fd_write_all(fd, hdr, 16);
    if (rc == 0) rc = fd_write_all(fd, CFDataGetBytePtr(x), (size_t)n);
    CFRelease(x);
    return rc;
}

static CFTypeRef pj_mux_recv(int fd) {
    uint8_t l[4];
    if (fd_read_exact(fd, l, 4) != 0) return NULL;
    uint32_t total = get32le(l);
    if (total < 16 || total > (1u << 20)) { PJ_LOG("usbmuxd: bad reply size %u", total); return NULL; }
    uint8_t *buf = (uint8_t *)malloc(total - 4);
    if (!buf) return NULL;
    if (fd_read_exact(fd, buf, total - 4) != 0) { free(buf); return NULL; }
    /* buf[0..12] = version, message, tag; payload follows */
    CFDataRef pl = CFDataCreate(NULL, buf + 12, (CFIndex)(total - 16));
    free(buf);
    if (!pl) return NULL;
    CFTypeRef r = CFPropertyListCreateWithData(NULL, pl, kCFPropertyListImmutable, NULL, NULL);
    CFRelease(pl);
    if (r && CFGetTypeID(r) != CFDictionaryGetTypeID()) { CFRelease(r); return NULL; }
    return r;
}

static int pj_mux_list_first_device(int fd) {
    int devid = 1;
    CFMutableDictionaryRef d = pj_mux_request("ListDevices");
    if (!d) return 1;
    if (pj_mux_send(fd, d, 1) == 0) {
        CFTypeRef r = pj_mux_recv(fd);
        if (r) {
            CFTypeRef lv = pj_dict_get((CFDictionaryRef)r, "DeviceList", NULL);
            if (lv && CFGetTypeID(lv) == CFArrayGetTypeID() && CFArrayGetCount((CFArrayRef)lv) > 0) {
                CFTypeRef item = CFArrayGetValueAtIndex((CFArrayRef)lv, 0);
                if (item && CFGetTypeID(item) == CFDictionaryGetTypeID()) {
                    CFTypeRef nv = pj_dict_get((CFDictionaryRef)item, "DeviceID", NULL);
                    if (nv && CFGetTypeID(nv) == CFNumberGetTypeID()) {
                        int v = 1;
                        if (CFNumberGetValue((CFNumberRef)nv, kCFNumberIntType, &v)) devid = v;
                    }
                }
            }
            CFRelease(r);
        }
    }
    CFRelease(d);
    PJ_LOG("usbmuxd: DeviceID=%d", devid);
    return devid;
}

static int pj_mux_connect_port(int fd, int devid, uint16_t port) {
    CFMutableDictionaryRef d = pj_mux_request("Connect");
    if (!d) return -1;
    CFNumberRef dn = CFNumberCreate(NULL, kCFNumberIntType, &devid);
    int pn = (int)htons(port);
    CFNumberRef pnum = CFNumberCreate(NULL, kCFNumberIntType, &pn);
    if (!dn || !pnum) {
        if (dn) CFRelease(dn);
        if (pnum) CFRelease(pnum);
        CFRelease(d);
        return -1;
    }
    CFDictionarySetValue(d, CFSTR("DeviceID"), dn);
    CFDictionarySetValue(d, CFSTR("PortNumber"), pnum);
    CFRelease(dn);
    CFRelease(pnum);
    int rc = pj_mux_send(fd, d, 2);
    CFRelease(d);
    if (rc != 0) return -1;
    CFTypeRef r = pj_mux_recv(fd);
    rc = -3;
    if (r) {
        int v = -1;
        CFTypeRef nv = pj_dict_get((CFDictionaryRef)r, "Number", NULL);
        if (nv && CFGetTypeID(nv) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)nv, kCFNumberIntType, &v);
        rc = (v == 0) ? 0 : -4;
        if (rc != 0) PJ_LOG("usbmuxd: Connect(port %u) refused, Number=%d", (unsigned)port, v);
        CFRelease(r);
    }
    return rc;
}

/* ---------------- TLS (SecureTransport) + lockdown framing ---------------- */

typedef struct {
    int fd;
    SSLContextRef ssl;
} PJConn;

static OSStatus pj_ssl_read(SSLConnectionRef ref, void *data, size_t *len) {
    PJConn *c = (PJConn *)(void *)ref;
    ssize_t r = read(c->fd, data, *len);
    if (r < 0) {
        *len = 0;
        if (errno == EINTR) return errSSLWouldBlock;
        return (errno == EAGAIN || errno == EWOULDBLOCK) ? errSSLWouldBlock : errSSLClosedAbort;
    }
    if (r == 0) { *len = 0; return errSSLClosedGraceful; }
    *len = (size_t)r;
    return noErr;
}

static OSStatus pj_ssl_write(SSLConnectionRef ref, const void *data, size_t *len) {
    PJConn *c = (PJConn *)(void *)ref;
    ssize_t r = write(c->fd, data, *len);
    if (r < 0) {
        *len = 0;
        if (errno == EINTR) return errSSLWouldBlock;
        return (errno == EAGAIN || errno == EWOULDBLOCK) ? errSSLWouldBlock : errSSLClosedAbort;
    }
    *len = (size_t)r;
    return noErr;
}

static SSLContextRef pj_tls_start(PJConn *conn, SecIdentityRef ident, SecCertificateRef root, char *note, size_t noteLen) {
    SSLContextRef ctx = SSLCreateContext(NULL, kSSLClientSide, kSSLStreamType);
    if (!ctx) { pj_setmsg(note, noteLen, "SSLCreateContext failed"); return NULL; }
    SSLSetIOFuncs(ctx, pj_ssl_read, pj_ssl_write);
    SSLSetConnection(ctx, conn);

    CFMutableArrayRef certs = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    if (certs) {
        if (ident) CFArrayAppendValue(certs, ident);
        if (root) CFArrayAppendValue(certs, root);
        (void)SSLSetCertificate(ctx, certs);
        CFRelease(certs);
    }
    SSLSetSessionOption(ctx, kSSLSessionOptionBreakOnServerAuth, true);
    SSLSetProtocolVersionMin(ctx, kTLSProtocol12);
#ifdef kTLSProtocolMaxSupported
    SSLSetProtocolVersionMax(ctx, kTLSProtocolMaxSupported);
#else
    SSLSetProtocolVersionMax(ctx, kTLSProtocol13);
#endif

    OSStatus st = noErr;
    for (int i = 0; i < 40; i++) {
        st = SSLHandshake(ctx);
        if (st == noErr) break;
        if (st == errSSLPeerAuthCompleted) continue; /* accept the device cert (we trust the pairing record) */
        if (st == errSSLWouldBlock) continue;
        PJ_LOG("TLS handshake failed status=%d", (int)st);
        pj_setmsg(note, noteLen, "TLS handshake failed (%d)", (int)st);
        CFRelease(ctx);
        return NULL;
    }
    if (st != noErr) {
        pj_setmsg(note, noteLen, "TLS handshake timed out (%d)", (int)st);
        CFRelease(ctx);
        return NULL;
    }
    conn->ssl = ctx;
    return ctx;
}

static int pj_conn_write(PJConn *c, const void *buf, size_t n) {
    if (!c->ssl) return fd_write_all(c->fd, buf, n);
    const uint8_t *p = (const uint8_t *)buf;
    size_t off = 0;
    while (off < n) {
        size_t processed = 0;
        OSStatus st = SSLWrite(c->ssl, p + off, n - off, &processed);
        off += processed;
        if (st == noErr) continue;
        if (st == errSSLWouldBlock && processed > 0) continue;
        return -1;
    }
    return 0;
}

static int pj_conn_read_exact(PJConn *c, void *buf, size_t n) {
    if (!c->ssl) return fd_read_exact(c->fd, buf, n);
    uint8_t *p = (uint8_t *)buf;
    size_t off = 0;
    while (off < n) {
        size_t processed = 0;
        OSStatus st = SSLRead(c->ssl, p + off, n - off, &processed);
        off += processed;
        if (st == noErr) continue;
        if (st == errSSLWouldBlock && processed > 0) continue;
        return -1;
    }
    return 0;
}

static int pj_ld_send(PJConn *c, CFDictionaryRef dict) {
    CFDataRef x = CFPropertyListCreateData(NULL, dict, kCFPropertyListXMLFormat_v1_0, 0, NULL);
    if (!x) return -1;
    CFIndex n = CFDataGetLength(x);
    uint8_t hdr[4];
    hdr[0] = (uint8_t)((n >> 24) & 0xff);
    hdr[1] = (uint8_t)((n >> 16) & 0xff);
    hdr[2] = (uint8_t)((n >> 8) & 0xff);
    hdr[3] = (uint8_t)(n & 0xff);
    int rc = pj_conn_write(c, hdr, 4);
    if (rc == 0) rc = pj_conn_write(c, CFDataGetBytePtr(x), (size_t)n);
    CFRelease(x);
    return rc;
}

static CFTypeRef pj_ld_recv(PJConn *c) {
    uint8_t hdr[4];
    if (pj_conn_read_exact(c, hdr, 4) != 0) return NULL;
    uint32_t n = ((uint32_t)hdr[0] << 24) | ((uint32_t)hdr[1] << 16) | ((uint32_t)hdr[2] << 8) | (uint32_t)hdr[3];
    if (n == 0 || n > (4u << 20)) return NULL;
    uint8_t *buf = (uint8_t *)malloc(n);
    if (!buf) return NULL;
    if (pj_conn_read_exact(c, buf, n) != 0) { free(buf); return NULL; }
    CFDataRef pl = CFDataCreate(NULL, buf, (CFIndex)n);
    free(buf);
    if (!pl) return NULL;
    CFTypeRef r = CFPropertyListCreateWithData(NULL, pl, kCFPropertyListImmutable, NULL, NULL);
    CFRelease(pl);
    if (r && CFGetTypeID(r) != CFDictionaryGetTypeID()) { CFRelease(r); return NULL; }
    return r;
}

/* ---------------- debugserver RSP ---------------- */

static int pj_rsp_send(PJConn *c, const char *payload) {
    size_t n = strlen(payload);
    if (n == 0 || n > 200) return -1;
    char buf[256];
    buf[0] = '$';
    memcpy(buf + 1, payload, n);
    unsigned sum = 0;
    for (size_t i = 0; i < n; i++) sum += (unsigned char)payload[i];
    int m = snprintf(buf + 1 + n, sizeof(buf) - (1 + n), "#%02x", sum & 0xff);
    if (m != 3) return -1;
    return pj_conn_write(c, buf, 1 + n + 3);
}

static int pj_rsp_recv(PJConn *c, char *out, size_t cap) {
    for (int guard = 0; guard < 4096; guard++) {
        uint8_t ch;
        if (pj_conn_read_exact(c, &ch, 1) != 0) return -1;
        if (ch != '$') continue;
        size_t o = 0;
        for (;;) {
            uint8_t b;
            if (pj_conn_read_exact(c, &b, 1) != 0) return -1;
            if (b == '#') break;
            if (b == '}') {
                if (pj_conn_read_exact(c, &b, 1) != 0) return -1;
                b ^= 0x20;
            }
            if (o + 1 < cap) out[o++] = (char)b;
        }
        uint8_t cs[2];
        if (pj_conn_read_exact(c, cs, 2) != 0) return -1;
        out[o] = 0;
        return (int)o;
    }
    return -1;
}

static int pj_is_debugged(void) {
    uint32_t flags = 0;
    return syscall(169 /* SYS_csops */, getpid(), 0 /* CS_OPS_STATUS */, &flags, sizeof flags) == 0 &&
           (flags & 0x10000000u) != 0; /* CS_DEBUGGED */
}

/* ---------------- entry ---------------- */

int winios_pairjit_enable(const char *pairing_path, char *status, size_t status_size) {
    char note[256] = "ok";
    if (status && status_size) status[0] = 0;
    if (!pairing_path || !*pairing_path) {
        pj_setmsg(status, status_size, "no pairing file path");
        return -10;
    }

    /* ---- 1. pairing record ---- */
    FILE *f = fopen(pairing_path, "rb");
    if (!f) { pj_setmsg(status, status_size, "cannot open pairing file: %s", strerror(errno)); return -11; }
    fseek(f, 0, SEEK_END);
    long flen = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (flen <= 0 || flen > (4L << 20)) {
        fclose(f);
        pj_setmsg(status, status_size, "pairing file size bad (%ld)", flen);
        return -11;
    }
    uint8_t *fdata = (uint8_t *)malloc((size_t)flen);
    if (!fdata || fread(fdata, 1, (size_t)flen, f) != (size_t)flen) {
        fclose(f);
        free(fdata);
        pj_setmsg(status, status_size, "pairing file read failed");
        return -12;
    }
    fclose(f);
    CFDataRef fdf = CFDataCreate(NULL, fdata, (CFIndex)flen);
    free(fdata);
    CFTypeRef pl = fdf ? CFPropertyListCreateWithData(NULL, fdf, kCFPropertyListImmutable, NULL, NULL) : NULL;
    if (fdf) CFRelease(fdf);
    if (!pl || CFGetTypeID(pl) != CFDictionaryGetTypeID()) {
        if (pl) CFRelease(pl);
        pj_setmsg(status, status_size, "pairing file is not a plist dictionary");
        return -13;
    }
    CFDictionaryRef rec = (CFDictionaryRef)pl;

    char *hostID = pj_copy_cstring(pj_dict_get(rec, "HostID", "host_id"));
    char *buid = pj_copy_cstring(pj_dict_get(rec, "SystemBUID", "system_buid"));
    size_t certLen = 0, keyLen = 0, rootLen = 0;
    uint8_t *certPem = pj_copy_bytes(pj_dict_get(rec, "HostCertificate", "host_certificate"), &certLen);
    uint8_t *keyPem = pj_copy_bytes(pj_dict_get(rec, "HostPrivateKey", "host_private_key"), &keyLen);
    uint8_t *rootPem = pj_copy_bytes(pj_dict_get(rec, "RootCertificate", "root_certificate"), &rootLen);
    if (!hostID || !buid || !certPem || !keyPem || certLen == 0 || keyLen == 0) {
        pj_setmsg(status, status_size, "pairing record missing HostID/SystemBUID/HostCertificate/HostPrivateKey");
        CFRelease(pl);
        return -14;
    }
    PJ_LOG("pairing record: HostID=%s cert=%zu key=%zu root=%zu", hostID, certLen, keyLen, rootLen);

    SecIdentityRef ident = pj_create_identity(certPem, certLen, keyPem, keyLen, note, sizeof(note));
    if (!ident) {
        pj_setmsg(status, status_size, "identity: %s", note);
        CFRelease(pl);
        return -15;
    }
    SecCertificateRef rootCert = NULL;
    if (rootPem && rootLen) {
        size_t rd = 0;
        uint8_t *rder = pj_pem_to_der(rootPem, rootLen, &rd);
        if (rder && rd) {
            CFDataRef rdf = CFDataCreate(NULL, rder, (CFIndex)rd);
            if (rdf) {
                rootCert = SecCertificateCreateWithData(NULL, rdf);
                CFRelease(rdf);
            }
        }
        free(rder);
    }

    /* ---- 2. usbmuxd -> lockdownd ---- */
    int fd = pj_mux_open();
    if (fd < 0) {
        pj_setmsg(status, status_size, "cannot reach usbmuxd (unix=%d/%s, 127.0.0.1=%d/%s, en0=%d/%s)", g_pj_mux_err[0], strerror(g_pj_mux_err[0]), g_pj_mux_err[1], strerror(g_pj_mux_err[1]), g_pj_mux_err[2], strerror(g_pj_mux_err[2]));
        return -20;
    }
    int devid = pj_mux_list_first_device(fd);
    if (pj_mux_connect_port(fd, devid, 62078) != 0) {
        pj_setmsg(status, status_size, "usbmuxd Connect(lockdownd 62078) failed");
        close(fd);
        return -21;
    }

    PJConn ld;
    ld.fd = fd;
    ld.ssl = NULL;

    CFMutableDictionaryRef req = CFDictionaryCreateMutable(NULL, 8, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (!req) {
        pj_setmsg(status, status_size, "out of memory");
        close(fd);
        return -22;
    }
    CFDictionarySetValue(req, CFSTR("Label"), CFSTR("WindowsiOS"));

    CFDictionarySetValue(req, CFSTR("Request"), CFSTR("QueryType"));
    CFTypeRef r = NULL;
    if (pj_ld_send(&ld, req) == 0) r = pj_ld_recv(&ld);
    if (!r) {
        pj_setmsg(status, status_size, "lockdownd QueryType: no reply");
        CFRelease(req);
        close(fd);
        return -24;
    }
    {
        char *type = pj_copy_cstring(pj_dict_get((CFDictionaryRef)r, "Type", NULL));
        PJ_LOG("lockdownd QueryType -> %s", type ? type : "(null)");
        free(type);
        CFRelease(r);
    }

    CFDictionarySetValue(req, CFSTR("Request"), CFSTR("StartSession"));
    {
        CFStringRef hs = CFStringCreateWithCString(NULL, hostID, kCFStringEncodingUTF8);
        CFStringRef bs = CFStringCreateWithCString(NULL, buid, kCFStringEncodingUTF8);
        if (hs) { CFDictionarySetValue(req, CFSTR("HostID"), hs); CFRelease(hs); }
        if (bs) { CFDictionarySetValue(req, CFSTR("SystemBUID"), bs); CFRelease(bs); }
    }
    r = NULL;
    if (pj_ld_send(&ld, req) == 0) r = pj_ld_recv(&ld);
    if (!r) {
        pj_setmsg(status, status_size, "lockdownd StartSession: no reply");
        CFRelease(req);
        close(fd);
        return -25;
    }
    {
        char *err = pj_copy_cstring(pj_dict_get((CFDictionaryRef)r, "Error", NULL));
        if (err) {
            pj_setmsg(status, status_size, "lockdownd StartSession Error: %s", err);
            PJ_LOG("StartSession failed: %s", err);
            free(err);
            CFRelease(r);
            CFRelease(req);
            close(fd);
            return -26;
        }
    }
    bool needSSL = false;
    {
        CFTypeRef eb = pj_dict_get((CFDictionaryRef)r, "EnableSessionSSL", NULL);
        if (eb && CFGetTypeID(eb) == CFBooleanGetTypeID()) needSSL = CFBooleanGetValue((CFBooleanRef)eb);
    }
    CFRelease(r);
    PJ_LOG("StartSession ok, EnableSessionSSL=%d", (int)needSSL);
    if (needSSL) {
        if (!pj_tls_start(&ld, ident, rootCert, note, sizeof(note))) {
            pj_setmsg(status, status_size, "lockdownd: %s", note);
            CFRelease(req);
            close(fd);
            return -27;
        }
    }

    CFDictionarySetValue(req, CFSTR("Request"), CFSTR("StartService"));
    CFDictionarySetValue(req, CFSTR("Service"), CFSTR("com.apple.debugserver.DVTSecureSocketProxy"));
    r = NULL;
    if (pj_ld_send(&ld, req) == 0) r = pj_ld_recv(&ld);
    if (!r) {
        pj_setmsg(status, status_size, "lockdownd StartService: no reply");
        CFRelease(req);
        if (ld.ssl) { SSLClose(ld.ssl); CFRelease(ld.ssl); }
        close(fd);
        return -28;
    }
    {
        char *err = pj_copy_cstring(pj_dict_get((CFDictionaryRef)r, "Error", NULL));
        if (err) {
            pj_setmsg(status, status_size, "lockdownd StartService Error: %s", err);
            PJ_LOG("StartService failed: %s", err);
            free(err);
            CFRelease(r);
            CFRelease(req);
            if (ld.ssl) { SSLClose(ld.ssl); CFRelease(ld.ssl); }
            close(fd);
            return -29;
        }
    }
    int port = 0;
    bool svcSSL = false;
    {
        CFTypeRef pv = pj_dict_get((CFDictionaryRef)r, "Port", NULL);
        if (pv && CFGetTypeID(pv) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)pv, kCFNumberIntType, &port);
        CFTypeRef sb = pj_dict_get((CFDictionaryRef)r, "EnableServiceSSL", NULL);
        if (sb && CFGetTypeID(sb) == CFBooleanGetTypeID()) svcSSL = CFBooleanGetValue((CFBooleanRef)sb);
    }
    CFRelease(r);
    CFRelease(req);
    PJ_LOG("StartService debugserver proxy -> Port=%d EnableServiceSSL=%d", port, (int)svcSSL);
    if (ld.ssl) { SSLClose(ld.ssl); CFRelease(ld.ssl); ld.ssl = NULL; }
    close(fd);
    if (port <= 0) {
        pj_setmsg(status, status_size, "lockdownd StartService returned no port");
        return -29;
    }

    /* ---- 3. debugserver proxy connection ---- */
    int fd2 = pj_mux_open();
    if (fd2 < 0) {
        pj_setmsg(status, status_size, "usbmuxd: second connection failed");
        return -30;
    }
    devid = pj_mux_list_first_device(fd2);
    if (pj_mux_connect_port(fd2, devid, (uint16_t)port) != 0) {
        pj_setmsg(status, status_size, "usbmuxd Connect(debugserver proxy port %d) failed", port);
        close(fd2);
        return -30;
    }
    pj_set_timeouts(fd2, 10);

    /* ---- 4. fork: child does TLS + vAttach(self) + D(detach) ---- */
    fflush(NULL);
    pid_t self = getpid();
    pid_t child = fork();
    if (child < 0) {
        pj_setmsg(status, status_size, "fork failed: %s", strerror(errno));
        close(fd2);
        return -31;
    }
    if (child == 0) {
        PJConn svc;
        svc.fd = fd2;
        svc.ssl = NULL;
        char cnote[128] = {0};
        if (svcSSL) {
            if (!pj_tls_start(&svc, ident, rootCert, cnote, sizeof(cnote))) _exit(41);
        }
        char pkt[512];
        /* turn off acks like gdb does: QStartNoAckMode -> OK */
        (void)pj_rsp_send(&svc, "QStartNoAckMode");
        for (int i = 0; i < 3; i++) {
            int n = pj_rsp_recv(&svc, pkt, sizeof(pkt));
            if (n < 0 || strcmp(pkt, "OK") == 0) break;
        }
        char cmd[64];
        snprintf(cmd, sizeof(cmd), "vAttach;%x", (unsigned)self);
        if (pj_rsp_send(&svc, cmd) != 0) _exit(42);
        for (int i = 0; i < 4; i++) {
            int n = pj_rsp_recv(&svc, pkt, sizeof(pkt));
            if (n < 0) break;
            if (n > 0 && (pkt[0] == 'T' || pkt[0] == 'S' || pkt[0] == 'W' || pkt[0] == 'X')) break;
        }
        (void)pj_rsp_send(&svc, "D");
        usleep(150 * 1000);
        _exit(0);
    }

    /* ---- 5. parent: wait for CS_DEBUGGED (we may be stopped by the attach in the meantime) ---- */
    int got = 0;
    int wstatus = 0;
    int childDone = 0;
    for (int i = 0; i < 100; i++) {
        if (pj_is_debugged()) { got = 1; break; }
        if (!childDone) {
            pid_t w = waitpid(child, &wstatus, WNOHANG);
            if (w == child) childDone = 1;
        }
        usleep(100 * 1000);
    }
    if (!childDone) {
        int st2 = 0;
        pid_t w = waitpid(child, &st2, WNOHANG);
        if (w == child) { childDone = 1; wstatus = st2; }
    }
    if (!childDone) {
        kill(child, SIGKILL);
        int st2 = 0;
        if (waitpid(child, &st2, 0) == child) { wstatus = st2; childDone = 1; }
    }
    close(fd2);
    PJ_LOG("debugserver attach: CS_DEBUGGED=%d childDone=%d childStatus=0x%x", got, childDone, (unsigned)wstatus);

    if (rootCert) CFRelease(rootCert);
    CFRelease(ident);
    CFRelease(pl);
    free(hostID);
    free(buid);
    free(certPem);
    free(keyPem);
    free(rootPem);

    if (got) {
        pj_setmsg(status, status_size, "OK: CS_DEBUGGED set via internal debugserver (pairing file)");
        return 0;
    }
    pj_setmsg(status, status_size, "debugserver attach done but CS_DEBUGGED is not set (childDone=%d status=0x%x)", childDone, (unsigned)wstatus);
    return -32;
}
