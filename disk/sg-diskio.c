/*
 * sg-diskio: what a disk itself must answer, for the Windows system
 * (wine-sg's mountmgr), and nothing else.
 *
 * On Windows an elevated program opens \\.\PhysicalDriveN, reads its raw
 * sectors and asks it for its health (SMART: ATA IDENTIFY, SMART READ DATA,
 * an NVMe drive's SMART / health log) -- CrystalDiskInfo, disk imagers. The
 * Windows system's account (sgsystem: SYSTEM, which elevated programs run as)
 * cannot do these alone on Linux: the disk node is root:disk 0660, ATA
 * PASS-THROUGH needs CAP_SYS_RAWIO and an NVMe log page CAP_SYS_ADMIN.
 *
 * This program does exactly these, read-only, from a fixed list, and only
 * for the SYSTEM account: it has the file capabilities cap_dac_read_search,
 * cap_sys_rawio and cap_sys_admin (debian/sg-session.postinst) and refuses,
 * before anything else, anyone whose real uid is not sgsystem's. (The Windows
 * system's processes run with the sgwine group, which every Windows user is
 * in, so file permissions cannot single SYSTEM out.) Which Windows callers get as far as asking
 * wine-sg for it is the disk's security descriptor's business (SYSTEM and
 * Administrators; a standard user is refused at the open, as on Windows).
 *
 *   sg-diskio open NAME [rw]
 *       stdout must be a unix socket: sends the whole disk /dev/NAME opened
 *       read-only, or read-write (SCM_RIGHTS), for the raw sectors. wine-sg
 *       refuses writes to the sectors of a volume Linux has (Windows' guard
 *       for a mounted volume).
 *   sg-diskio unmount PART [force]
 *       FSCTL_LOCK_VOLUME / FSCTL_DISMOUNT_VOLUME: unmounts the partition (or
 *       whole-disk volume) PART -- only mounts under /media, /run/media and
 *       /mnt, never a system one, nor swap or a device under LVM/RAID/LUKS.
 *       "force" (a dismount) detaches it even if busy; else busy fails.
 *   sg-diskio remount PART
 *       after the lock or dismount: mounts PART again as "unmount" found it
 *       (kept in /run/sg-diskio), at the same places, never setuid or
 *       device nodes, file systems from a list.
 *   sg-diskio rescan NAME
 *       IOCTL_DISK_UPDATE_PROPERTIES: the kernel rereads the partition table.
 *   sg-diskio ata NAME REGS SIZE
 *       REGS: 14 hex digits -- features, count, lba low, lba mid, lba high,
 *       device, command. Writes the 8 result registers (error, count, lba
 *       low, lba mid, lba high, device, status, 0), then SIZE bytes of data.
 *       Commands: IDENTIFY (DEVICE, PACKET DEVICE), SMART READ DATA, READ
 *       THRESHOLDS, READ LOG, RETURN STATUS, ENABLE OPERATIONS, READ LOG
 *       EXT, CHECK POWER MODE.
 *   sg-diskio nvme-identify NAME CNS NSID       (4096 bytes)
 *   sg-diskio nvme-log NAME LID NSID SIZE       (SIZE bytes)
 *       Identify: namespace, controller, active namespaces. Logs: error
 *       information, SMART / health, firmware slot, commands supported,
 *       device self-test.
 *
 * NAME is a whole disk's kernel name (sda, vdb, nvme0n1, mmcblk0) -- never
 * a partition, never a path. Exit 0 done, 2 refused, 1 failed.
 *
 * Copyright (C) 2026 Stained Glass OS. AGPL-3.0-or-later.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <sys/mount.h>
#include <dirent.h>
#include <linux/fs.h>
#include <scsi/sg.h>
#include <linux/nvme_ioctl.h>

#define REFUSED 2
#define FAILED 1

static int refuse( const char *why )
{
    fprintf( stderr, "sg-diskio: refused: %s\n", why );
    return REFUSED;
}

/* a whole disk's kernel name: sd*, vd*, hd*, xvd* (letters), nvme<N>n<N>, mmcblk<N> */
static int is_disk_name( const char *name )
{
    const char *p = name;
    size_t len;

    if (!strncmp( name, "sd", 2 ) || !strncmp( name, "vd", 2 ) || !strncmp( name, "hd", 2 )) p = name + 2;
    else if (!strncmp( name, "xvd", 3 )) p = name + 3;
    else if (!strncmp( name, "nvme", 4 ))
    {
        p = name + 4;
        if (*p < '0' || *p > '9') return 0;
        while (*p >= '0' && *p <= '9') p++;
        if (*p++ != 'n' || *p < '0' || *p > '9') return 0;
        while (*p >= '0' && *p <= '9') p++;
        return !*p && strlen( name ) < 32;
    }
    else if (!strncmp( name, "mmcblk", 6 ))
    {
        p = name + 6;
        if (*p < '0' || *p > '9') return 0;
        while (*p >= '0' && *p <= '9') p++;
        return !*p && strlen( name ) < 32;
    }
    else return 0;
    len = strlen( p );
    if (!len || len > 3) return 0;
    while (*p >= 'a' && *p <= 'z') p++;
    return !*p;
}

/* the disk, read-only: a block device that is the whole disk sysfs names */
static int open_disk( const char *name, int write )
{
    char path[64], buf[32];
    unsigned int maj, min;
    struct stat st;
    int fd, sfd;
    ssize_t len;

    if (!is_disk_name( name )) return -REFUSED;
    snprintf( path, sizeof(path), "/sys/block/%s/dev", name );
    if ((sfd = open( path, O_RDONLY | O_CLOEXEC )) == -1) return -REFUSED;
    len = read( sfd, buf, sizeof(buf) - 1 );
    close( sfd );
    if (len <= 0) return -REFUSED;
    buf[len] = 0;
    if (sscanf( buf, "%u:%u", &maj, &min ) != 2) return -REFUSED;
    snprintf( path, sizeof(path), "/sys/block/%s/partition", name );
    if (!access( path, F_OK )) return -REFUSED;

    snprintf( path, sizeof(path), "/dev/%s", name );
    if ((fd = open( path, (write ? O_RDWR : O_RDONLY) | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW )) == -1) return -FAILED;
    if (fstat( fd, &st ) == -1 || !S_ISBLK( st.st_mode ) || major( st.st_rdev ) != maj || minor( st.st_rdev ) != min)
    {
        close( fd );
        return -REFUSED;
    }
    return fd;
}

static int write_all( const void *data, size_t size )
{
    const char *p = data;
    while (size)
    {
        ssize_t ret = write( 1, p, size );
        if (ret == -1 && errno == EINTR) continue;
        if (ret <= 0) return 0;
        p += ret;
        size -= ret;
    }
    return 1;
}

static int send_fd( int fd )
{
    char byte = 'k';
    union { struct cmsghdr hdr; char buf[CMSG_SPACE(sizeof(int))]; } ctl;
    struct iovec iov = { &byte, 1 };
    struct msghdr msg;
    struct cmsghdr *cmsg;

    memset( &msg, 0, sizeof(msg) );
    memset( &ctl, 0, sizeof(ctl) );
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = ctl.buf;
    msg.msg_controllen = sizeof(ctl.buf);
    cmsg = CMSG_FIRSTHDR( &msg );
    cmsg->cmsg_level = SOL_SOCKET;
    cmsg->cmsg_type = SCM_RIGHTS;
    cmsg->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy( CMSG_DATA( cmsg ), &fd, sizeof(int) );
    return sendmsg( 1, &msg, 0 ) == 1;
}

static int parse_hex( const char *str, unsigned char *out, int count )
{
    int i;
    if ((int)strlen( str ) != count * 2) return 0;
    for (i = 0; i < count; i++)
    {
        unsigned int v;
        char pair[3] = { str[2 * i], str[2 * i + 1], 0 };
        if (!strchr( "0123456789abcdefABCDEF", pair[0] ) || !strchr( "0123456789abcdefABCDEF", pair[1] )) return 0;
        sscanf( pair, "%x", &v );
        out[i] = v;
    }
    return 1;
}

static int parse_uint( const char *str, unsigned long max, unsigned long *out )
{
    char *end;
    unsigned long v;

    if (!*str || *str == '-') return 0;
    errno = 0;
    v = strtoul( str, &end, 10 );
    if (errno || *end || v > max) return 0;
    *out = v;
    return 1;
}

/* the ATA commands asked for, and how many bytes each brings back (-1: not one) */
static long ata_allowed( const unsigned char *r, int *ext )
{
    unsigned int count = r[1] ? r[1] : 1;

    *ext = 0;
    switch (r[6])
    {
    case 0xec:  /* IDENTIFY DEVICE */
    case 0xa1:  /* IDENTIFY PACKET DEVICE */
        return 512;
    case 0xe5:  /* CHECK POWER MODE */
        return 0;
    case 0x2f:  /* READ LOG EXT */
        if (count > 16) return -1;
        *ext = 1;
        return count * 512;
    case 0xb0:  /* SMART */
        switch (r[0])
        {
        case 0xd0: return 512;            /* READ DATA */
        case 0xd1: return 512;            /* READ ATTRIBUTE THRESHOLDS */
        case 0xd5: return count > 16 ? -1 : (long)count * 512;  /* READ LOG */
        case 0xda: return 0;              /* RETURN STATUS */
        case 0xd8: return 0;              /* ENABLE OPERATIONS */
        }
        return -1;
    }
    return -1;
}

static int do_ata( int fd, unsigned char *r, unsigned long size, int ext )
{
    unsigned char cdb[16], sense[64], out[8], *data = NULL;
    sg_io_hdr_t io;

    if (r[6] == 0xb0)  /* SMART's signature */
    {
        r[3] = 0x4f;
        r[4] = 0xc2;
    }
    if (size && !(data = calloc( 1, size ))) return FAILED;

    memset( cdb, 0, sizeof(cdb) );
    cdb[0] = 0x85;  /* ATA PASS-THROUGH (16) */
    cdb[1] = ((size ? 4 : 3) << 1) | ext;  /* PIO data-in, or non-data */
    cdb[2] = 0x20 | (size ? 0x0e : 0);    /* CK_COND; T_DIR in, BYT_BLOK, length in the count */
    cdb[4] = r[0];
    cdb[6] = r[1];
    cdb[8] = r[2];
    cdb[10] = r[3];
    cdb[12] = r[4];
    cdb[13] = r[5];
    cdb[14] = r[6];

    memset( &io, 0, sizeof(io) );
    memset( sense, 0, sizeof(sense) );
    io.interface_id = 'S';
    io.cmd_len = sizeof(cdb);
    io.cmdp = cdb;
    io.mx_sb_len = sizeof(sense);
    io.sbp = sense;
    io.dxfer_direction = size ? SG_DXFER_FROM_DEV : SG_DXFER_NONE;
    io.dxfer_len = size;
    io.dxferp = data;
    io.timeout = 20000;
    if (ioctl( fd, SG_IO, &io ) == -1)
    {
        fprintf( stderr, "sg-diskio: SG_IO: %s\n", strerror( errno ) );
        free( data );
        return FAILED;
    }
    if (io.host_status || (io.driver_status & 0x07))
    {
        fprintf( stderr, "sg-diskio: host %#x driver %#x\n", io.host_status, io.driver_status );
        free( data );
        return FAILED;
    }

    /* the registers the disk answered with: the ATA Status Return descriptor
     * (descriptor-format sense), or fixed-format sense's ATA fields */
    memset( out, 0, sizeof(out) );
    if (io.sb_len_wr >= 8 && (sense[0] & 0x7f) == 0x72)
    {
        int i = 8, end = 8 + sense[7], found = 0;
        if (end > io.sb_len_wr) end = io.sb_len_wr;
        while (i + 1 < end)
        {
            if (sense[i] == 0x09 && i + 13 < end)
            {
                out[0] = sense[i + 3];
                out[1] = sense[i + 5];
                out[2] = sense[i + 7];
                out[3] = sense[i + 9];
                out[4] = sense[i + 11];
                out[5] = sense[i + 12];
                out[6] = sense[i + 13];
                found = 1;
                break;
            }
            i += 2 + sense[i + 1];
        }
        /* no ATA registers: the device did not take ATA PASS-THROUGH (a USB
         * bridge without SAT answers ILLEGAL REQUEST) */
        if (!found)
        {
            fprintf( stderr, "sg-diskio: no ATA status (sense key %#x, %02x/%02x)\n", sense[1] & 0x0f, sense[2], sense[3] );
            free( data );
            return FAILED;
        }
    }
    else if (io.sb_len_wr >= 14 && (sense[0] & 0x7f) == 0x70 && (sense[2] & 0x0f) != 0x01 && (sense[2] & 0x0f) != 0x0b)
    {
        /* fixed-format sense that is no ATA PASS-THROUGH information */
        fprintf( stderr, "sg-diskio: no ATA status (sense key %#x, %02x/%02x)\n", sense[2] & 0x0f, sense[12], sense[13] );
        free( data );
        return FAILED;
    }
    else if (io.sb_len_wr >= 12 && (sense[0] & 0x7f) == 0x70)
    {
        out[0] = sense[3];
        out[6] = sense[4];
        out[5] = sense[5];
        out[1] = sense[6];
        out[2] = sense[9];
        out[3] = sense[10];
        out[4] = sense[11];
    }
    else if (io.status && io.status != 0x02)
    {
        fprintf( stderr, "sg-diskio: SCSI status %#x\n", io.status );
        free( data );
        return FAILED;
    }
    else out[6] = 0x50;  /* no sense: the command went through (DRDY, DSC) */

    if (out[6] & 0x01) memset( data, 0, size );  /* the disk said no: no data */
    if (!write_all( out, sizeof(out) ) || (size && !write_all( data, size )))
    {
        free( data );
        return FAILED;
    }
    free( data );
    return 0;
}

static int nvme_admin( int fd, unsigned char opcode, unsigned int nsid, unsigned int cdw10, unsigned int cdw11,
                       unsigned int size )
{
    struct nvme_admin_cmd cmd;
    unsigned char *data;
    int ret;

    if (!(data = calloc( 1, size ))) return FAILED;
    memset( &cmd, 0, sizeof(cmd) );
    cmd.opcode = opcode;
    cmd.nsid = nsid;
    cmd.addr = (unsigned long)data;
    cmd.data_len = size;
    cmd.cdw10 = cdw10;
    cmd.cdw11 = cdw11;
    cmd.timeout_ms = 20000;
    if ((ret = ioctl( fd, NVME_IOCTL_ADMIN_CMD, &cmd )))
    {
        if (ret < 0) fprintf( stderr, "sg-diskio: NVMe admin command: %s\n", strerror( errno ) );
        else fprintf( stderr, "sg-diskio: NVMe status %#x\n", ret );
        free( data );
        return FAILED;
    }
    ret = write_all( data, size ) ? 0 : FAILED;
    free( data );
    return ret;
}


/* a partition of a whole disk (sda1, nvme0n1p2, mmcblk0p1), or a whole disk */
static int is_volume_name( const char *name, char *disk, size_t size )
{
    char path[128], real[4096], *base;

    if (strlen( name ) >= 32 || strchr( name, '/' ) || name[0] == '.') return 0;
    if (is_disk_name( name ))
    {
        snprintf( disk, size, "%s", name );
        return 1;
    }
    snprintf( path, sizeof(path), "/sys/class/block/%s/partition", name );
    if (access( path, F_OK )) return 0;
    snprintf( path, sizeof(path), "/sys/class/block/%s", name );
    if (!realpath( path, real ) || !(base = strrchr( real, '/' ))) return 0;
    *base = 0;
    if (!(base = strrchr( real, '/' )) || !is_disk_name( base + 1 )) return 0;
    snprintf( disk, size, "%s", base + 1 );
    return 1;
}

/* a mount point as mountinfo escapes it (\040 for a space) */
static void unescape( char *s )
{
    char *d = s;
    while (*s)
    {
        if (s[0] == '\\' && s[1] >= '0' && s[1] <= '3' && s[2] >= '0' && s[2] <= '7' && s[3] >= '0' && s[3] <= '7')
        {
            *d++ = (s[1] - '0') * 64 + (s[2] - '0') * 8 + (s[3] - '0');
            s += 4;
        }
        else *d++ = *s++;
    }
    *d = 0;
}

static int is_removable_mount( const char *mp )
{
    return !strncmp( mp, "/media/", 7 ) || !strncmp( mp, "/run/media/", 11 ) || !strncmp( mp, "/mnt/", 5 );
}

static void record_mounts( const char *part, unsigned int maj, unsigned int min );

static int do_unmount( const char *part, int force )
{
    char path[128], buf[64], line[4096], want[32], *mps[64];
    unsigned int maj, min, n = 0, i;
    struct dirent *de;
    FILE *f;
    DIR *dir;
    int fd, ret = 0;
    ssize_t len;

    snprintf( path, sizeof(path), "/sys/class/block/%s/dev", part );
    if ((fd = open( path, O_RDONLY | O_CLOEXEC )) == -1) return refuse( "no such device" );
    len = read( fd, buf, sizeof(buf) - 1 );
    close( fd );
    if (len <= 0) return refuse( "no such device" );
    buf[len] = 0;
    if (sscanf( buf, "%u:%u", &maj, &min ) != 2) return refuse( "no such device" );
    snprintf( path, sizeof(path), "/sys/class/block/%s/holders", part );
    if ((dir = opendir( path )))
    {
        while ((de = readdir( dir ))) if (de->d_name[0] != '.') { closedir( dir ); return refuse( "under another device" ); }
        closedir( dir );
    }
    if ((f = fopen( "/proc/swaps", "r" )))
    {
        while (fgets( line, sizeof(line), f ))
        {
            struct stat st;
            char *sp = strchr( line, ' ' );
            if (line[0] != '/' || !sp) continue;
            *sp = 0;
            if (!stat( line, &st ) && S_ISBLK( st.st_mode ) && major( st.st_rdev ) == maj && minor( st.st_rdev ) == min)
            {
                fclose( f );
                return refuse( "swap" );
            }
        }
        fclose( f );
    }
    snprintf( want, sizeof(want), "%u:%u", maj, min );
    if (!(f = fopen( "/proc/self/mountinfo", "r" ))) return FAILED;
    while (fgets( line, sizeof(line), f ) && n < 64)
    {
        char *fields[6], *p = line;
        for (i = 0; i < 6 && p; i++)
        {
            fields[i] = p;
            if ((p = strchr( p, ' ' ))) *p++ = 0;
        }
        if (i < 6 || strcmp( fields[2], want )) continue;
        unescape( fields[4] );
        if (!is_removable_mount( fields[4] ))
        {
            fclose( f );
            for (i = 0; i < n; i++) free( mps[i] );
            return refuse( "a system mount" );
        }
        mps[n++] = strdup( fields[4] );
    }
    fclose( f );
    record_mounts( part, maj, min );
    /* the last mounted first */
    while (n--)
    {
        if (umount2( mps[n], force ? MNT_DETACH : 0 ) == -1)
        {
            fprintf( stderr, "sg-diskio: unmount %s: %s\n", mps[n], strerror( errno ) );
            ret = FAILED;
        }
        free( mps[n] );
    }
    return ret;
}


#define STATE_DIR "/run/sg-diskio"

/* how a volume was mounted, for "remount" once the lock or dismount is over:
 * mountpoint, file system, mount options, its own options (mountinfo's) */
static void record_mounts( const char *part, unsigned int maj, unsigned int min )
{
    char path[128], line[4096], want[32];
    FILE *f, *out = NULL;

    snprintf( want, sizeof(want), "%u:%u", maj, min );
    if (mkdir( STATE_DIR, 0700 ) == -1 && errno != EEXIST) return;
    snprintf( path, sizeof(path), STATE_DIR "/%s", part );
    if (!(f = fopen( "/proc/self/mountinfo", "r" ))) return;
    while (fgets( line, sizeof(line), f ))
    {
        char *fields[6], *p = line, *sep, *fstype, *super;
        int i;
        for (i = 0; i < 6 && p; i++)
        {
            fields[i] = p;
            if ((p = strchr( p, ' ' ))) *p++ = 0;
        }
        if (i < 6 || !p || strcmp( fields[2], want )) continue;
        if (!(sep = strstr( p, "- " ))) continue;
        fstype = sep + 2;
        if (!(p = strchr( fstype, ' ' ))) continue;
        *p++ = 0;
        if (!(p = strchr( p, ' ' ))) continue;  /* the source */
        super = p + 1;
        super[strcspn( super, "\n" )] = 0;
        if (!out && !(out = fopen( path, "w" ))) break;
        fprintf( out, "%s\t%s\t%s\t%s\n", fields[4], fstype, fields[5], super );
    }
    fclose( f );
    if (out) fclose( out );
}

static int fs_allowed( const char *fs )
{
    static const char *const list[] = { "ext2", "ext3", "ext4", "vfat", "msdos", "exfat", "ntfs3", "ntfs", "fuseblk",
                                         "btrfs", "xfs", "f2fs", "iso9660", "udf", "hfsplus", NULL };
    int i;
    for (i = 0; list[i]; i++) if (!strcmp( fs, list[i] )) return 1;
    return 0;
}

/* mounts again what "unmount" took away, as it was -- only at the places
 * "unmount" may unmount from, never with setuid programs or device nodes */
static int do_remount( const char *part )
{
    char path[128], dev[64], line[4096];
    unsigned long base = MS_NOSUID | MS_NODEV;
    FILE *f;
    int ret = 0;

    snprintf( path, sizeof(path), STATE_DIR "/%s", part );
    if (!(f = fopen( path, "r" ))) return 0;  /* nothing was unmounted */
    unlink( path );
    snprintf( dev, sizeof(dev), "/dev/%s", part );
    while (fgets( line, sizeof(line), f ))
    {
        char *mp = line, *fs, *opts, *super, *tok, *save, data[4096] = "";
        unsigned long flags = base;
        struct stat st;

        line[strcspn( line, "\n" )] = 0;
        if (!(fs = strchr( mp, '\t' ))) continue;
        *fs++ = 0;
        if (!(opts = strchr( fs, '\t' ))) continue;
        *opts++ = 0;
        if (!(super = strchr( opts, '\t' ))) continue;
        *super++ = 0;
        unescape( mp );
        if (!is_removable_mount( mp ) || strstr( mp, "/../" ) || !fs_allowed( fs ) ||
            stat( mp, &st ) == -1 || !S_ISDIR( st.st_mode ))
        {
            fprintf( stderr, "sg-diskio: not mounting %s at %s (%s)\n", part, mp, fs );
            ret = FAILED;
            continue;
        }
        for (tok = strtok_r( opts, ",", &save ); tok; tok = strtok_r( NULL, ",", &save ))
        {
            if (!strcmp( tok, "ro" )) flags |= MS_RDONLY;
            else if (!strcmp( tok, "noexec" )) flags |= MS_NOEXEC;
            else if (!strcmp( tok, "noatime" )) flags |= MS_NOATIME;
            else if (!strcmp( tok, "nodiratime" )) flags |= MS_NODIRATIME;
            else if (!strcmp( tok, "relatime" )) flags |= MS_RELATIME;
            else if (!strcmp( tok, "sync" )) flags |= MS_SYNCHRONOUS;
            else if (!strcmp( tok, "dirsync" )) flags |= MS_DIRSYNC;
        }
        for (tok = strtok_r( super, ",", &save ); tok; tok = strtok_r( NULL, ",", &save ))
        {
            if (!strcmp( tok, "rw" ) || !strcmp( tok, "ro" )) continue;
            if (strlen( data ) + strlen( tok ) + 2 >= sizeof(data)) break;
            if (data[0]) strcat( data, "," );
            strcat( data, tok );
        }
        if (mount( dev, mp, fs, flags, data[0] ? data : NULL ) == -1)
        {
            fprintf( stderr, "sg-diskio: mount %s at %s: %s\n", dev, mp, strerror( errno ) );
            ret = FAILED;
        }
    }
    fclose( f );
    return ret;
}

int main( int argc, char **argv )
{
#ifndef SG_DISKIO_USER
#define SG_DISKIO_USER "sgsystem"
#endif
    unsigned char regs[7];
    unsigned long a = 0, b = 0, size = 0;
    int fd, ext = 0;

    /* the SYSTEM account's, nobody else's */
#ifndef SG_MUTANT_DISKIO_ANYONE
    struct passwd *pw = getpwnam( SG_DISKIO_USER );
    if (!pw || getuid() != pw->pw_uid) return refuse( "only the SYSTEM account may ask" );
#endif
    if (argc < 3) return refuse( "usage: sg-diskio open|ata|nvme-identify|nvme-log|unmount|rescan NAME ..." );
    if (!strcmp( argv[1], "unmount" ) && (argc == 3 || (argc == 4 && !strcmp( argv[3], "force" ))))
    {
        char disk[32];
        if (!is_volume_name( argv[2], disk, sizeof(disk) )) return refuse( "not a partition of a disk" );
        return do_unmount( argv[2], argc == 4 );
    }
    if (!strcmp( argv[1], "remount" ) && argc == 3)
    {
        char disk[32];
        if (!is_volume_name( argv[2], disk, sizeof(disk) )) return refuse( "not a partition of a disk" );
        return do_remount( argv[2] );
    }
    if (!is_disk_name( argv[2] )) return refuse( "not a whole disk" );

    /* what is asked, before the disk is touched */
    if (!strcmp( argv[1], "open" ) && (argc == 3 || (argc == 4 && !strcmp( argv[3], "rw" ))))
    {
        struct stat st;
        if (fstat( 1, &st ) == -1 || !S_ISSOCK( st.st_mode )) return refuse( "stdout is not a socket" );
    }
    else if (!strcmp( argv[1], "ata" ) && argc == 5)
    {
        long want;
        if (!parse_hex( argv[3], regs, 7 ) || !parse_uint( argv[4], 65536, &size )) return refuse( "bad arguments" );
        if ((want = ata_allowed( regs, &ext )) < 0) return refuse( "not a command sg-diskio does" );
        if ((unsigned long)want != size) return refuse( "wrong size for the command" );
    }
    else if (!strcmp( argv[1], "nvme-identify" ) && argc == 5)
    {
        /* CNS 0 namespace (NSID), 1 controller, 2 active namespace list */
        if (!parse_uint( argv[3], 2, &a ) || !parse_uint( argv[4], 0xffffffffUL, &b )) return refuse( "bad arguments" );
    }
    else if (!strcmp( argv[1], "nvme-log" ) && argc == 6)
    {
        if (!parse_uint( argv[3], 0xff, &a ) || !parse_uint( argv[4], 0xffffffffUL, &b ) ||
            !parse_uint( argv[5], 4096, &size ) || !size || (size & 3))
            return refuse( "bad arguments" );
        switch (a)
        {
        case 0x01: case 0x02: case 0x03: case 0x05: case 0x06: break;
        default: return refuse( "not a log sg-diskio reads" );
        }
    }
    else if (!strcmp( argv[1], "rescan" ) && argc == 3) ;
    else return refuse( "not a command sg-diskio does" );

    if ((fd = open_disk( argv[2], !strcmp( argv[1], "open" ) && argc == 4 )) < 0)
    {
        if (fd == -REFUSED) return refuse( "not a whole disk" );
        fprintf( stderr, "sg-diskio: %s: %s\n", argv[2], strerror( errno ) );
        return FAILED;
    }
    if (!strcmp( argv[1], "open" ))
    {
        /* the descriptor goes on without O_NONBLOCK */
        fcntl( fd, F_SETFL, fcntl( fd, F_GETFL ) & ~O_NONBLOCK );
        return send_fd( fd ) ? 0 : FAILED;
    }
    if (!strcmp( argv[1], "rescan" ))
    {
        /* a partition in use keeps the kernel from rereading the table; Windows'
         * IOCTL_DISK_UPDATE_PROPERTIES does not fail for a mounted volume */
        if (ioctl( fd, BLKRRPART ) == -1)
        {
            if (errno == EBUSY)
            {
                fprintf( stderr, "sg-diskio: rescan %s: a partition is in use, the table is reread when none is\n", argv[2] );
                return 0;
            }
            fprintf( stderr, "sg-diskio: rescan %s: %s\n", argv[2], strerror( errno ) );
            return FAILED;
        }
        return 0;
    }
    if (!strcmp( argv[1], "ata" )) return do_ata( fd, regs, size, ext );
    if (!strcmp( argv[1], "nvme-identify" ))
        return nvme_admin( fd, 0x06, a == 1 ? 0 : (unsigned int)b, (unsigned int)a, 0, 4096 );
    {
        unsigned int numd = size / 4 - 1;
        return nvme_admin( fd, 0x02, (unsigned int)b, (unsigned int)a | ((numd & 0xffff) << 16), numd >> 16, size );
    }
}
