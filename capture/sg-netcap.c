/*
 * sg-netcap: packet capture for the Windows system's account, and nobody else.
 *
 * On Windows, Npcap installed in its "Restrict Npcap driver's access to
 * Administrators only" mode lets only elevated programs capture: Wireshark run
 * as an administrator captures, run as a standard user it is refused. David
 * 2026-12-14 (ledger i1517): "match Npcap's admin only". Elevated programs run
 * as the SYSTEM account (sgsystem), which cannot capture on Linux alone: an
 * AF_PACKET socket takes CAP_NET_RAW.
 *
 * This program does that one thing, and only for SYSTEM: it has the file
 * capability cap_net_raw (debian/sg-session.postinst) and refuses, before
 * anything else, anyone whose real uid is not sgsystem's. No user, and neither
 * wine nor wineserver, gets the capability; wine-sg's wpcap (8464) starts this
 * for an elevated program's capture and reads what it writes.
 *
 *   sg-netcap capture IFACE SNAPLEN PROMISC
 *       stdout must be a socket or a pipe: writes a pcap stream -- the file
 *       header (link type Ethernet, or raw IP for an interface without a
 *       link layer), then every packet the interface sees, each cut to
 *       SNAPLEN bytes -- until the reader goes away. PROMISC 1 puts the
 *       interface in promiscuous mode for as long as the capture lasts
 *       (PACKET_MR_PROMISC: the kernel undoes it when the socket closes).
 *   sg-netcap list
 *       the interfaces one may capture on, a name a line.
 *
 * IFACE is an interface's kernel name as /sys/class/net lists it -- never a
 * path, never "any". Exit 0 done, 2 refused, 1 failed.
 *
 * Copyright (C) 2026 Stained Glass OS. AGPL-3.0-or-later.
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <net/if.h>
#include <net/if_arp.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <linux/if_ether.h>
#include <linux/if_packet.h>

#define REFUSED 2
#define FAILED 1

#ifndef SG_NETCAP_USER
#define SG_NETCAP_USER "sgsystem"
#endif

static int refuse( const char *why )
{
    fprintf( stderr, "sg-netcap: refused: %s\n", why );
    return REFUSED;
}

static int fail( const char *what )
{
    fprintf( stderr, "sg-netcap: %s: %s\n", what, strerror( errno ) );
    return FAILED;
}

/* an interface's kernel name: letters, digits, '.', '-', '_' (no '/', no "..") and listed in sysfs */
static int is_iface( const char *name )
{
    char path[64];
    struct stat st;
    size_t i, len = strlen( name );

    if (!len || len >= IFNAMSIZ || name[0] == '.' || !strcmp( name, "any" )) return 0;
    for (i = 0; i < len; i++)
    {
        char c = name[i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
              c == '.' || c == '-' || c == '_' || c == '@')) return 0;
    }
    snprintf( path, sizeof(path), "/sys/class/net/%s", name );
    return !stat( path, &st );
}

/* the pcap link type for an interface: Ethernet (and the loopback, which has an Ethernet header),
 * or raw IP for one without a link layer (tun, WireGuard); 0 for anything else */
static unsigned int link_type( const char *name )
{
    char path[80], buf[16];
    FILE *f;
    int type = -1;

    snprintf( path, sizeof(path), "/sys/class/net/%s/type", name );
    if (!(f = fopen( path, "r" ))) return 0;
    if (fgets( buf, sizeof(buf), f )) type = atoi( buf );
    fclose( f );
    if (type == ARPHRD_ETHER || type == ARPHRD_LOOPBACK) return 1;      /* LINKTYPE_ETHERNET */
    if (type == ARPHRD_NONE) return 101;                                   /* LINKTYPE_RAW */
    return 0;
}

static int write_all( int fd, const void *buf, size_t len )
{
    const char *p = buf;
    while (len)
    {
        ssize_t n = write( fd, p, len );
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        p += n;
        len -= n;
    }
    return 0;
}

static int out_is_stream(void)
{
    struct stat st;
    return !fstat( 1, &st ) && (S_ISSOCK( st.st_mode ) || S_ISFIFO( st.st_mode ));
}

static int capture( const char *iface, const char *snaplen_arg, const char *promisc_arg )
{
    struct { uint32_t magic; uint16_t major, minor; int32_t zone; uint32_t sigfigs, snaplen, linktype; } fh;
    struct { uint32_t sec, usec, caplen, len; } rh;
    struct sockaddr_ll sll;
    struct packet_mreq mr;
    unsigned char *buf;
    unsigned int link, snaplen;
    char *end;
    int fd, on = 1;

    if (!is_iface( iface )) return refuse( "not an interface" );
    snaplen = strtoul( snaplen_arg, &end, 10 );
    if (*end || !snaplen_arg[0] || snaplen < 1 || snaplen > 262144) return refuse( "bad arguments" );
    if (strcmp( promisc_arg, "0" ) && strcmp( promisc_arg, "1" )) return refuse( "bad arguments" );
    if (!(link = link_type( iface ))) return refuse( "not an interface one may capture on" );
    if (!out_is_stream()) return refuse( "stdout is not a socket or a pipe" );

    signal( SIGPIPE, SIG_IGN );
    if ((fd = socket( AF_PACKET, link == 1 ? SOCK_RAW : SOCK_DGRAM, htons( ETH_P_ALL ) )) == -1) return fail( "socket" );
    memset( &sll, 0, sizeof(sll) );
    sll.sll_family = AF_PACKET;
    sll.sll_protocol = htons( ETH_P_ALL );
    if (!(sll.sll_ifindex = if_nametoindex( iface ))) return refuse( "not an interface" );
    if (bind( fd, (struct sockaddr *)&sll, sizeof(sll) ) == -1) return fail( "bind" );
    if (!strcmp( promisc_arg, "1" ))
    {
        memset( &mr, 0, sizeof(mr) );
        mr.mr_ifindex = sll.sll_ifindex;
        mr.mr_type = PACKET_MR_PROMISC;
        if (setsockopt( fd, SOL_PACKET, PACKET_ADD_MEMBERSHIP, &mr, sizeof(mr) ) == -1) return fail( "promiscuous mode" );
    }
    setsockopt( fd, SOL_SOCKET, SO_TIMESTAMP, &on, sizeof(on) );

    fh.magic = 0xa1b2c3d4; fh.major = 2; fh.minor = 4; fh.zone = 0; fh.sigfigs = 0;
    fh.snaplen = snaplen; fh.linktype = link;
    if (write_all( 1, &fh, sizeof(fh) )) return 0;     /* the reader went away */
    if (!(buf = malloc( 65536 ))) return fail( "memory" );

    for (;;)
    {
        union { struct cmsghdr hdr; char space[CMSG_SPACE(sizeof(struct timeval))]; } ctl;
        struct iovec iov = { buf, 65536 };
        struct msghdr msg = { 0 };
        struct cmsghdr *cmsg;
        struct pollfd pf[2] = { { fd, POLLIN, 0 }, { 1, 0, 0 } };
        struct timeval tv = { 0 };
        ssize_t n;

        /* the reader closing its end ends the capture even with no traffic (POLLERR/POLLHUP on stdout) */
        if (poll( pf, 2, 1000 ) < 0 && errno != EINTR) return fail( "poll" );
        if (pf[1].revents & (POLLERR | POLLHUP)) return 0;
        if (!(pf[0].revents & POLLIN)) continue;
        msg.msg_iov = &iov; msg.msg_iovlen = 1;
        msg.msg_control = &ctl; msg.msg_controllen = sizeof(ctl);
        if ((n = recvmsg( fd, &msg, MSG_TRUNC )) < 0)
        {
            if (errno == EINTR || errno == EAGAIN) continue;
            return fail( "recvmsg" );
        }
        for (cmsg = CMSG_FIRSTHDR( &msg ); cmsg; cmsg = CMSG_NXTHDR( &msg, cmsg ))
            if (cmsg->cmsg_level == SOL_SOCKET && cmsg->cmsg_type == SO_TIMESTAMP)
                memcpy( &tv, CMSG_DATA( cmsg ), sizeof(tv) );
        if (!tv.tv_sec)
        {
            struct timespec ts;
            clock_gettime( CLOCK_REALTIME, &ts );
            tv.tv_sec = ts.tv_sec; tv.tv_usec = ts.tv_nsec / 1000;
        }
        rh.sec = tv.tv_sec; rh.usec = tv.tv_usec;
        rh.len = n;
        rh.caplen = n < (ssize_t)snaplen ? n : snaplen;
        if (rh.caplen > 65536) rh.caplen = 65536;
        if (write_all( 1, &rh, sizeof(rh) ) || write_all( 1, buf, rh.caplen )) return 0;   /* the reader went away */
    }
}

static int list(void)
{
    DIR *d = opendir( "/sys/class/net" );
    struct dirent *e;
    if (!d) return fail( "/sys/class/net" );
    while ((e = readdir( d )))
        if (e->d_name[0] != '.' && is_iface( e->d_name ) && link_type( e->d_name )) printf( "%s\n", e->d_name );
    closedir( d );
    return 0;
}

int main( int argc, char **argv )
{
    struct passwd *pw = getpwnam( SG_NETCAP_USER );

    /* anyone but the SYSTEM account: refused before anything else */
#ifndef SG_MUTANT_NETCAP_ANYONE
    if (!pw || getuid() != pw->pw_uid) return refuse( "only the SYSTEM account may capture (elevated programs)" );
#else
    (void)pw;
#endif
    if (argc == 5 && !strcmp( argv[1], "capture" )) return capture( argv[2], argv[3], argv[4] );
    if (argc == 2 && !strcmp( argv[1], "list" )) return list();
    return refuse( "not a command" );
}
