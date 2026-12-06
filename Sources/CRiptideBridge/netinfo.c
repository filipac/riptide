// Enumerates interface addresses, including the IPv6 flags (temporary, secured,
// deprecated...) that getifaddrs alone doesn't expose.
#include "riptide_bridge.h"

#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <TargetConditionals.h>
#if TARGET_OS_OSX
// IPv6 address flags (temporary, deprecated…) come from a macOS-only ioctl; iPadOS reports none.
#include <netinet6/in6_var.h>
#endif
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

static int mask_bits(const struct sockaddr *mask, int family) {
    if (!mask) return 0;
    const unsigned char *bytes = NULL;
    size_t len = 0;
    if (family == AF_INET6) {
        bytes = (const unsigned char *)&((const struct sockaddr_in6 *)mask)->sin6_addr;
        len = 16;
    } else {
        bytes = (const unsigned char *)&((const struct sockaddr_in *)mask)->sin_addr;
        len = 4;
    }
    int bits = 0;
    for (size_t i = 0; i < len; i++) {
        unsigned char b = bytes[i];
        while (b & 0x80) {
            bits++;
            b = (unsigned char)(b << 1);
        }
        if (bytes[i] != 0xff) break;
    }
    return bits;
}

void rt_enumerate_addresses(void *ctx, rt_if_cb cb) {
    if (!cb) return;
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return;
    int s6 = socket(AF_INET6, SOCK_DGRAM, 0);

    for (struct ifaddrs *ifa = list; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr) continue;
        int fam = ifa->ifa_addr->sa_family;
        if (fam != AF_INET && fam != AF_INET6) continue;

        char buf[INET6_ADDRSTRLEN] = {0};
        unsigned flags = 0;
        int prefix = 0;
        if (fam == AF_INET) {
            inet_ntop(AF_INET, &((struct sockaddr_in *)ifa->ifa_addr)->sin_addr, buf, sizeof buf);
            prefix = ifa->ifa_netmask ? mask_bits(ifa->ifa_netmask, AF_INET) : 32;
        } else {
            struct sockaddr_in6 sin6 = *(struct sockaddr_in6 *)ifa->ifa_addr;
            struct in6_addr display = sin6.sin6_addr;
            // KAME embeds the scope id in bytes 2-3 of link-local addresses; strip it for display.
            if (IN6_IS_ADDR_LINKLOCAL(&display) || IN6_IS_ADDR_MC_LINKLOCAL(&display)) {
                display.s6_addr[2] = 0;
                display.s6_addr[3] = 0;
            }
            inet_ntop(AF_INET6, &display, buf, sizeof buf);
            prefix = ifa->ifa_netmask ? mask_bits(ifa->ifa_netmask, AF_INET6) : 128;

#if TARGET_OS_OSX
            if (s6 >= 0) {
                struct in6_ifreq ifr;
                memset(&ifr, 0, sizeof ifr);
                strlcpy(ifr.ifr_name, ifa->ifa_name, sizeof ifr.ifr_name);
                ifr.ifr_ifru.ifru_addr = sin6;
                if (ioctl(s6, SIOCGIFAFLAG_IN6, &ifr) == 0) {
                    int f = ifr.ifr_ifru.ifru_flags6;
                    if (f & IN6_IFF_TEMPORARY) flags |= RT_ADDR_TEMPORARY;
                    if (f & IN6_IFF_DEPRECATED) flags |= RT_ADDR_DEPRECATED;
                    if (f & IN6_IFF_SECURED) flags |= RT_ADDR_SECURED;
                    if (f & IN6_IFF_AUTOCONF) flags |= RT_ADDR_AUTOCONF;
                    if (f & IN6_IFF_DYNAMIC) flags |= RT_ADDR_DYNAMIC;
                    if (f & IN6_IFF_TENTATIVE) flags |= RT_ADDR_TENTATIVE;
                    if (f & IN6_IFF_DUPLICATED) flags |= RT_ADDR_DUPLICATED;
                    if (f & IN6_IFF_DETACHED) flags |= RT_ADDR_DETACHED;
                    if (f & IN6_IFF_OPTIMISTIC) flags |= RT_ADDR_OPTIMISTIC;
                }
            }
#endif
        }

        rt_if_address a;
        memset(&a, 0, sizeof a);
        a.interface = ifa->ifa_name;
        a.family = fam == AF_INET ? 4 : 6;
        a.address = buf;
        a.prefix_length = prefix;
        a.flags = flags;
        a.interface_up = (ifa->ifa_flags & IFF_UP) != 0;
        a.interface_running = (ifa->ifa_flags & IFF_RUNNING) != 0;
        a.loopback = (ifa->ifa_flags & IFF_LOOPBACK) != 0;
        a.point_to_point = (ifa->ifa_flags & IFF_POINTOPOINT) != 0;
        cb(ctx, &a);
    }

    if (s6 >= 0) close(s6);
    freeifaddrs(list);
}
