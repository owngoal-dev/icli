#import "IcliPrivate.h"
#import "IcliJSON.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <netinet/in.h>
#include <netinet/ip.h>
#include <netinet/ip6.h>
#include <poll.h>
#include <sys/ioccom.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

// iOS SDK ships no <net/bpf.h>; guard avoids colliding with macOS/Catalyst SDK headers.
#if __has_include(<net/bpf.h>)
#include <net/bpf.h>
#else
struct bpf_hdr { struct { int32_t tv_sec, tv_usec; } bh_tstamp; uint32_t bh_caplen, bh_datalen; unsigned short bh_hdrlen; };
#define BPF_WORDALIGN(x) (((x) + 3) & ~3)
#define BIOCGBLEN _IOR('B', 102, unsigned)
#define BIOCGDLT _IOR('B', 106, unsigned)
#define BIOCSETIF _IOW('B', 108, struct ifreq)
#define BIOCIMMEDIATE _IOW('B', 112, unsigned)
enum { DLT_NULL = 0, DLT_EN10MB = 1, DLT_RAW = 12 };
#endif

typedef struct { int protocol, port[3]; char host[3][64]; } CaptureFilter; // 0 either, 1 src, 2 dst
typedef struct { int family, protocol, srcPort, dstPort; char src[64], dst[64]; } PacketSummary;

static bool parseFilter(const char *text, CaptureFilter *f) {
    memset(f, 0, sizeof(*f));
    f->protocol = f->port[0] = f->port[1] = f->port[2] = -1;
    if (!text || !*text) return true;
    NSString *src = icli_str(text);
    if (!src) return false;
    NSArray *tokens = [[src componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet]
        filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
    int dir = 0;
    for (NSUInteger i = 0; i < tokens.count; i++) {
        NSString *t = [tokens[i] lowercaseString];
        if ([t isEqual:@"and"]) { dir = 0; continue; }
        if ([t isEqual:@"tcp"]) { f->protocol = IPPROTO_TCP; continue; }
        if ([t isEqual:@"udp"]) { f->protocol = IPPROTO_UDP; continue; }
        if ([t isEqual:@"icmp"]) { f->protocol = IPPROTO_ICMP; continue; }
        if ([t isEqual:@"src"] || [t isEqual:@"dst"]) { dir = [t isEqual:@"src"] ? 1 : 2; continue; }
        if (i + 1 >= tokens.count) return false;
        NSString *v = tokens[++i];
        if ([t isEqual:@"port"]) {
            int p = v.intValue;
            if (p <= 0 || p > 65535) return false;
            f->port[dir] = p;
        } else if ([t isEqual:@"host"] && v.length < 64) { strlcpy(f->host[dir], v.UTF8String, 64); }
        else return false;
        dir = 0;
    }
    return true;
}

static void parsePacket(const unsigned char *b, size_t len, unsigned dlt, PacketSummary *s) {
    memset(s, 0, sizeof(*s));
    size_t off = 0, transport = 0;
    if (dlt == DLT_NULL && len >= 4) {
        uint32_t fam; memcpy(&fam, b, 4);
        s->family = fam == AF_INET ? AF_INET : fam == AF_INET6 ? AF_INET6 : 0; off = 4;
    } else if (dlt == DLT_EN10MB && len >= 14) {
        uint16_t type = (uint16_t)((b[12] << 8) | b[13]);
        s->family = type == 0x0800 ? AF_INET : type == 0x86dd ? AF_INET6 : 0; off = 14;
    } else if (dlt == DLT_RAW) {
        s->family = len > 0 && (b[0] >> 4) == 6 ? AF_INET6 : AF_INET;
    }
    if (!s->family) return;
    bool v4 = s->family == AF_INET;
    size_t hdrLen = v4 ? sizeof(struct ip) : sizeof(struct ip6_hdr);
    if (len < off + hdrLen) { s->family = 0; return; }
    const struct ip *h4 = (const struct ip *)(b + off);
    const struct ip6_hdr *h6 = (const struct ip6_hdr *)(b + off);
    inet_ntop(s->family, v4 ? (const void *)&h4->ip_src : &h6->ip6_src, s->src, sizeof(s->src));
    inet_ntop(s->family, v4 ? (const void *)&h4->ip_dst : &h6->ip6_dst, s->dst, sizeof(s->dst));
    s->protocol = v4 ? h4->ip_p : h6->ip6_nxt;
    transport = off + (v4 ? (size_t)h4->ip_hl * 4 : sizeof(struct ip6_hdr));
    if ((s->protocol == IPPROTO_TCP || s->protocol == IPPROTO_UDP) && len >= transport + 4) {
        s->srcPort = (b[transport] << 8) | b[transport + 1]; s->dstPort = (b[transport + 2] << 8) | b[transport + 3];
    }
}

static bool matchesFilter(const PacketSummary *s, const CaptureFilter *f) {
    bool any = f->protocol < 0;
    for (int i = 0; i < 3; i++) any = any && f->port[i] < 0 && !f->host[i][0];
    if (any) return true;
    if (!s->family || (f->protocol >= 0 && s->protocol != f->protocol)) return false;
    if (f->port[0] >= 0 && s->srcPort != f->port[0] && s->dstPort != f->port[0]) return false;
    if ((f->port[1] >= 0 && s->srcPort != f->port[1]) || (f->port[2] >= 0 && s->dstPort != f->port[2])) return false;
    if (f->host[0][0] && strcmp(s->src, f->host[0]) && strcmp(s->dst, f->host[0])) return false;
    return (!f->host[1][0] || !strcmp(s->src, f->host[1])) && (!f->host[2][0] || !strcmp(s->dst, f->host[2]));
}

static NSDictionary *summaryDictionary(const PacketSummary *s, uint32_t len) {
    if (!s->family) return @{@"protocol": @"other", @"bytes": @(len)};
    NSString *proto = s->protocol == IPPROTO_TCP ? @"tcp" : s->protocol == IPPROTO_UDP ? @"udp"
        : s->protocol == IPPROTO_ICMP ? @"icmp" : s->protocol == IPPROTO_ICMPV6 ? @"icmpv6"
        : [NSString stringWithFormat:@"ip-%d", s->protocol];
    return @{@"protocol": proto, @"src": @(s->src), @"dst": @(s->dst), @"src_port": @(s->srcPort), @"dst_port": @(s->dstPort), @"bytes": @(len)};
}

char *icli_capture_packets_json(const char *interface, const char *filter_text, double seconds, const char *output_path) {
    CaptureFilter filter;
    if (!parseFilter(filter_text, &filter))
        return icli_err_json(@"unsupported filter; use [tcp|udp|icmp] [src|dst] port N [src|dst] host A joined by and");
    int fd = -1;
    for (int i = 0; i < 256 && fd < 0; i++) {
        char dev[32]; snprintf(dev, sizeof(dev), "/dev/bpf%d", i);
        if ((fd = open(dev, O_RDWR)) < 0 && errno != EBUSY) break;
    }
    if (fd < 0) return icli_err_json([NSString stringWithFormat:@"no BPF device available: %s (root required)", strerror(errno)]);
    struct ifreq req = {0}; strlcpy(req.ifr_name, interface, sizeof(req.ifr_name));
    unsigned imm = 1, bufLen = 0, dlt = 0;
    if (ioctl(fd, BIOCSETIF, &req) < 0 || ioctl(fd, BIOCIMMEDIATE, &imm) < 0
        || ioctl(fd, BIOCGBLEN, &bufLen) < 0 || ioctl(fd, BIOCGDLT, &dlt) < 0) {
        int err = errno; close(fd);
        return icli_err_json([NSString stringWithFormat:@"BPF setup failed for %s: %s", interface, strerror(err)]);
    }
    FILE *out = fopen(output_path, "wb");
    if (!out) { int err = errno; close(fd); return icli_err_json([NSString stringWithFormat:@"cannot write %s: %s", output_path, strerror(err)]); }
    uint32_t header[6] = {0xa1b2c3d4, 0x00040002, 0, 0, 65535, dlt};
    fwrite(header, sizeof(header), 1, out);
    unsigned char *buf = malloc(bufLen);
    NSMutableArray *packets = [NSMutableArray array];
    uint64_t count = 0, bytes = 0;
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + seconds;
    while (NSProcessInfo.processInfo.systemUptime < deadline) {
        struct pollfd p = {fd, POLLIN, 0};
        if (poll(&p, 1, 200) <= 0) continue;
        ssize_t got = read(fd, buf, bufLen);
        if (got <= 0) { if (got < 0 && errno != EINTR && errno != EAGAIN) break; continue; }
        for (size_t off = 0; off + sizeof(struct bpf_hdr) <= (size_t)got;) {
            const struct bpf_hdr *rec = (const struct bpf_hdr *)(buf + off);
            if (off + rec->bh_hdrlen + rec->bh_caplen > (size_t)got) break;
            const unsigned char *pkt = buf + off + rec->bh_hdrlen;
            PacketSummary s; parsePacket(pkt, rec->bh_caplen, dlt, &s);
            if (matchesFilter(&s, &filter)) {
                uint32_t rh[4] = {(uint32_t)rec->bh_tstamp.tv_sec, (uint32_t)rec->bh_tstamp.tv_usec, rec->bh_caplen, rec->bh_datalen};
                fwrite(rh, sizeof(rh), 1, out); fwrite(pkt, rec->bh_caplen, 1, out);
                count++; bytes += rec->bh_caplen;
                if (packets.count < 50) [packets addObject:summaryDictionary(&s, rec->bh_datalen)];
            }
            off += BPF_WORDALIGN(rec->bh_hdrlen + rec->bh_caplen);
        }
    }
    free(buf); close(fd);
    if (fclose(out) != 0) return icli_err_json(@"capture file could not be written");
    NSString *linkType = dlt == DLT_NULL ? @"null" : dlt == DLT_EN10MB ? @"ethernet"
        : dlt == DLT_RAW ? @"raw" : [NSString stringWithFormat:@"dlt-%u", dlt];
    return icli_json(@{@"path": @(output_path), @"interface": @(interface), @"link_type": linkType,
        @"filter": icli_str(filter_text) ?: @"", @"packets": @(count), @"bytes": @(bytes), @"summary": packets});
}
