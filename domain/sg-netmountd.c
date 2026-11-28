/* sg-netmountd -- network drives and UNC paths for Windows programs.
 *
 * Stained Glass OS (D1 follow-on: domain drive maps and logon scripts).
 * Windows reaches \\server\share\... directly and maps drive letters to
 * shares per logon session. Here a share is a kernel CIFS mount under
 *
 *     /run/stained-glass-net/unc/<server>/<share>
 *
 * mounted "multiuser" with Kerberos: every user who touches it is a separate
 * SMB session on their *own* ticket (cifs.upcall finds it by uid), so the
 * file server decides what each user may do -- the mount grants nothing.
 * A user's drive letters are symlinks in
 *
 *     /run/stained-glass-net/drives/<uid>/<letter>:
 *
 * which wine-sg's ntdll consults before the prefix's dosdevices (patch 0056),
 * so H: is alice's home share and nobody else's.
 *
 * Mounting needs root, so this runs as root, one instance per connection
 * (sg-netmountd.socket, Accept=yes), and acts only for the peer's uid
 * (SO_PEERCRED). The first mount of a share is made with the requester's
 * ticket (cruid); without a ticket the mount fails and nothing is created.
 * Requests are one line each:
 *
 *     MOUNT <server> <share>                   -> OK <path> | ERR <errno> <why>
 *     MAP <letter> <server> <share> [<dir>...] -> OK <path> | ERR ...
 *     UNMAP <letter>                           -> OK | ERR ...
 *     LOGON <server> <share> <user> <password> -> OK <path> | ERR ...
 *     LOGOFF <server> <share>                  -> OK | ERR ...
 *     CRED <server> <user> <password>          -> OK | ERR ...
 *     UNCRED <server>                          -> OK | ERR ...
 *     FORGET                                   -> OK
 *
 * LOGON is Windows' "Enter network credentials" (net use /user:, a share
 * that refuses a guest): the share is mounted with that name and password
 * for the requester alone, under
 *
 *     /run/stained-glass-net/users/<uid>/unc/<server>/<share>
 *
 * in a directory only they can enter, the files theirs (uid=, 0600/0700).
 * ntdll looks there first, and MOUNT and MAP use it when it is there. The
 * password reaches mount.cifs in a credentials file readable by root alone,
 * removed at once -- never on a command line. The password is the rest of
 * the line after the fourth tab.
 *
 * CRED hands over a name and password Credential Manager keeps for a server
 * (advapi32's CredWrite, and every saved one at sign-in), as Windows' LSA has
 * the logon session's credentials: a program that opens \\server\share
 * directly, with no drive mapped, is connected with them when the server
 * refuses a guest -- not only File Explorer, net use and mapped drives. They
 * are kept in root's kernel keyring (memory only, readable by root alone),
 * one key per user and server; UNCRED forgets one (CredDelete), FORGET all of
 * the user's (sign-out).
 *
 * Root may also run it directly for a user (the PAM session helper does):
 *     sg-netmountd --uid UID MAP H dc1 home alice
 *
 * Copyright (C) 2026 Stained Glass OS contributors
 * SPDX-License-Identifier: AGPL-3.0-or-later
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <arpa/nameser.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <pwd.h>
#include <resolv.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#define NET_ROOT   "/run/stained-glass-net"
#define UNC_ROOT   NET_ROOT "/unc"
#define DRIVE_ROOT NET_ROOT "/drives"
#define USER_ROOT  NET_ROOT "/users"
#define ROLE_FILE  "/etc/stained-glass/role"

static FILE *out;

static void reply(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vfprintf(out, fmt, ap);
    va_end(ap);
    fputc('\n', out);
    fflush(out);
}

/* A server: a DNS name, a NetBIOS name or an IPv4 address. */
static int valid_server(const char *s)
{
    size_t n = strlen(s), i;
    if (!n || n > 253 || s[0] == '.' || s[0] == '-') return 0;
    for (i = 0; i < n; i++)
        if (!isalnum((unsigned char)s[i]) && s[i] != '.' && s[i] != '-') return 0;
    return strstr(s, "..") == NULL;
}

/* A share or directory name: what Windows allows in one, and never . or .. */
static int valid_component(const char *s)
{
    size_t n = strlen(s), i;
    if (!n || n > 80 || !strcmp(s, ".") || !strcmp(s, "..")) return 0;
    for (i = 0; i < n; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c < 32 || c == 127 || strchr("\\/:*?\"<>|[]+=;,", c)) return 0;
    }
    return 1;
}

static void lower(char *s) { for (; *s; s++) *s = (char)tolower((unsigned char)*s); }

/* The domain this machine belongs to, from sg-domain-join's role file. */
static void read_role(char *realm, size_t rlen, char *domain, size_t dlen)
{
    char line[256];
    FILE *f = fopen(ROLE_FILE, "r");
    realm[0] = domain[0] = 0;
    if (!f) return;
    while (fgets(line, sizeof(line), f)) {
        line[strcspn(line, "\n")] = 0;
        if (!strncmp(line, "realm=", 6)) snprintf(realm, rlen, "%s", line + 6);
        else if (!strncmp(line, "domain=", 7)) snprintf(domain, dlen, "%s", line + 7);
    }
    fclose(f);
    lower(realm);
    lower(domain);
}

/* \\DOMAIN\share (NETLOGON, SYSVOL, domain DFS) means a domain controller:
 * ask DNS for one, as Windows' DFS client does. */
static int find_dc(const char *dnsdomain, char *host, size_t len)
{
    unsigned char answer[4096];
    char name[300];
    ns_msg msg;
    ns_rr rr;
    int n, i;

    snprintf(name, sizeof(name), "_ldap._tcp.dc._msdcs.%s", dnsdomain);
    if ((n = res_search(name, ns_c_in, ns_t_srv, answer, sizeof(answer))) < 0) return 0;
    if (ns_initparse(answer, n, &msg) < 0) return 0;
    for (i = 0; i < ns_msg_count(msg, ns_s_an); i++) {
        if (ns_parserr(&msg, ns_s_an, i, &rr) < 0 || ns_rr_type(rr) != ns_t_srv) continue;
        if (ns_rr_rdlen(rr) < 7) continue;
        if (dn_expand(ns_msg_base(msg), ns_msg_end(msg), ns_rr_rdata(rr) + 6, host, (int)len) < 0) continue;
        return 1;
    }
    return 0;
}

/* The host to mount from: a domain name becomes a domain controller, and a
 * short name gets the domain's DNS suffix so Kerberos finds cifs/<fqdn>. */
static int resolve(const char *server, char *host, size_t hlen, char *ip, size_t iplen)
{
    char realm[256], domain[64];
    struct addrinfo hints = { .ai_family = AF_INET, .ai_socktype = SOCK_STREAM, .ai_flags = AI_CANONNAME }, *ai;

    read_role(realm, sizeof(realm), domain, sizeof(domain));
    if (realm[0] && (!strcmp(server, realm) || (domain[0] && !strcmp(server, domain)))) {
        if (!find_dc(realm, host, hlen)) return 0;
    } else if (!strchr(server, '.') && realm[0] && !inet_aton(server, &(struct in_addr){0})) {
        snprintf(host, hlen, "%s.%s", server, realm);
        if (getaddrinfo(host, NULL, &hints, &ai)) snprintf(host, hlen, "%s", server);
        else freeaddrinfo(ai);
    } else snprintf(host, hlen, "%s", server);

    if (getaddrinfo(host, NULL, &hints, &ai)) return 0;
    inet_ntop(AF_INET, &((struct sockaddr_in *)ai->ai_addr)->sin_addr, ip, (socklen_t)iplen);
    freeaddrinfo(ai);
    lower(host);
    return 1;
}

/* Whether a file server answers at ip (SMB, TCP 445) within a few seconds.
 * A server that is not there -- a mistyped name, a PC switched off, nothing
 * listening -- made every mount fail, and every failure was "access denied":
 * NET USE said "System error 5 has occurred. Access denied." and, with a
 * password, "The user name or password is incorrect." Windows says "The
 * network path was not found." (53): EHOSTUNREACH, as for a name that does
 * not resolve. SG_NETMOUNTD_SMB_PORT moves the port for the gate. */
static int __attribute__((unused)) smb_reachable(const char *ip)
{
    struct sockaddr_in sa = { .sin_family = AF_INET };
    struct pollfd pfd;
    const char *port = getenv("SG_NETMOUNTD_SMB_PORT");
    int fd, ok = 0, err = 0;
    socklen_t len = sizeof(err);

    sa.sin_port = htons(port && atoi(port) > 0 ? (unsigned short)atoi(port) : 445);
    if (inet_pton(AF_INET, ip, &sa.sin_addr) != 1) return 1;   /* not ours to judge */
    if ((fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0)) < 0) return 1;
    if (!connect(fd, (struct sockaddr *)&sa, sizeof(sa))) ok = 1;
    else if (errno == EINPROGRESS) {
        pfd.fd = fd; pfd.events = POLLOUT;
        if (poll(&pfd, 1, 5000) == 1 && !getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) && !err) ok = 1;
    }
    close(fd);
    return ok;
}

static int is_mounted(const char *path)
{
    char line[4096], mp[4096];
    int found = 0;
    FILE *f = fopen("/proc/self/mountinfo", "r");
    if (!f) return 0;
    while (!found && fgets(line, sizeof(line), f)) {
        /* field 5 is the mount point, with spaces as \040 */
        char *p = line, *q;
        int field;
        for (field = 1; field < 5 && p; field++) { p = strchr(p, ' '); if (p) p++; }
        if (!p) continue;
        for (q = mp; *p && *p != ' ' && q < mp + sizeof(mp) - 1; ) {
            if (p[0] == '\\' && p[1] >= '0' && p[1] <= '7' && p[2] && p[3]) {
                *q++ = (char)(((p[1] - '0') << 6) | ((p[2] - '0') << 3) | (p[3] - '0'));
                p += 4;
            } else *q++ = *p++;
        }
        *q = 0;
        found = !strcmp(mp, path);
    }
    fclose(f);
    return found;
}

static int mkdirs(const char *path, mode_t mode)
{
    char buf[4096], *p;
    snprintf(buf, sizeof(buf), "%s", path);
    for (p = buf + 1; *p; p++) {
        if (*p != '/') continue;
        *p = 0;
        if (mkdir(buf, mode) && errno != EEXIST) return -1;
        *p = '/';
    }
    return (mkdir(buf, mode) && errno != EEXIST) ? -1 : 0;
}

/* Every share is mounted "nohandlecache". With it, the kernel's SMB client
 * keeps a directory's handle and listing open on a lease and answers the next
 * listing from that copy -- without the files' sizes, dates and attributes,
 * so each file's stat is then a request to the server of its own: a folder of
 * 2000 files listed in a millisecond and then stat'ed in seven seconds over
 * Wi-Fi, while File Explorer's window stayed blank (David: a share "draws
 * slowly"). Windows programs read a folder as a listing plus each file's
 * details, and a listing fetched from the server brings those details along
 * (0.1 s for the same folder, every time). */
/* the error mount.cifs gave last ("mount error(N): ..." on its stderr): a share the server
 * does not have (ENOENT, STATUS_BAD_NETWORK_NAME) is not a refusal (EACCES) -- Windows says
 * "The network name cannot be found." for the one and asks for a name and password for the
 * other; File Explorer asked for a password for a misspelt share name */
static int mount_error;

static int run_mount(const char *unc, const char *path, const char *opts)
{
    pid_t pid;
    int status, pipefd[2];
    char all[1024], out[512];
    size_t got = 0;
    ssize_t r;
    const char *e;

#ifndef SG_MUTANT_HANDLECACHE
    snprintf(all, sizeof(all), "%s,nohandlecache", opts);
#else
    snprintf(all, sizeof(all), "%s", opts);
#endif
    mount_error = 0;
    if (pipe2(pipefd, O_CLOEXEC)) return -1;
    if ((pid = fork()) < 0) { close(pipefd[0]); close(pipefd[1]); return -1; }
    if (!pid) {
        char *argv[] = { "mount", "-t", "cifs", (char *)unc, (char *)path, "-o", all, NULL };
        char *envp[] = { "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C", NULL };
        int null = open("/dev/null", O_RDWR);
        if (null >= 0) { dup2(null, 0); dup2(null, 1); }
        dup2(pipefd[1], 2);
        execve("/usr/bin/mount", argv, envp);
        execve("/bin/mount", argv, envp);
        _exit(127);
    }
    close(pipefd[1]);
    while (got < sizeof(out) - 1 && ((r = read(pipefd[0], out + got, sizeof(out) - 1 - got)) > 0 || (r < 0 && errno == EINTR)))
        if (r > 0) got += r;
    out[got] = 0;
    close(pipefd[0]);
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR);
#ifndef SG_MUTANT_NO_MOUNT_ERROR
    if ((e = strstr(out, "mount error("))) mount_error = atoi(e + 12);
#else
    (void)e;
#endif
    return WIFEXITED(status) && !WEXITSTATUS(status) ? 0 : -1;
}

/* where uid's own connection to a share (LOGON) is mounted */
static void user_path(uid_t uid, const char *server, const char *share, char *path, size_t plen)
{
    snprintf(path, plen, "%s/%u/unc/%s/%s", USER_ROOT, (unsigned)uid, server, share);
}

/* Saved credentials, as keys of type "user" in root's user keyring: "sg-netcred:<uid>:<server>",
 * the payload "<user>\n<password>". */
#define KEY_SPEC_USER_KEYRING_ -4
#define KEYCTL_SEARCH_ 10
#define KEYCTL_READ_ 11
#define KEYCTL_SETPERM_ 5
#define KEYCTL_UNLINK_ 9
#define KEYCTL_INVALIDATE_ 21
#define KEYCTL_DESCRIBE_ 6
#define KEY_POS_ALL_ 0x3f000000
#define KEY_USR_ALL_ 0x003f0000

static void cred_desc(uid_t uid, const char *server, char *desc, size_t len)
{
    snprintf(desc, len, "sg-netcred:%u:%s", (unsigned)uid, server);
}

static long cred_find(const char *desc)
{
    return syscall(SYS_keyctl, KEYCTL_SEARCH_, KEY_SPEC_USER_KEYRING_, "user", desc, 0);
}

static void cred_drop(long key)
{
    if (syscall(SYS_keyctl, KEYCTL_INVALIDATE_, key))
        syscall(SYS_keyctl, KEYCTL_UNLINK_, key, KEY_SPEC_USER_KEYRING_);
}

/* the name and password saved for uid and server: 0 when there are some */
static int cred_load(uid_t uid, const char *server, char *user, size_t ulen, char *password, size_t plen)
{
    char desc[300], payload[1024], *nl;
    long key, n;

    cred_desc(uid, server, desc, sizeof(desc));
    if ((key = cred_find(desc)) < 0) return -1;
    if ((n = syscall(SYS_keyctl, KEYCTL_READ_, key, payload, sizeof(payload) - 1)) < 0) return -1;
    if (n > (long)sizeof(payload) - 1) n = sizeof(payload) - 1;
    payload[n] = 0;
    if (!(nl = strchr(payload, '\n'))) { memset(payload, 0, sizeof(payload)); return -1; }
    *nl = 0;
    snprintf(user, ulen, "%s", payload);
    snprintf(password, plen, "%s", nl + 1);
    memset(payload, 0, sizeof(payload));
    return 0;
}

/* every key of uid's: dropped (FORGET, a sign-out), or counted */
static int cred_each(uid_t uid, int drop)
{
    int32_t ids[1024];
    char desc[400], want[64];
    long n, i, d;

    snprintf(want, sizeof(want), ";sg-netcred:%u:", (unsigned)uid);
    int count = 0;

    if ((n = syscall(SYS_keyctl, KEYCTL_READ_, KEY_SPEC_USER_KEYRING_, ids, sizeof(ids))) <= 0) return 0;
    if (n > (long)sizeof(ids)) n = sizeof(ids);
    for (i = 0; i < n / (long)sizeof(ids[0]); i++) {
        /* "user;<uid>;<gid>;<perm>;<description>" */
        if ((d = syscall(SYS_keyctl, KEYCTL_DESCRIBE_, (long)ids[i], desc, sizeof(desc) - 1)) <= 0) continue;
        desc[d < (long)sizeof(desc) - 1 ? d : (long)sizeof(desc) - 1] = 0;
        if (strncmp(desc, "user;", 5) || !strstr(desc, want)) continue;
        if (drop) cred_drop(ids[i]);
        count++;
    }
    return count;
}

static int cred_save(uid_t uid, char *server, const char *user, const char *password)
{
    char desc[300], payload[1024];
    long key;
    int n;

    lower(server);
    cred_desc(uid, server, desc, sizeof(desc));
    /* a user keeps a few dozen at most: root's keyring has no quota to stop a flood */
    if (cred_find(desc) < 0 && cred_each(uid, 0) >= 64) { errno = ENOSPC; return -1; }
    if ((n = snprintf(payload, sizeof(payload), "%s\n%s", user, password)) >= (int)sizeof(payload)) { errno = E2BIG; return -1; }
    key = syscall(SYS_add_key, "user", desc, payload, (size_t)n, KEY_SPEC_USER_KEYRING_);
    memset(payload, 0, sizeof(payload));
    if (key < 0) return -1;
    /* root alone: the possessor and the owner, nobody else */
    syscall(SYS_keyctl, KEYCTL_SETPERM_, key, KEY_POS_ALL_ | KEY_USR_ALL_);
    return 0;
}

static int do_logon(uid_t uid, char *server, char *share, const char *user, const char *password,
                    char *path, size_t plen);

/* Mount //server/share for uid (its ticket, or as a guest), unless it is
 * mounted already -- or uid has a connection of its own to it (LOGON). */
static int do_mount(uid_t uid, char *server, char *share, char *path, size_t plen)
{
    char host[256], ip[64], unc[600], opts[512];

    lower(server);
    lower(share);
    user_path(uid, server, share, path, plen);
    if (is_mounted(path)) return 0;
    snprintf(path, plen, "%s/%s/%s", UNC_ROOT, server, share);
    if (is_mounted(path)) return 0;
    if (!resolve(server, host, sizeof(host), ip, sizeof(ip))) { errno = EHOSTUNREACH; return -1; }
#ifndef SG_MUTANT_NO_REACH_CHECK
    if (!smb_reachable(ip)) { errno = EHOSTUNREACH; return -1; }
#endif
    if (mkdirs(path, 0755)) return -1;

    snprintf(unc, sizeof(unc), "//%s/%s", host, share);
    /* On a domain the server checks each user, on their own ticket; locally
     * everyone may try. Off a domain -- or with no ticket -- a share is
     * opened as a guest, as Windows does for an open share (a NAS, a
     * Windows PC's Public share); everyone gets the same guest access. */
    {
        char realm[256], domain[256];
        int ok = 0;
        read_role(realm, sizeof(realm), domain, sizeof(domain));
        if (realm[0]) {
            snprintf(opts, sizeof(opts), "multiuser,sec=krb5,cruid=%u,ip=%s,noperm,file_mode=0777,dir_mode=0777,nosuid,nodev",
                     (unsigned)uid, ip);
            ok = !run_mount(unc, path, opts);
        }
        if (!ok) {
            snprintf(opts, sizeof(opts), "guest,ip=%s,noperm,file_mode=0777,dir_mode=0777,nosuid,nodev", ip);
            ok = !run_mount(unc, path, opts);
        }
        if (!ok) {
            char user[256], password[512];
            rmdir(path);
            errno = mount_error == ENOENT ? ENOENT : EACCES;
            /* refused: the name and password saved for the server, as Windows' redirector uses
             * Credential Manager's for any program (i0976) */
#ifndef SG_MUTANT_NO_SAVED_CRED_MOUNT
            if (errno == EACCES) {
                if (!cred_load(uid, server, user, sizeof(user), password, sizeof(password))) {
                    int r = do_logon(uid, server, share, user, password, path, plen);
                    memset(password, 0, sizeof(password));
                    return r;
                }
                errno = EACCES;     /* not the keyring's ENOKEY */
            }
#endif
            return -1;
        }
    }
    return 0;
}

/* LOGON: mount //server/share for uid alone, with a name and password.
 * "DOMAIN\\user" names the account's domain (or the server's own name for a
 * local account on it). A connection uid already has is replaced. */
static int do_logon(uid_t uid, char *server, char *share, const char *user, const char *password,
                    char *path, size_t plen)
{
    char host[256], ip[64], unc[600], opts[768], dir[128], name[256], domain[256] = "", cred[] = NET_ROOT "/cred.XXXXXX";
    const char *sep;
    struct passwd *pw = getpwuid(uid);
    FILE *f;
    int fd, ok;

    if (!pw) { errno = ESRCH; return -1; }
    lower(server);
    lower(share);
    user_path(uid, server, share, path, plen);
    if (is_mounted(path)) umount2(path, MNT_DETACH);
    if (!resolve(server, host, sizeof(host), ip, sizeof(ip))) { errno = EHOSTUNREACH; return -1; }
#ifndef SG_MUTANT_NO_REACH_CHECK
    if (!smb_reachable(ip)) { errno = EHOSTUNREACH; return -1; }
#endif

    /* users/ anyone may pass; users/<uid> is theirs alone */
    snprintf(dir, sizeof(dir), "%s/%u", USER_ROOT, (unsigned)uid);
    if (mkdirs(USER_ROOT "/", 0755) || (mkdir(dir, 0700) && errno != EEXIST)) return -1;
    if (chown(dir, uid, pw->pw_gid) || chmod(dir, 0700)) return -1;
    if (mkdirs(path, 0755)) return -1;

    if ((sep = strchr(user, '\\'))) {
        snprintf(domain, sizeof(domain), "%.*s", (int)(sep - user), user);
        snprintf(name, sizeof(name), "%s", sep + 1);
    } else snprintf(name, sizeof(name), "%s", user);
    {
        mode_t old = umask(077);
        fd = mkstemp(cred);
        umask(old);
    }
    if (fd < 0 || !(f = fdopen(fd, "w"))) { if (fd >= 0) close(fd); return -1; }
    fprintf(f, "username=%s\npassword=%s\n", name, password);
    if (domain[0]) fprintf(f, "domain=%s\n", domain);
    fclose(f);

    snprintf(unc, sizeof(unc), "//%s/%s", host, share);
    snprintf(opts, sizeof(opts), "credentials=%s,uid=%u,gid=%u,forceuid,forcegid,file_mode=0600,dir_mode=0700,ip=%s,nosuid,nodev",
             cred, (unsigned)uid, (unsigned)pw->pw_gid, ip);
    ok = !run_mount(unc, path, opts);
    unlink(cred);
    if (!ok) {
        rmdir(path);
        errno = mount_error == ENOENT ? ENOENT : EACCES;
        return -1;
    }
    return 0;
}

static int valid_letter(const char *s, char *letter)
{
    if (strlen(s) != 1 || !isalpha((unsigned char)s[0])) return 0;
    *letter = (char)tolower((unsigned char)s[0]);
    return *letter != 'c' && *letter != 'z';   /* the system and Unix drives stay */
}

static int handle(uid_t uid, char *line)
{
    char *argv[16], *save = NULL, *tok, path[4096], letter;
    int argc = 0, i;

    line[strcspn(line, "\r\n")] = 0;
    if (!strncmp(line, "LOGON\t", 6)) {
        /* the password is the rest of the line: it may hold anything but a newline */
        char *f[4], *p = line + 6;
        for (i = 0; i < 3; i++) {
            f[i] = p;
            if (!(p = strchr(p, '\t'))) { reply("ERR %d bad request", EINVAL); return 0; }
            *p++ = 0;
        }
        f[3] = p;
        if (!valid_server(f[0]) || !valid_component(f[1]) || !f[2][0] || strlen(f[2]) > 200 ||
            strpbrk(f[2], ",=")) { reply("ERR %d bad name", EINVAL); return 0; }
        if (do_logon(uid, f[0], f[1], f[2], f[3], path, sizeof(path))) {
            memset(line, 0, strlen(line) + 1);
            reply("ERR %d cannot mount", errno);
            return 0;
        }
        memset(line, 0, strlen(line) + 1);
        reply("OK %s", path);
        return 0;
    }
    if (!strncmp(line, "CRED\t", 5)) {
        /* as LOGON: the password is the rest of the line */
        char *f[3], *p = line + 5;
        int r;
        for (i = 0; i < 2; i++) {
            f[i] = p;
            if (!(p = strchr(p, '\t'))) { memset(line, 0, strlen(line) + 1); reply("ERR %d bad request", EINVAL); return 0; }
            *p++ = 0;
        }
        f[2] = p;
        if (!valid_server(f[0]) || !f[1][0] || strlen(f[1]) > 200 || strpbrk(f[1], ",=\n")) {
            memset(line, 0, strlen(line) + 1);
            reply("ERR %d bad name", EINVAL);
            return 0;
        }
        r = cred_save(uid, f[0], f[1], f[2]);
        memset(line, 0, strlen(line) + 1);
        if (r) reply("ERR %d cannot keep it", errno); else reply("OK");
        return 0;
    }
    for (tok = strtok_r(line, "\t", &save); tok && argc < 16; tok = strtok_r(NULL, "\t", &save))
        argv[argc++] = tok;
    if (!argc) return 0;

    if (!strcmp(argv[0], "MOUNT") && argc == 3) {
        if (!valid_server(argv[1]) || !valid_component(argv[2])) { reply("ERR %d bad name", EINVAL); return 0; }
        if (do_mount(uid, argv[1], argv[2], path, sizeof(path))) { reply("ERR %d cannot mount", errno); return 0; }
        reply("OK %s", path);
        return 0;
    }
    if (!strcmp(argv[0], "MAP") && argc >= 4) {
        char dir[64], link[128], target[4096];
        if (!valid_letter(argv[1], &letter) || !valid_server(argv[2])) { reply("ERR %d bad name", EINVAL); return 0; }
        for (i = 3; i < argc; i++) if (!valid_component(argv[i])) { reply("ERR %d bad name", EINVAL); return 0; }
        if (do_mount(uid, argv[2], argv[3], path, sizeof(path))) { reply("ERR %d cannot mount", errno); return 0; }
        snprintf(target, sizeof(target), "%s", path);
        for (i = 4; i < argc; i++) {
            size_t n = strlen(target);
            snprintf(target + n, sizeof(target) - n, "/%s", argv[i]);
        }
        snprintf(dir, sizeof(dir), "%s/%u", DRIVE_ROOT, (unsigned)uid);
        if (mkdirs(DRIVE_ROOT, 0755) || (mkdir(dir, 0755) && errno != EEXIST)) { reply("ERR %d no drive directory", errno); return 0; }
        snprintf(link, sizeof(link), "%s/%c:", dir, letter);
        unlink(link);
        if (symlink(target, link)) { reply("ERR %d cannot map", errno); return 0; }
        reply("OK %s", target);
        return 0;
    }
    if (!strcmp(argv[0], "UNMAP") && argc == 2) {
        char link[128];
        if (!valid_letter(argv[1], &letter)) { reply("ERR %d bad name", EINVAL); return 0; }
        snprintf(link, sizeof(link), "%s/%u/%c:", DRIVE_ROOT, (unsigned)uid, letter);
        if (unlink(link) && errno != ENOENT) { reply("ERR %d cannot unmap", errno); return 0; }
        reply("OK");
        return 0;
    }
    if (!strcmp(argv[0], "LOGOFF") && argc == 3) {
        if (!valid_server(argv[1]) || !valid_component(argv[2])) { reply("ERR %d bad name", EINVAL); return 0; }
        lower(argv[1]);
        lower(argv[2]);
        user_path(uid, argv[1], argv[2], path, sizeof(path));
        if (is_mounted(path) && umount2(path, MNT_DETACH)) { reply("ERR %d cannot disconnect", errno); return 0; }
        rmdir(path);
        reply("OK");
        return 0;
    }
    if (!strcmp(argv[0], "UNCRED") && argc == 2) {
        char desc[300];
        long key;
        if (!valid_server(argv[1])) { reply("ERR %d bad name", EINVAL); return 0; }
        lower(argv[1]);
        cred_desc(uid, argv[1], desc, sizeof(desc));
        if ((key = cred_find(desc)) >= 0) cred_drop(key);
        reply("OK");
        return 0;
    }
    if (!strcmp(argv[0], "FORGET") && argc == 1) {
        cred_each(uid, 1);
        reply("OK");
        return 0;
    }
    reply("ERR %d unknown request", EINVAL);
    return 0;
}

int main(int argc, char **argv)
{
    char line[2048];
    uid_t uid;

    out = stdout;
    umask(022);
    if (argc >= 3 && !strcmp(argv[1], "--uid")) {
        /* root acting for a user: the request is the rest of the command line */
        char req[2048] = "";
        int i;
        if (getuid() != 0) { fprintf(stderr, "sg-netmountd: --uid is for root\n"); return 2; }
        uid = (uid_t)strtoul(argv[2], NULL, 10);
        for (i = 3; i < argc; i++) {
            size_t n = strlen(req);
            snprintf(req + n, sizeof(req) - n, "%s%s", i > 3 ? "\t" : "", argv[i]);
        }
        handle(uid, req);
        return 0;
    }

    /* socket activation: fd 0 is the connection */
    {
        struct ucred cred;
        socklen_t len = sizeof(cred);
        if (getsockopt(0, SOL_SOCKET, SO_PEERCRED, &cred, &len)) { fprintf(stderr, "sg-netmountd: not a socket\n"); return 2; }
        uid = cred.uid;
    }
    /* A few requests per connection at most; each is a line. */
    {
        FILE *in = fdopen(0, "r");
        int n = 0;
        if (!in) return 2;
        while (n++ < 32 && fgets(line, sizeof(line), in)) handle(uid, line);
    }
    return 0;
}
