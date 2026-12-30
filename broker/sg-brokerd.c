/* sg-brokerd -- the elevation broker (Stained Glass OS, ADR 0012).
 *
 * "Run as administrator" on Stained Glass. An ordinary program cannot become
 * administrator by itself -- an elevated process must run as a *different*
 * Unix account, started by something trusted after consent, so the kernel
 * separates it from the session (ADR 0012, decision B+D). This daemon is that
 * trusted thing. sg-elevate (run by the user) asks it to run a program; the
 * broker decides on the secure surface and, only then, launches the program as
 * the SYSTEM account.
 *
 * Structure mirrors sg-lockd: a small root "monitor" does PAM and nothing
 * else; the main process drops to the SYSTEM account and handles requests.
 * Administrators (members of SG_ADMIN_GROUP) get a Yes/No consent; everyone
 * else must supply an administrator's credentials, which the monitor checks.
 *
 * Copyright (C) 2026 Stained Glass OS contributors
 * SPDX-License-Identifier: AGPL-3.0-or-later
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/random.h>
#include <sys/wait.h>
#include <syslog.h>

#include "sg-display-set.h"
#include "sg-describe.h"
#include "sg-imagepath.h"

#define MAXFIELD 256
#define MAXBLOB  65536

static FILE *g_log;
static int   g_monitor = -1;
static const char *g_admin_group = "sg-admins";
static const char *g_system_user = "sgsystem";
static const char *g_polkit_respond = "/usr/libexec/stained-glass/sg-polkit-respond";
static const char *g_ticket_dir = "/run/stained-glass-broker/tickets";
static int is_admin_name(const char *name);
static int plain_name(const char *s);
struct surface { char control[256], priv[256]; };
static int find_surface(uid_t uid, struct surface *sf);
static const char *g_elevated_run = "/usr/libexec/stained-glass/sg-elevated-run";

/* Elevated programs' own control group (i0635). They run as the SYSTEM
 * account, as the consent prompt does, but are none of the machine's own
 * pieces: on Windows an elevated program lives on the user's desktop, never
 * on the secure desktop. sg-compositor -E refuses a SYSTEM-account process in
 * this group its privileged socket (so nothing of it shows while the session
 * is locked, and it captures and types nothing there) and the lock's
 * commands (UNLOCK, SECURE, SAS, ...). systemd runs the broker in
 * sg-brokerd.service/broker (Delegate=yes, DelegateSubgroup=broker); the
 * group is its sibling sg-brokerd.service/elevated, made here as root. Its
 * cgroup.procs is opened as root before the broker drops to the SYSTEM
 * account: the kernel checks a move against the opener's credentials, so the
 * broker can put a program in, while nothing as the SYSTEM account -- the
 * program least of all -- can take it out again (both directories are
 * root's). -1: no delegated group (an older unit, a gate): as before. */
static int g_elevated_cg = -1;
static void logmsg(const char *fmt, ...);
static char g_elevated_cg_path[512];

static void elevated_cgroup_setup(void)
{
    char line[512], dir[600];
    size_t n;
    FILE *f;
    const char *root = getenv("SG_CGROUP_ROOT");

    if (!root) root = "/sys/fs/cgroup";
    if (geteuid() != 0 || !(f = fopen("/proc/self/cgroup", "re"))) return;
    line[0] = 0;
    while (fgets(line, sizeof(line), f) && strncmp(line, "0::/", 4)) line[0] = 0;
    fclose(f);
    line[strcspn(line, "\n")] = 0;
    n = strlen(line);
    /* only under systemd's delegated subgroup: .../sg-brokerd.service/broker */
    if (n < 4 + 7 || strcmp(line + n - 7, "/broker")) {
        logmsg("elevated programs share the broker's control group (%s: not delegated)", line[0] ? line + 3 : "?");
        return;
    }
    line[n - 7] = 0;
    if ((size_t)snprintf(dir, sizeof(dir), "%s%s/elevated", root, line + 3) >= sizeof(dir)) return;
    if (mkdir(dir, 0755) < 0 && errno != EEXIST) { logmsg("mkdir %s: %s", dir, strerror(errno)); return; }
    if ((size_t)snprintf(g_elevated_cg_path, sizeof(g_elevated_cg_path), "%.400s/elevated", line + 3) >= sizeof(g_elevated_cg_path)) return;
    {
        char procs[640];
        snprintf(procs, sizeof(procs), "%s/cgroup.procs", dir);
        g_elevated_cg = open(procs, O_WRONLY | O_CLOEXEC);
    }
    if (g_elevated_cg < 0) {
        logmsg("open %s/cgroup.procs: %s", dir, strerror(errno));
        g_elevated_cg_path[0] = 0;
        return;
    }
    logmsg("elevated programs run in %s", g_elevated_cg_path);
}

/* In a child about to become an elevated program: move this process into the
 * elevated group (everything it starts stays there), and give up the
 * descriptor. 0 when moved or when there is no group; -1 when there is one
 * and the move failed -- the program must not run then. */
static int elevated_cgroup_enter(void)
{
    int ok;
    if (g_elevated_cg < 0) return 0;
#ifdef SG_MUTANT_ELEVATED_STAYS
    close(g_elevated_cg); g_elevated_cg = -1; return 0;
#endif
    ok = write(g_elevated_cg, "0", 1) == 1;
    if (!ok) logmsg("cannot move an elevated program into %s: %s", g_elevated_cg_path, strerror(errno));
    close(g_elevated_cg);
    g_elevated_cg = -1;
    return ok ? 0 : -1;
}

static void logmsg(const char *fmt, ...)
{
    va_list ap; char ts[32]; time_t t = time(NULL); struct tm tm;
    localtime_r(&t, &tm); strftime(ts, sizeof(ts), "%Y-%m-%dT%H:%M:%S", &tm);
    fprintf(g_log, "[sg-brokerd] %s ", ts);
    va_start(ap, fmt); vfprintf(g_log, fmt, ap); va_end(ap);
    fputc('\n', g_log); fflush(g_log);
}

static int write_full(int fd, const void *buf, size_t len)
{
    const char *p = buf;
    while (len) { ssize_t n = write(fd, p, len); if (n <= 0) { if (n < 0 && errno == EINTR) continue; return -1; } p += n; len -= (size_t)n; }
    return 0;
}
static int read_full(int fd, void *buf, size_t len)
{
    char *p = buf;
    while (len) { ssize_t n = read(fd, p, len); if (n <= 0) { if (n < 0 && errno == EINTR) continue; return -1; } p += n; len -= (size_t)n; }
    return 0;
}

/* ---- root monitor: PAM only (identical contract to sg-lockd) ------------ */
static int run_pamcheck(const char *helper, const char *user, const char *pass, const char *service)
{
    int in[2], out[2], status = 0; char reply[64] = ""; ssize_t n; pid_t pid;
    if (pipe(in) < 0 || pipe(out) < 0 || (pid = fork()) < 0) return 0;
    if (!pid) {
        if (service) setenv("SG_REMOTE_PAM_SERVICE", service, 1);
        dup2(in[0], 0); dup2(out[1], 1);
        close(in[0]); close(in[1]); close(out[0]); close(out[1]);
        execl(helper, helper, (char *)NULL); _exit(127);
    }
    close(in[0]); close(out[1]);
    write_full(in[1], user, strlen(user) + 1);
    write_full(in[1], pass, strlen(pass) + 1);
    close(in[1]);
    n = read(out[0], reply, sizeof(reply) - 1); close(out[0]);
    waitpid(pid, &status, 0);
    if (n > 0) reply[n] = 0;
    return WIFEXITED(status) && !WEXITSTATUS(status) && !strncmp(reply, "OK", 2);
}
/* polkit's answer, as root (polkitd takes it from root only): the
 * authentication with COOKIE, begun by the agent of AGENT_UID, was made by
 * IDENTITY. Only an administrator answers, and never for an agent of root's
 * or of the SYSTEM account's (sg-polkit-agent runs as the session's user):
 * the broker that asks has the consent; this checks what it can itself. */
#define MONITOR_POLKIT 0xffffffffu
/* LogonUser's check (wine-sg 1709): the same, under the PAM service
 * stained-glass-logon, which locks an account out after failures */
#define MONITOR_LOGON  0xfffffffeu
/* A program as another account (wine-sg 1711): the monitor starts it, as
 * that account, with an environment made from that account alone */
#define MONITOR_SPAWN  0xfffffffdu
static const char *g_launch_wine = "/opt/wine-sg/bin/wine";
static const char *g_launch_prefix = "/var/lib/stained-glass/prefix";
static int monitor_polkit(uint32_t agent_uid, uint32_t identity_uid, const char *cookie)
{
    struct passwd *sys = getpwnam(g_system_user), *id = getpwuid(identity_uid);
    char a[16], i[16], name[MAXFIELD];
    const char *c;
    int status;
    pid_t pid;

    if (!agent_uid || (sys && agent_uid == sys->pw_uid) || !id) return 0;
    snprintf(name, sizeof(name), "%s", id->pw_name);
    if (!is_admin_name(name)) return 0;
    if (!*cookie) return 0;
    for (c = cookie; *c; c++)
        if (!((*c >= 'a' && *c <= 'z') || (*c >= 'A' && *c <= 'Z') || (*c >= '0' && *c <= '9') || strchr("-_.:", *c)))
            return 0;
    snprintf(a, sizeof(a), "%u", agent_uid);
    snprintf(i, sizeof(i), "%u", identity_uid);
    if ((pid = fork()) < 0) return 0;
    if (!pid) {
        int null = open("/dev/null", O_RDWR);
        if (null >= 0) { dup2(null, 0); dup2(null, 1); }
        execl(g_polkit_respond, g_polkit_respond, a, cookie, i, (char *)NULL);
        _exit(127);
    }
    while (waitpid(pid, &status, 0) < 0) if (errno != EINTR) return 0;
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

/* the session of uid's own display, when it has one (sg-session.env) */
static void session_display_env(uid_t uid)
{
    char path[128], line[512], set[SG_DISPLAY_SET_LEN];
    int separate = 0;
    FILE *f;

    sg_display_set_name(uid, set);
    snprintf(path, sizeof(path), "/run/user/%u", (unsigned)uid);
    if (access(path, X_OK) == 0) setenv("XDG_RUNTIME_DIR", path, 1);
    snprintf(path, sizeof(path), "/run/user/%u/sg-session.env", (unsigned)uid);
    if (!(f = fopen(path, "re"))) return;
    while (fgets(line, sizeof(line), f)) {
        char *nl = strchr(line, '\n'), *v;
        if (nl) *nl = 0;
        if (!(v = strchr(line, '='))) continue;
        *v++ = 0;
        if (*v == '\'' || *v == '"') { size_t n = strlen(v); v++; if (n >= 2) v[n - 2] = 0; }
        if (!strcmp(line, "DISPLAY") || !strcmp(line, "WAYLAND_DISPLAY") || !strcmp(line, "XDG_RUNTIME_DIR"))
            setenv(line, v, 1);
        /* a separate Remote Desktop session: said by the one name that is right for this uid, else not at all */
#ifndef SG_MUTANT_DISPLAY_SET_FROM_FILE
        if (!strcmp(line, "SG_DISPLAY_SET") && !strcmp(v, set)) separate = 1;
#else
        if (!strcmp(line, "SG_DISPLAY_SET")) setenv(line, v, 1);
#endif
    }
    fclose(f);
#ifndef SG_MUTANT_DISPLAY_SET_FROM_FILE
    sg_display_set_env(uid, separate);
#endif
}

static int monitor_spawn(uint32_t uid, char *blob, uint32_t len)
{
    struct passwd *pw = getpwuid(uid), *sys = getpwnam(g_system_user);
    char *cwd, *ticket, *control, *requester, *p, *end = blob + len, *argv[256];
    int argc = 1, status, own_display;
    pid_t pid;

    /* never root, the SYSTEM account or another system account */
#ifndef SG_MUTANT_SPAWN_SYSTEM_ACCOUNTS
    if (!pw || uid < 1000 || (sys && uid == sys->pw_uid)) return 0;
#else
    if (!pw) return 0;
#endif
    if (!len || blob[len - 1]) return 0;
    cwd = blob; ticket = cwd + strlen(cwd) + 1;
    if (ticket >= end) return 0;
    control = ticket + strlen(ticket) + 1;
    if (control >= end) return 0;
    requester = control + strlen(control) + 1;
    if (requester >= end) return 0;
    p = requester + strlen(requester) + 1;
    argv[0] = (char *)g_launch_wine;
    while (p < end && argc < 255) { argv[argc++] = p; p += strlen(p) + 1; }
    argv[argc] = NULL;
    if (argc < 2) return 0;
    /* the account's own session display when it has one; else a display of
     * its own on the requester's screen (sg-elevated-run --as-uid) */
    {
        char envpath[128];
        snprintf(envpath, sizeof(envpath), "/run/user/%u/sg-session.env", (unsigned)uid);
        own_display = access(envpath, R_OK) == 0;
    }

    if ((pid = fork()) < 0) return 0;
    if (!pid) {
        pid_t again;
        int null;
        setsid();
        if ((again = fork()) < 0) _exit(1);
        if (again) _exit(0);
        /* a program run as another account is an elevated program too */
        if (elevated_cgroup_enter() < 0) _exit(1);
        if (!own_display && *control) {
            /* sg-elevated-run, as root, gives up root for the X server
             * (the SYSTEM account) and for the program (the account) */
            char uidbuf[16], *xargv[264];
            int k = 0, a;
            snprintf(uidbuf, sizeof(uidbuf), "%u", (unsigned)uid);
            clearenv();
            setenv("HOME", pw->pw_dir, 1);
            setenv("USER", pw->pw_name, 1);
            setenv("LOGNAME", pw->pw_name, 1);
            setenv("SHELL", pw->pw_shell && *pw->pw_shell ? pw->pw_shell : "/bin/sh", 1);
            setenv("PATH", "/opt/wine-sg/bin:/usr/local/bin:/usr/bin:/bin", 1);
            setenv("LANG", "C.UTF-8", 1);
            setenv("WINEPREFIX", g_launch_prefix, 1);
            setenv("SG_LAUNCH_TICKET", ticket, 1);
            setenv("SG_SYSTEM_USER", g_system_user, 1);
            if (!*cwd || chdir(cwd) != 0) { if (chdir("/") != 0) {} }
            xargv[k++] = (char *)g_elevated_run;
            xargv[k++] = "--control"; xargv[k++] = control;
            xargv[k++] = "--uid"; xargv[k++] = requester;
            xargv[k++] = "--as-uid"; xargv[k++] = uidbuf;
            xargv[k++] = "--";
            for (a = 0; argv[a] && k < 263; a++) xargv[k++] = argv[a];
            xargv[k] = NULL;
            { int null = open("/dev/null", O_RDWR); if (null >= 0) { dup2(null, 0); dup2(null, 1); dup2(null, 2); } }
            execv(g_elevated_run, xargv);
            _exit(127);
        }
        if (initgroups(pw->pw_name, pw->pw_gid) < 0 || setgid(pw->pw_gid) < 0 || setuid(pw->pw_uid) < 0 ||
            setuid(0) == 0)
            _exit(1);
        /* everything from the account itself: nothing of the requester's */
        clearenv();
        setenv("HOME", pw->pw_dir, 1);
        setenv("USER", pw->pw_name, 1);
        setenv("LOGNAME", pw->pw_name, 1);
        setenv("SHELL", pw->pw_shell && *pw->pw_shell ? pw->pw_shell : "/bin/sh", 1);
        setenv("PATH", "/opt/wine-sg/bin:/usr/local/bin:/usr/bin:/bin", 1);
        setenv("LANG", "C.UTF-8", 1);
        setenv("WINEPREFIX", g_launch_prefix, 1);
        setenv("SG_LAUNCH_TICKET", ticket, 1);
        session_display_env(pw->pw_uid);
        if (!*cwd || chdir(cwd) != 0) { if (chdir(pw->pw_dir) != 0 && chdir("/") != 0) {} }
        if ((null = open("/dev/null", O_RDWR)) >= 0) { dup2(null, 0); dup2(null, 1); dup2(null, 2); }
        execv(argv[0], argv);
        _exit(127);
    }
    while (waitpid(pid, &status, 0) < 0) if (errno != EINTR) return 0;
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

static void monitor_loop(int fd, const char *helper)
{
    /* the broker ignores SIGCHLD (its launches are fire and forget); the
     * monitor waits for its helpers' exit status */
    signal(SIGCHLD, SIG_DFL);
    for (;;) {
        unsigned ulen, plen; char user[MAXFIELD], pass[MAXFIELD]; unsigned char ok;
        if (read_full(fd, &ulen, sizeof(ulen))) _exit(0);
        if (ulen == MONITOR_SPAWN) {
            uint32_t uid, blen;
            char *blob;
            if (read_full(fd, &uid, sizeof(uid)) || read_full(fd, &blen, sizeof(blen)) || blen > MAXBLOB ||
                !(blob = malloc(blen ? blen : 1)) || read_full(fd, blob, blen)) _exit(0);
            ok = (unsigned char)monitor_spawn(uid, blob, blen);
            free(blob);
            if (write_full(fd, &ok, 1)) _exit(0);
            continue;
        }
        if (ulen == MONITOR_POLKIT) {
            uint32_t agent_uid, identity_uid, clen;
            char cookie[MAXFIELD];
            if (read_full(fd, &agent_uid, sizeof(agent_uid)) || read_full(fd, &identity_uid, sizeof(identity_uid)) ||
                read_full(fd, &clen, sizeof(clen)) || clen >= MAXFIELD || read_full(fd, cookie, clen)) _exit(0);
            cookie[clen] = 0;
            ok = (unsigned char)monitor_polkit(agent_uid, identity_uid, cookie);
            if (write_full(fd, &ok, 1)) _exit(0);
            continue;
        }
        {
            const char *service = NULL;
            if (ulen == MONITOR_LOGON) {
                service = "stained-glass-logon";
                if (read_full(fd, &ulen, sizeof(ulen))) _exit(0);
            }
            if (read_full(fd, &plen, sizeof(plen))) _exit(0);
            if (ulen >= MAXFIELD || plen >= MAXFIELD) _exit(1);
            if (read_full(fd, user, ulen) || read_full(fd, pass, plen)) _exit(0);
            user[ulen] = 0; pass[plen] = 0;
            ok = (unsigned char)run_pamcheck(helper, user, pass, service);
        }
        explicit_bzero(pass, sizeof(pass));
        if (!ok) sleep(2);
        if (write_full(fd, &ok, 1)) _exit(0);
    }
}
static int check_password_as(const char *user, const char *pass, int logon)
{
    unsigned ulen = (unsigned)strlen(user), plen = (unsigned)strlen(pass); unsigned char ok = 0;
    uint32_t marker = MONITOR_LOGON;
    if (ulen >= MAXFIELD || plen >= MAXFIELD) return 0;
    if (logon && write_full(g_monitor, &marker, sizeof(marker))) return 0;
    if (write_full(g_monitor, &ulen, sizeof(ulen)) || write_full(g_monitor, &plen, sizeof(plen)) ||
        write_full(g_monitor, user, ulen) || write_full(g_monitor, pass, plen) || read_full(g_monitor, &ok, 1))
        return 0;
    return ok == 1;
}
static int check_password(const char *user, const char *pass)
{
    return check_password_as(user, pass, 0);
}

static int polkit_respond(uid_t agent_uid, uid_t identity_uid, const char *cookie)
{
    uint32_t marker = MONITOR_POLKIT, a = agent_uid, i = identity_uid, clen = (uint32_t)strlen(cookie);
    unsigned char ok = 0;
    if (clen >= MAXFIELD) return 0;
    if (write_full(g_monitor, &marker, sizeof(marker)) || write_full(g_monitor, &a, sizeof(a)) ||
        write_full(g_monitor, &i, sizeof(i)) || write_full(g_monitor, &clen, sizeof(clen)) ||
        write_full(g_monitor, cookie, clen) || read_full(g_monitor, &ok, 1))
        return 0;
    return ok == 1;
}

/* ---- the Security log ---------------------------------------------------- */
/* Elevation is privilege use: each decision goes to the Windows Security log
 * through the audit spool, a directory only root and the SYSTEM account (which
 * this process runs as) may write; the Event Log service imports it (wine-sg
 * 0187; the format is in sg-audit). */
static void audit(unsigned id, int success, unsigned category, const char *const *strings, int n)
{
    const char *dir = getenv("SG_AUDIT_SPOOL");
    char tmp[512], path[512];
    struct timespec ts;
    FILE *f;
    int i, fd;

    if (!dir) dir = "/var/lib/stained-glass-audit";
    clock_gettime(CLOCK_REALTIME, &ts);
    snprintf(tmp, sizeof(tmp), "%s/.%lld%09ld-%d.tmp", dir, (long long)ts.tv_sec, ts.tv_nsec, (int)getpid());
    snprintf(path, sizeof(path), "%s/%lld%09ld-%d.evt", dir, (long long)ts.tv_sec, ts.tv_nsec, (int)getpid());
    if ((fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600)) < 0 || !(f = fdopen(fd, "w"))) {
        if (fd >= 0) close(fd);
        logmsg("audit: cannot write to %s: %s", dir, strerror(errno));
        return;
    }
    fprintf(f, "ID %u\nTYPE %s\nCATEGORY %u\nTIME %lld\n", id, success ? "success" : "failure", category,
            (long long)ts.tv_sec);
    for (i = 0; i < n; i++) {
        const char *c;
        fputs("STRING ", f);
        for (c = strings[i] ? strings[i] : ""; *c; c++) fputc(*c == '\n' || *c == '\r' ? ' ' : *c, f);
        fputc('\n', f);
    }
    if (fclose(f) != 0 || rename(tmp, path) != 0) {
        logmsg("audit: cannot write %s: %s", path, strerror(errno));
        unlink(tmp);
    }
}

/* the computer's name, as Windows' local account domain */
static const char *computer_name(void)
{
    static char name[64];
    char *dot;
    int i;
    if (name[0]) return name;
    if (gethostname(name, sizeof(name) - 1) != 0) strcpy(name, "localhost");
    if ((dot = strchr(name, '.'))) *dot = 0;
    for (i = 0; name[i]; i++) if (name[i] >= 'a' && name[i] <= 'z') name[i] -= 32;
    return name;
}

#define ADMIN_PRIVILEGES "SeSecurityPrivilege, SeBackupPrivilege, SeRestorePrivilege, SeTakeOwnershipPrivilege, " \
                         "SeDebugPrivilege, SeSystemEnvironmentPrivilege, SeLoadDriverPrivilege, SeImpersonatePrivilege"
#define BROKER_PROCESS "sg-brokerd (Run as administrator)"

/* ---- the principal model ------------------------------------------------ */
/* is this user a member of the administrators group (primary or supplementary)? */
static int is_admin_name(const char *name)
{
    struct group *gr = getgrnam(g_admin_group);
    struct passwd *pw = getpwnam(name);
    int i;
    if (!gr || !pw) return 0;
    if (pw->pw_gid == gr->gr_gid) return 1;
    for (i = 0; gr->gr_mem && gr->gr_mem[i]; i++)
        if (!strcmp(gr->gr_mem[i], name)) return 1;
    return 0;
}

static int drop_privileges(const char *account)
{
    struct passwd *pw = getpwnam(account);
    if (!pw) return -1;
    if (initgroups(pw->pw_name, pw->pw_gid) < 0 || setgid(pw->pw_gid) < 0 || setuid(pw->pw_uid) < 0) return -1;
    if (setuid(0) == 0) return -1;
    return 0;
}

/* ---- LogonUser: one-time logon tickets --------------------------------
 * A Windows program that calls LogonUser (wine-sg 1709) asks here, with the
 * account's name and password: "@logon", LOGON_USER, LOGON_PASSWORD,
 * LOGON_TYPE. The monitor checks the password against PAM, as for elevation;
 * the password is never written anywhere and is wiped once checked. On
 * success the answer is a ticket: a file in a directory only the SYSTEM
 * account (this process, and the machine wineserver) may read, named by 128
 * random bits, saying which account the requester may have a token for, and
 * until when. The wineserver takes it once (it unlinks it) from that same
 * requester and makes the token; a ticket is good for 30 seconds. Root and
 * the SYSTEM account cannot be logged on to this way, as SYSTEM has no
 * password on Windows. */
#define TICKET_LIFETIME 30

static void sweep_tickets(void)
{
    DIR *d = opendir(g_ticket_dir);
    struct dirent *e;
    time_t now = time(NULL);
    struct stat st;

    if (!d) return;
    while ((e = readdir(d))) {
        if (e->d_name[0] == '.') continue;
        if (!fstatat(dirfd(d), e->d_name, &st, AT_SYMLINK_NOFOLLOW) && st.st_mtime + 2 * TICKET_LIFETIME < now)
            unlinkat(dirfd(d), e->d_name, 0);
    }
    closedir(d);
}

/* returns 0 and the ticket's name, or -1 */
static int make_ticket(uid_t target, uid_t requester, unsigned type, char *name, size_t max)
{
    unsigned char rnd[16];
    char path[512], text[128];
    int fd, i, len;

    if (max < 33 || getrandom(rnd, sizeof(rnd), 0) != (ssize_t)sizeof(rnd)) return -1;
    for (i = 0; i < 16; i++) snprintf(name + 2 * i, 3, "%02x", rnd[i]);
    snprintf(path, sizeof(path), "%s/%s", g_ticket_dir, name);
    len = snprintf(text, sizeof(text), "uid=%u\nfor=%u\ntype=%u\nexpires=%lld\n", (unsigned)target,
                   (unsigned)requester, type, (long long)time(NULL) + TICKET_LIFETIME);
    if ((fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600)) < 0) return -1;
    if (write_full(fd, text, (size_t)len) || close(fd)) { unlink(path); return -1; }
    return 0;
}

/* How fast one requester may fail: LOGON_FAILURES failures in LOGON_WINDOW
 * seconds, then every request is refused, without asking PAM, until the
 * window has passed -- LogonUser must not be a password-guessing oracle for
 * any local program (PAM's stained-glass-logon service locks the account out
 * besides). SG_LOGON_FAILURES changes the limit (the gate). */
#define LOGON_WINDOW 60
static struct { uid_t uid; time_t start; unsigned failures; } g_logon_rate[64];

static int logon_rate_limited(uid_t uid, int failed)
{
    const char *env = getenv("SG_LOGON_FAILURES");
    unsigned limit = env ? (unsigned)strtoul(env, NULL, 10) : 5, i, slot = 0;
    time_t now = time(NULL), oldest = now;

    for (i = 0; i < sizeof(g_logon_rate) / sizeof(g_logon_rate[0]); i++) {
        if (g_logon_rate[i].uid == uid && g_logon_rate[i].start) { slot = i; goto found; }
        if (g_logon_rate[i].start < oldest) { oldest = g_logon_rate[i].start; slot = i; }
    }
    g_logon_rate[slot].uid = uid; g_logon_rate[slot].start = now; g_logon_rate[slot].failures = 0;
found:
    if (now - g_logon_rate[slot].start >= LOGON_WINDOW) { g_logon_rate[slot].start = now; g_logon_rate[slot].failures = 0; }
    if (failed) g_logon_rate[slot].failures++;
#ifdef SG_MUTANT_LOGON_NO_RATE_LIMIT
    return 0;
#endif
    return g_logon_rate[slot].failures >= limit;
}

static const char *logon_type_text(unsigned type)
{
    switch (type) {
    case 2: return "2 (Interactive)";
    case 3: return "3 (Network)";
    case 4: return "4 (Batch)";
    case 5: return "5 (Service)";
    case 7: return "7 (Unlock)";
    case 8: return "8 (NetworkCleartext)";
    default: return "2 (Interactive)";
    }
}

/* shown, never trusted: what the requester says its program is */
static void plain_text(const char *in, char *out, size_t max)
{
    size_t n = 0;
    for (; in && *in && n + 1 < max; in++) out[n++] = (*in < 32 || *in == 127 || *in == '"') ? '?' : *in;
    out[n] = 0;
}

static void handle_logon(int conn, const struct ucred *cred, const struct passwd *rpw, char **envp, int envc)
{
    const char *user = NULL, *type_str = NULL, *program = NULL;
    char *pass = NULL, name[40], reply[64], prog[160], acct[80], process[256];
    struct passwd *tpw = NULL;
    unsigned char status = 1;
    unsigned type = 2;
    int i, limited = 0, ok = 0;

    for (i = 0; i < envc; i++) {
        if (!strncmp(envp[i], "LOGON_USER=", 11)) user = envp[i] + 11;
        else if (!strncmp(envp[i], "LOGON_PASSWORD=", 15)) pass = envp[i] + 15;
        else if (!strncmp(envp[i], "LOGON_TYPE=", 11)) type_str = envp[i] + 11;
        else if (!strncmp(envp[i], "LOGON_PROGRAM=", 14)) program = envp[i] + 14;
    }
    if (type_str) type = (unsigned)strtoul(type_str, NULL, 10);
    plain_text(program ? program : "-", prog, sizeof(prog));
    plain_text(user && plain_name(user) ? user : "(a bad name)", acct, sizeof(acct));
    snprintf(process, sizeof(process), "LogonUser by %s, %s (pid %d)", rpw->pw_name, prog, (int)cred->pid);
    sweep_tickets();
    if ((limited = logon_rate_limited(cred->uid, 0)))
        logmsg("logon: %s is refused for now (too many failures)", rpw->pw_name);
#ifndef SG_MUTANT_LOGON_NO_PASSWORD_CHECK
    else if (user && pass && plain_name(user) && (tpw = getpwnam(user)) && tpw->pw_uid != 0 &&
             strcmp(tpw->pw_name, g_system_user) && check_password_as(user, pass, 1))
#else
    else if (user && plain_name(user) && (tpw = getpwnam(user)))
#endif
        ok = 1;
    if (pass) explicit_bzero(pass, strlen(pass));

    if (ok && !make_ticket(tpw->pw_uid, cred->uid, type, name, sizeof(name))) {
        const char *st[5] = { acct, computer_name(), logon_type_text(type), process, "-" };
        status = 0;
        logmsg("logon: %s logged on %s (type %u, %s)", rpw->pw_name, acct, type, prog);
        syslog(LOG_AUTHPRIV | LOG_NOTICE, "LogonUser: %s logged on as %s (type %u) from %s, pid %d",
               rpw->pw_name, acct, type, prog, (int)cred->pid);
#ifndef SG_MUTANT_LOGON_NO_AUDIT
        audit(4624, 1, 12544, st, 5);
#endif
    } else if (ok) {
        status = 2;
        logmsg("logon: cannot write a ticket in %s: %s", g_ticket_dir, strerror(errno));
    } else {
        const char *st[6] = { acct, computer_name(), logon_type_text(type),
                              limited ? "Too many failed logons: try again later." : "Unknown user name or bad password.",
                              process, "-" };
        if (!limited) logon_rate_limited(cred->uid, 1);
        logmsg("logon: %s failed to log on %s (%s)", rpw->pw_name, acct, prog);
        syslog(LOG_AUTHPRIV | LOG_WARNING, "LogonUser: %s failed to log on as %s (type %u) from %s, pid %d%s",
               rpw->pw_name, acct, type, prog, (int)cred->pid, limited ? " (too many failures)" : "");
#ifndef SG_MUTANT_LOGON_NO_AUDIT
        audit(4625, 0, 12544, st, 6);
#endif
    }
    write_full(conn, &status, 1);
    if (!status) {
        int n = snprintf(reply, sizeof(reply), "TICKET %s\n", name);
        write_full(conn, reply, (size_t)n);
    }
}

/* ---- a program as another account (wine-sg 1711) -----------------------
 * "@launch": LAUNCH_TICKET, LAUNCH_CWD, then the program's arguments. The
 * ticket is the wineserver's (this account's, in the tickets directory):
 * which account, for which requester, until when; taken once. The monitor
 * starts the program as that account. */
static void handle_launch(int conn, const struct ucred *cred, const struct passwd *rpw, char **envp, int envc,
                          char **argv, int argc)
{
    const char *ticket = NULL, *cwd = "";
    char path[512], buf[256], *p, blob[MAXBLOB];
    unsigned uid = ~0u, for_uid = ~0u, kind = 0;
    long long expires = 0;
    unsigned char status = 1, ok = 0;
    uint32_t marker = MONITOR_SPAWN, len = 0, u;
    struct stat st;
    ssize_t n;
    int fd, i;

    for (i = 0; i < envc; i++) {
        if (!strncmp(envp[i], "LAUNCH_TICKET=", 14)) ticket = envp[i] + 14;
        else if (!strncmp(envp[i], "LAUNCH_CWD=", 11)) cwd = envp[i] + 11;
    }
    if (!ticket || strlen(ticket) != 32 || strspn(ticket, "0123456789abcdef") != 32 || argc < 1) goto done;
    snprintf(path, sizeof(path), "%s/%s", g_ticket_dir, ticket);
    if ((fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)) < 0) goto done;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || (st.st_mode & 077) || (st.st_uid != geteuid() && st.st_uid != 0) ||
        (n = read(fd, buf, sizeof(buf) - 1)) <= 0) { close(fd); goto done; }
    close(fd);
    buf[n] = 0;
    for (p = buf; p && *p; p = strchr(p, '\n') ? strchr(p, '\n') + 1 : NULL) {
        if (!strncmp(p, "kind=launch\n", 12)) kind = 1;
        else if (!strncmp(p, "uid=", 4)) uid = (unsigned)strtoul(p + 4, NULL, 10);
        else if (!strncmp(p, "for=", 4)) for_uid = (unsigned)strtoul(p + 4, NULL, 10);
        else if (!strncmp(p, "expires=", 8)) expires = strtoll(p + 8, NULL, 10);
    }
#ifndef SG_MUTANT_LAUNCH_ANY_REQUESTER
    if (!kind || for_uid != cred->uid) goto done;
#else
    if (!kind) goto done;
#endif
    unlink(path);
    if (expires < (long long)time(NULL)) goto done;

    /* to the monitor: the directory, the ticket, the requester's compositor
     * (for a display on its screen) and uid, the arguments */
    {
        struct surface sf;
        memset(&sf, 0, sizeof(sf));
        if (!find_surface(cred->uid, &sf)) sf.control[0] = 0;
        n = snprintf(blob, sizeof(blob), "%s%c%s%c%s%c%u%c", cwd, 0, ticket, 0, sf.control, 0, (unsigned)cred->uid, 0);
    }
    if (n < 0 || (size_t)n >= sizeof(blob)) goto done;
    len = (uint32_t)n;
    for (i = 0; i < argc; i++) {
        size_t a = strlen(argv[i]) + 1;
        if (len + a > sizeof(blob)) goto done;
        memcpy(blob + len, argv[i], a);
        len += (uint32_t)a;
    }
    u = uid;
    if (write_full(g_monitor, &marker, sizeof(marker)) || write_full(g_monitor, &u, sizeof(u)) ||
        write_full(g_monitor, &len, sizeof(len)) || write_full(g_monitor, blob, len) || read_full(g_monitor, &ok, 1))
        goto done;
    if (ok) {
        char prog[160], who[64], as[64];
        struct passwd *tpw;
        /* getpwuid's answer is overwritten by the next call: the
         * requester's name first */
        snprintf(who, sizeof(who), "%s", rpw->pw_name);
        tpw = getpwuid(uid);
        snprintf(as, sizeof(as), "%s", tpw ? tpw->pw_name : "?");
        plain_text(argv[0], prog, sizeof(prog));
        status = 0;
        logmsg("launch: %s started %s as %s", who, prog, as);
        syslog(LOG_AUTHPRIV | LOG_NOTICE, "Run as: %s started %s as %s", who, prog, as);
    } else logmsg("launch: refused for %s (uid %u)", rpw->pw_name, uid);
done:
    if (status) logmsg("launch: %s's request refused", rpw->pw_name);
    write_full(conn, &status, 1);
}

/* ---- consent -----------------------------------------------------------
 * Consent runs on the compositor's secure surface -- the same isolation the
 * lock screen uses (ADR 0009): the compositor's SECURE mode shows and sends
 * input to privileged clients only, so nothing in the requester's session can
 * see the prompt, click it or type into it. The prompt is sg-consent.exe on its
 * own X server on the privileged socket, started by SG_CONSENT_UI
 * (lib/sg-consent-ui). An administrator gets Yes/No; anyone else must give an
 * administrator's name and password, which the monitor checks against PAM.
 *
 * Everything fails closed: no compositor, a compositor not run by the
 * requester, a locked machine, a UI that dies or says nothing in time -- all
 * deny. SG_BROKER_TEST substitutes a scripted decision so the trust logic can
 * be gated headlessly (sg-elevate-check).
 *
 * Returns 1 to allow, 0 to deny. Fills who[] with the human who authorised.
 */
static const char *g_seat_dir = "/run/stained-glass-seat/seat0";
static const char *g_consent_ui = "/usr/lib/stained-glass/sg-consent-ui";


static int surface_connect(const struct surface *sf)
{
    struct sockaddr_un addr;
    int fd;
    memset(&addr, 0, sizeof(addr)); addr.sun_family = AF_UNIX;
    if ((size_t)snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", sf->control) >= sizeof(addr.sun_path)) return -1;
    if ((fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0)) < 0) return -1;
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) { close(fd); return -1; }
    return fd;
}

static int surface_command(const struct surface *sf, const char *cmd, char *reply, size_t max)
{
    int fd = surface_connect(sf);
    ssize_t n;
    if (fd < 0) return -1;
    write_full(fd, cmd, strlen(cmd));
    n = read(fd, reply, max - 1);
    close(fd);
    if (n <= 0) return -1;
    reply[n] = 0;
    reply[strcspn(reply, "\r\n")] = 0;
    return 0;
}

/* As surface_command, with a descriptor alongside (SCM_RIGHTS): the
 * compositor's "SHADOW" takes a connection that way. The descriptor is
 * closed here whatever happens. */
static int surface_command_fd(const struct surface *sf, const char *cmd, int pass, char *reply, size_t max)
{
    char cbuf[CMSG_SPACE(sizeof(int))];
    struct iovec iov = { .iov_base = (void *)cmd, .iov_len = strlen(cmd) };
    struct msghdr mh = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = cbuf, .msg_controllen = sizeof(cbuf) };
    struct cmsghdr *cm;
    int fd = surface_connect(sf);
    ssize_t n;

    if (fd < 0) { close(pass); return -1; }
    memset(cbuf, 0, sizeof(cbuf));
    cm = CMSG_FIRSTHDR(&mh);
    cm->cmsg_level = SOL_SOCKET;
    cm->cmsg_type = SCM_RIGHTS;
    cm->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(cm), &pass, sizeof(int));
    n = sendmsg(fd, &mh, MSG_NOSIGNAL);
    close(pass);
    if (n < 0 || (n = read(fd, reply, max - 1)) <= 0) { close(fd); return -1; }
    close(fd);
    reply[n] = 0;
    reply[strcspn(reply, "\r\n")] = 0;
    return 0;
}

/* The requester's own compositor: <seat>/<uid>/control.sock, served -- by
 * SO_PEERCRED -- by the requester's uid. Anyone in sgwine can make a directory
 * in the seat dir, so the path alone proves nothing. The gate names the
 * sockets directly (SG_BROKER_CONTROL/SG_BROKER_PRIV); the peer check holds
 * either way. */
static int find_surface_in(uid_t uid, struct surface *sf, int console_only)
{
    const char *c = getenv("SG_BROKER_CONTROL"), *pv = getenv("SG_BROKER_PRIV");
    struct ucred cred; socklen_t clen = sizeof(cred);
    int fd, ok;

    if (c && pv) {
        snprintf(sf->control, sizeof(sf->control), "%s", c);
        snprintf(sf->priv, sizeof(sf->priv), "%s", pv);
        fd = surface_connect(sf);
    } else {
        /* The console seat, then the user's Remote Desktop seat
         * (<seat root>/rdp-<uid>, made by sg-rdp-authd's monitor). */
        char root[200], seats[2][260];
        const char *slash = strrchr(g_seat_dir, '/');
        int i;
        snprintf(root, sizeof(root), "%.*s", slash ? (int)(slash - g_seat_dir) : 1, slash ? g_seat_dir : ".");
        snprintf(seats[0], sizeof(seats[0]), "%s", g_seat_dir);
        snprintf(seats[1], sizeof(seats[1]), "%s/rdp-%u", root, (unsigned)uid);
        for (fd = -1, i = 0; i < (console_only ? 1 : 2) && fd < 0; i++) {
            if ((size_t)snprintf(sf->control, sizeof(sf->control), "%s/%u/control.sock", seats[i], (unsigned)uid) >= sizeof(sf->control) ||
                (size_t)snprintf(sf->priv, sizeof(sf->priv), "%s/%u/priv.sock", seats[i], (unsigned)uid) >= sizeof(sf->priv))
                return 0;
            fd = surface_connect(sf);
        }
    }
    if (fd < 0) { logmsg("consent: no compositor for uid %u", (unsigned)uid); return 0; }
    ok = !getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &clen) && cred.uid == uid;
    {
        /* a well-behaved client: ask something, read the answer, then hang up */
        char r[64];
        if (write_full(fd, "STATUS\n", 7) || read(fd, r, sizeof(r)) <= 0) ok = 0;
    }
    close(fd);
    if (!ok) logmsg("consent: %s is not the requester's compositor", sf->control);
    return ok;
}

static int find_surface(uid_t uid, struct surface *sf)
{
    return find_surface_in(uid, sf, 0);
}

/* The person's copies of what this account cannot read (i1099): the
 * program's and the document's, made before the prompt -- so that the prompt
 * checks the signature of the very file that then runs -- each a folder of
 * its own, the copy in it, its Windows path, and the request's name for the
 * file it stands for. */
struct staged {
    char dir[2][PATH_MAX], file[2][PATH_MAX], win[2][PATH_MAX + 4];
    const char *of[2];
    int arg[2];
};

static void unstage(struct staged *st)
{
    int i;
    for (i = 0; i < 2; i++) if (st->file[i][0]) { unlink(st->file[i]); rmdir(st->dir[i]); st->file[i][0] = 0; }
}

/* What the prompt shows as the program: sg-describe.h */

struct consent_ui { pid_t pid; int to, from; };

/* Where the requesting window is (i1631): sg-elevate's SG_REQUEST_WINDOW, "x y" -- its centre in
 * ten-thousandths of the requester's screen -- for the prompt to go on that window's display, as
 * Windows' consent prompt does. Only where the prompt goes; this request's, or empty. */
static char g_request_window[16];

static void request_window(char **envp, int envc)
{
    int i, x, y, used = 0;
    g_request_window[0] = 0;
    for (i = 0; i < envc; i++) {
        if (strncmp(envp[i], "SG_REQUEST_WINDOW=", 18)) continue;
        if (sscanf(envp[i] + 18, "%5d %5d%n", &x, &y, &used) == 2 && !envp[i][18 + used] &&
            x >= 0 && x <= 10000 && y >= 0 && y <= 10000)
            snprintf(g_request_window, sizeof(g_request_window), "%d %d", x, y);
    }
}

static int consent_ui_start(struct consent_ui *ui, const struct surface *sf, const char *mode,
                            const char *requester, const char *program, const struct staged *st)
{
    int up[2], down[2];
    if (pipe2(up, O_CLOEXEC) < 0) return -1;
    if (pipe2(down, O_CLOEXEC) < 0) { close(up[0]); close(up[1]); return -1; }
    if ((ui->pid = fork()) < 0) return -1;
    if (!ui->pid) {
        dup2(down[0], 0); dup2(up[1], 1);
        setsid();   /* its own process group, so teardown takes Xwayland too */
        signal(SIGCHLD, SIG_DFL);
        setenv("SG_LOCK_PRIV", sf->priv, 1);
        /* the compositor's control socket: the prompt tells it where its windows
         * are, for the dimmed picture of the desktop round them (GitHub #37) */
        setenv("SG_LOCK_CONTROL", sf->control, 1);
#ifndef SG_MUTANT_BROKER_DROPS_WINDOW
        if (g_request_window[0] && (!strcmp(mode, "admin") || !strcmp(mode, "cred")))
            setenv("SG_CONSENT_WINDOW", g_request_window, 1);
        else
#endif
            unsetenv("SG_CONSENT_WINDOW");
        /* i1099 (c): the copies this account made of what it cannot read, for
         * the prompt to check the signature of: SG_CONSENT_COPYn (the copy) for
         * SG_CONSENT_COPYn_OF (the name in the command). Only the broker's. */
        {
            int i;
            for (i = 0; i < 2; i++) {
                char k[32], ko[32];
                snprintf(k, sizeof(k), "SG_CONSENT_COPY%d", i + 1);
                snprintf(ko, sizeof(ko), "SG_CONSENT_COPY%d_OF", i + 1);
#ifndef SG_MUTANT_CONSENT_NO_COPY
                if (st && st->file[i][0] && st->of[i]) { setenv(k, st->win[i], 1); setenv(ko, st->of[i], 1); }
                else
#endif
                { unsetenv(k); unsetenv(ko); }
            }
        }
        /* Arguments go as positional parameters, never into the command text:
         * the program name is the requester's. */
        {
            char cmd[1024];
            snprintf(cmd, sizeof(cmd), "exec %s \"$@\"", g_consent_ui);
            execl("/bin/sh", "sh", "-c", cmd, "sg-consent-ui", mode, requester, program, (char *)NULL);
        }
        _exit(127);
    }
    close(up[1]); close(down[0]);
    ui->from = up[0];
    ui->to = down[1];
    return 0;
}

static void consent_ui_stop(struct consent_ui *ui)
{
    int i;
    if (ui->pid <= 0) return;
    write_full(ui->to, "DONE\n", 5);
    close(ui->to); close(ui->from);
    /* SIGCHLD is ignored, so children reap themselves: kill(pid, 0) failing
     * means it has gone. */
    for (i = 0; i < 20 && kill(ui->pid, 0) == 0; i++) usleep(100000);
    kill(-ui->pid, SIGTERM);
    usleep(200000);
    kill(-ui->pid, SIGKILL);
    ui->pid = 0;
}

/* One line from the UI, waiting no later than deadline. -1 on EOF/timeout. */
static int consent_read_line(int fd, char *buf, size_t max, time_t deadline)
{
    size_t i = 0;
    while (i < max - 1) {
        struct pollfd pfd = { fd, POLLIN, 0 };
        time_t left = deadline - time(NULL);
        char c; ssize_t n;
        if (left <= 0) return -1;
        if (poll(&pfd, 1, (int)(left * 1000)) <= 0) { if (errno == EINTR) continue; return -1; }
        n = read(fd, &c, 1);
        if (n <= 0) { if (n < 0 && errno == EINTR) continue; return -1; }
        if (c == '\n') break;
        if (c != '\r') buf[i++] = c;
    }
    buf[i] = 0;
    return 0;
}

static int obtain_consent(int requester_admin, const char *requester, uid_t uid, char **argv,
                          char *who, size_t wholen, struct surface *used, const struct staged *st)
{
    const char *test = getenv("SG_BROKER_TEST");
    const char *env;
    struct surface sf;
    struct consent_ui ui = { 0, -1, -1 };
    char reply[64], program[256], line[1024];
    int timeout = 120, attempts = 0, allowed = 0;
    time_t deadline;

    if (test) {
        if (requester_admin) {
            const char *d = getenv("SG_BROKER_TEST_CONSENT");
            snprintf(who, wholen, "%s", requester);
            return d && (!strcmp(d, "yes") || !strcmp(d, "y"));
        } else {
            const char *u = getenv("SG_BROKER_TEST_ADMIN_USER");
            const char *p = getenv("SG_BROKER_TEST_ADMIN_PASS");
            if (!u || !p) return 0;
            if (!is_admin_name(u) || !check_password(u, p)) {
                const char *st[6] = { u, computer_name(), "2 (Interactive)", "Unknown user name or bad password.",
                                      BROKER_PROCESS, "-" };
                logmsg("credential prompt: %s refused", u);
                audit(4625, 0, 12544, st, 6);
                return 0;
            }
            snprintf(who, wholen, "%s", u);
            return 1;
        }
    }

    if ((env = getenv("SG_CONSENT_TIMEOUT")) && atoi(env) > 0) timeout = atoi(env);
    if (!find_surface(uid, &sf)) { logmsg("consent: no secure surface for %s; refusing", requester); return 0; }
    *used = sf;   /* the elevated program's display goes to the same compositor */
    if (surface_command(&sf, "SECURE\n", reply, sizeof(reply)) || strcmp(reply, "OK secure")) {
        logmsg("consent: the compositor refused SECURE (%s); refusing", reply);
        return 0;
    }
    describe_program(argv, program, sizeof(program));
    if (consent_ui_start(&ui, &sf, requester_admin ? "admin" : "cred", requester, program, st) < 0) {
        logmsg("consent: cannot start the prompt; refusing");
        goto out;
    }

    deadline = time(NULL) + timeout;
    while (consent_read_line(ui.from, line, sizeof(line), deadline) == 0) {
        if (requester_admin && !strcmp(line, "ALLOW")) {
            snprintf(who, wholen, "%s", requester);
            allowed = 1;
            break;
        }
        if (!requester_admin && !strncmp(line, "CRED ", 5)) {
            char *user = line + 5, *pass = strchr(user, '\t');
            int ok = 0;
            if (pass && (size_t)(pass - user) < wholen) {
                *pass++ = 0;
                /* Both checks, whatever the first says: a quick "not an
                 * administrator" would tell a guesser which names to try. */
                ok = check_password(user, pass);
                ok = is_admin_name(user) && ok;
            }
            if (ok) memcpy(who, user, strlen(user) + 1);   /* fits: checked above */
            else {
                /* 4625: the typed account failed to log on (the password never leaves) */
                const char *st[6] = { pass ? user : "", computer_name(), "2 (Interactive)",
                                      "Unknown user name or bad password.", BROKER_PROCESS, "-" };
                audit(4625, 0, 12544, st, 6);
            }
            explicit_bzero(line, sizeof(line));
            if (ok) {
                allowed = 1;
                break;
            }
            logmsg("consent: credentials refused for %s (attempt %d)", requester, attempts + 1);
            if (++attempts >= 3) break;
            {
                static const char msg[] = "FAILURE The user name or password is incorrect.\n";
                write_full(ui.to, msg, sizeof(msg) - 1);
            }
            continue;
        }
        if (!strcmp(line, "DENY")) { logmsg("consent: declined"); break; }
        /* Anything else is a protocol violation: stop. */
        explicit_bzero(line, sizeof(line));
        logmsg("consent: unexpected reply from the prompt; refusing");
        break;
    }
    if (!allowed && time(NULL) >= deadline) logmsg("consent: no answer in %ds; refusing", timeout);
    explicit_bzero(line, sizeof(line));

out:
    consent_ui_stop(&ui);
    if (surface_command(&sf, "RELEASE\n", reply, sizeof(reply)))
        logmsg("consent: RELEASE failed; the compositor keeps its state");
    return allowed;
}

/* ---- console shadow consent (E1 pattern A) ------------------------------
 * Over Remote Desktop an administrator asks to view -- or view and control --
 * another user's session where it is, at the console. sg-rdp-authd's root
 * monitor has checked who asks; the person at the console answers here, on
 * their compositor's secure surface, where nothing in their session can
 * answer for them: "<requester> wants to view your session remotely" (Yes /
 * No, No focused; Escape, closing or 30 s of silence say no). Only the
 * console seat: a Remote Desktop session has nobody in front of it.
 * Returns 1 for yes. */
static int obtain_shadow_consent(const char *requester, uid_t target, const char *mode)
{
    const char *test = getenv("SG_BROKER_TEST"), *env;
    struct surface sf;
    struct consent_ui ui = { 0, -1, -1 };
    char reply[64], line[256];
    int timeout = 30, allowed = 0;
    time_t deadline;

    if (test) {
        const char *d = getenv("SG_BROKER_TEST_CONSENT");
        return d && (!strcmp(d, "yes") || !strcmp(d, "y"));
    }
    if ((env = getenv("SG_SHADOW_CONSENT_TIMEOUT")) && atoi(env) > 0) timeout = atoi(env);
    if (!find_surface_in(target, &sf, 1)) { logmsg("shadow: uid %u has no console session; refusing", (unsigned)target); return 0; }
    if (surface_command(&sf, "SECURE\n", reply, sizeof(reply)) || strcmp(reply, "OK secure")) {
        /* a locked console, say: nobody there to ask */
        logmsg("shadow: the compositor refused SECURE (%s); refusing", reply);
        return 0;
    }
    if (consent_ui_start(&ui, &sf, "shadow", requester, mode, NULL) < 0) {
        logmsg("shadow: cannot start the prompt; refusing");
        goto out;
    }
    deadline = time(NULL) + timeout;
    if (consent_read_line(ui.from, line, sizeof(line), deadline) == 0) {
        if (!strcmp(line, "ALLOW")) allowed = 1;
        else if (!strcmp(line, "DENY")) logmsg("shadow: declined at the console");
        else logmsg("shadow: unexpected reply from the prompt; refusing");
    } else logmsg("shadow: no answer at the console in %ds; refusing", timeout);
out:
    consent_ui_stop(&ui);
    if (surface_command(&sf, "RELEASE\n", reply, sizeof(reply)))
        logmsg("shadow: RELEASE failed; the compositor keeps its state");
    return allowed;
}

/* Screen sharing's remote control (xdg-desktop-portal-sg): the person at the
 * console says whether a program may use their keyboard and pointer, on the
 * secure surface -- where no program in the session can see, click or type,
 * so the program asking cannot answer for them. */
static int obtain_capture_consent(uid_t uid, const char *app, const char *mode)
{
    const char *test = getenv("SG_BROKER_TEST"), *env;
    struct surface sf;
    struct consent_ui ui = { 0, -1, -1 };
    char reply[64], line[256];
    int timeout = 60, allowed = 0;
    time_t deadline;

    if (test) {
        const char *d = getenv("SG_BROKER_TEST_CONSENT");
        return d && (!strcmp(d, "yes") || !strcmp(d, "y"));
    }
    if ((env = getenv("SG_CAPTURE_CONSENT_TIMEOUT")) && atoi(env) > 0) timeout = atoi(env);
    if (!find_surface_in(uid, &sf, 1)) { logmsg("capture: uid %u has no console session; refusing", (unsigned)uid); return 0; }
    if (surface_command(&sf, "SECURE\n", reply, sizeof(reply)) || strcmp(reply, "OK secure")) {
        logmsg("capture: the compositor refused SECURE (%s); refusing", reply);
        return 0;
    }
    if (consent_ui_start(&ui, &sf, "capture", app, mode, NULL) < 0) {
        logmsg("capture: cannot start the prompt; refusing");
        goto out;
    }
    deadline = time(NULL) + timeout;
    if (consent_read_line(ui.from, line, sizeof(line), deadline) == 0) {
        if (!strcmp(line, "ALLOW")) allowed = 1;
        else if (!strcmp(line, "DENY")) logmsg("capture: declined");
        else logmsg("capture: unexpected reply from the prompt; refusing");
    } else logmsg("capture: no answer in %ds; refusing", timeout);
out:
    consent_ui_stop(&ui);
    if (surface_command(&sf, "RELEASE\n", reply, sizeof(reply)))
        logmsg("capture: RELEASE failed; the compositor keeps its state");
    return allowed;
}

/* The requester's name as the prompt will show it: an account name, nothing
 * else (it comes from a root process, but the prompt is no place to find
 * out otherwise). */
static int plain_name(const char *s)
{
    if (!*s || strlen(s) > 64) return 0;
    for (; *s; s++)
        if (!((*s >= 'a' && *s <= 'z') || (*s >= 'A' && *s <= 'Z') || (*s >= '0' && *s <= '9') || strchr("-_.", *s)))
            return 0;
    return 1;
}

/* ---- launching the elevated program as SYSTEM --------------------------
 * On a display of its own (ADR 0012, B56): sg-elevated-run starts an X server
 * as this account, hands it to the requester's compositor -- the one the
 * consent prompt was shown on -- and runs the program there. Never on the
 * session's display: any program in the session could type into it or read
 * it there. Without a compositor (the headless trust gate, SG_BROKER_TEST)
 * the program runs with no display at all. */

/* Starts the elevated program. The child this forks answers the requester
 * itself, on CONN: "launched" (0), then -- when the program has ended -- its
 * exit status as four bytes, so the requester's process ends when the
 * elevated one does and with its code, as a process started elevated does on
 * Windows. An installer run as an administrator (msiexec for Edge) was
 * otherwise "done" at once: its caller went on, deleted the package, and the
 * installer found no file. The program itself does not get CONN. Returns FALSE
 * if nothing could be started (the caller answers then). */
/* A debug request's channel list (WINEDEBUG): letters, digits and + - _ , only
 * -- a list of channels to trace, nothing Wine could read as more. */
/* A locale name (en_US.UTF-8, de_DE@euro, C.UTF-8): letters, digits and
 * _ . - @ only, as the requester's LANG may be passed on */
static int locale_ok(const char *v)
{
    size_t n = strlen(v);
    if (!n || n > 64) return 0;
    for (; *v; v++)
        if (!((*v >= 'a' && *v <= 'z') || (*v >= 'A' && *v <= 'Z') || (*v >= '0' && *v <= '9') ||
              *v == '_' || *v == '.' || *v == '-' || *v == '@')) return 0;
    return 1;
}

static int debug_channels_ok(const char *v)
{
    size_t n = strlen(v);
    if (!n || n > 512) return 0;
    for (; *v; v++)
        if (!((*v >= 'a' && *v <= 'z') || (*v >= 'A' && *v <= 'Z') || (*v >= '0' && *v <= '9') ||
              *v == '+' || *v == '-' || *v == '_' || *v == ',')) return 0;
    return 1;
}

/* The request's length, and the descriptors sent with it: the first two
 * (standard error of a debug request, the program of an elevation request:
 * sg-elevate names which is which), or -1 -- and a third, the document the
 * program opens (SG_REQUEST_DOC). Anything else sent along is closed. */
static int read_request_len(int conn, uint32_t *len, int *errfd, int *second, int *third)
{
    union { struct cmsghdr h; char buf[CMSG_SPACE(4 * sizeof(int))]; } c;
    struct iovec iov = { len, sizeof(*len) };
    struct msghdr msg;
    struct cmsghdr *h;
    ssize_t n;

    *errfd = *second = *third = -1;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov; msg.msg_iovlen = 1;
    msg.msg_control = c.buf; msg.msg_controllen = sizeof(c.buf);
    while ((n = recvmsg(conn, &msg, MSG_CMSG_CLOEXEC)) < 0 && errno == EINTR) ;
    if (n <= 0) return -1;
    for (h = CMSG_FIRSTHDR(&msg); h; h = CMSG_NXTHDR(&msg, h)) {
        if (h->cmsg_level == SOL_SOCKET && h->cmsg_type == SCM_RIGHTS) {
            int fds[4], i, k = (int)((h->cmsg_len - CMSG_LEN(0)) / sizeof(int));
            if (k > 4) k = 4;
            memcpy(fds, CMSG_DATA(h), k * sizeof(int));
            for (i = 0; i < k; i++) {
                if (*errfd < 0) *errfd = fds[i];
                else if (*second < 0) *second = fds[i];
                else if (*third < 0) *third = fds[i];
                else close(fds[i]);
            }
        }
    }
    if ((size_t)n < sizeof(*len) && read_full(conn, (char *)len + n, sizeof(*len) - (size_t)n)) return -1;
    return 0;
}

/* Which descriptor sent with a request is which: standard error (a debug
 * request's), the program (SG_REQUEST_IMAGE, i1099) and the document it opens
 * (SG_REQUEST_DOC, i1099 b), each when sent, in that order; the last two are
 * named by their place. Anything else is closed. */
static void request_fds(char **envp, int envc, int *errfd, int *second, int *third, int *image, int *doc)
{
    int i, which = -1, which_doc = -1, fds[3] = { *errfd, *second, *third };
    for (i = 0; i < envc; i++) {
        if (!strncmp(envp[i], "SG_REQUEST_IMAGE=", 17) && (envp[i][17] == '0' || envp[i][17] == '1') && !envp[i][18])
            which = envp[i][17] - '0';
        if (!strncmp(envp[i], "SG_REQUEST_DOC=", 15) && envp[i][15] >= '0' && envp[i][15] <= '2' && !envp[i][16])
            which_doc = envp[i][15] - '0';
    }
    if (which_doc == which) which_doc = -1;
    *image = *doc = -1;
    if (which >= 0) { *image = fds[which]; fds[which] = -1; }
    if (which_doc >= 0) { *doc = fds[which_doc]; fds[which_doc] = -1; }
    /* standard error is only ever the first */
    *errfd = (which != 0 && which_doc != 0) ? fds[0] : -1;
    for (i = 0; i < 3; i++) if (fds[i] >= 0 && fds[i] != *errfd) close(fds[i]);
    *second = *third = -1;
}

/* The elevated program's exit status: from sg-elevated-run, which tells it on
 * SFD the moment the program itself ends (it waits on for what the program left
 * running, which holds the display); if SFD ends with nothing on it -- the
 * program ran without sg-elevated-run, or that could not start it -- from the
 * launched process PROG's own exit. */
static uint32_t program_code(int sfd, pid_t prog)
{
    uint32_t code;
    int st = 0;
#ifndef SG_MUTANT_EXIT_AT_TREE_END
    if (sfd >= 0 && !read_full(sfd, (char *)&code, sizeof(code))) { close(sfd); return code; }
#endif
    if (sfd >= 0) close(sfd);
    while (waitpid(prog, &st, 0) < 0 && errno == EINTR) ;
    return WIFEXITED(st) ? (uint32_t)WEXITSTATUS(st) : 128u + (uint32_t)WTERMSIG(st);
}

/* ---- i1099: a program the SYSTEM account cannot read (sg-imagepath.h) ---- */

/* The prefix an elevated program runs in: the machine's, always (i1153).
 * On Windows an elevated program runs against the one machine; here the
 * requester's WINEPREFIX was honoured, so a requester could name a prefix of
 * its own (marked shared, open to the SYSTEM account: wine-sg 0001 admits
 * anyone who can open it), whose C:\Windows\System32\cmd.exe -- and whose
 * registry, DLL overrides and wineserver -- were its own, while the prompt
 * showed a system path. */
static const char *request_prefix(char **envp)
{
#ifdef SG_MUTANT_BROKER_REQUESTER_PREFIX
    for (; *envp; envp++)
        if (!strncmp(*envp, "WINEPREFIX=", 11) && (*envp)[11]) return *envp + 11;
#endif
    (void)envp;
    return g_launch_prefix;
}

/* ---- i1153: the program the prompt shows is the file that runs --------- */

/* The prefix the requester named, or NULL (sg-elevate's default then: the
 * machine's) */
static const char *requested_prefix(char **envp)
{
    for (; *envp; envp++)
        if (!strncmp(*envp, "WINEPREFIX=", 11) && (*envp)[11]) return *envp + 11;
    return NULL;
}

static int same_dir(const char *a, const char *b)
{
    struct stat x, y;
    return !stat(a, &x) && !stat(b, &y) && x.st_dev == y.st_dev && x.st_ino == y.st_ino;
}

/* "X:\..." (or \\?\X:\...): what sg_image_unix_path looks up */
static int drive_path(const char *w)
{
    if (!strncmp(w, "\\\\?\\", 4)) w += 4;
    return ((w[0] | 0x20) >= 'a' && (w[0] | 0x20) <= 'z') && w[1] == ':' && (w[2] == '\\' || w[2] == '/');
}

/* An absolute Unix path as a Windows path: on C: when it is in the machine
 * prefix's drive_c (as Wine names it), else on Z: (the machine prefix's Z: is
 * the root). 0 if it cannot be written as one. */
static int z_path(const char *unix_path, char *out, size_t n)
{
    char target[8], zlink[PATH_MAX + 32], drive_c[PATH_MAX];
    ssize_t k;
    size_t i, cl;

    snprintf(zlink, sizeof(zlink), "%s/dosdevices/z:", g_launch_prefix);
    if ((k = readlink(zlink, target, sizeof(target) - 1)) != 1 || target[0] != '/') return 0;
    if (unix_path[0] != '/' || strchr(unix_path, '\\')) return 0;
    snprintf(zlink, sizeof(zlink), "%s/drive_c", g_launch_prefix);
    if (realpath(zlink, drive_c) && (cl = strlen(drive_c)) > 1 && !strncmp(unix_path, drive_c, cl) &&
        unix_path[cl] == '/') {
        if ((size_t)snprintf(out, n, "C:%s", unix_path + cl) >= n) return 0;
    } else if ((size_t)snprintf(out, n, "Z:%s", unix_path) >= n) return 0;
    for (i = 0; out[i]; i++) if (out[i] == '/') out[i] = '\\';
    return 1;
}

/* A bare or relative program name, as Windows' CreateProcess finds it: the
 * current folder (for a name with a folder in it, only there), then System32
 * and the Windows folder, as written and with .exe -- in the machine's prefix.
 * Found: the full name, for the prompt to show and Wine to run (with a bare
 * name the prompt showed "regedit" while Wine took regedit.exe from the
 * requester's folder first). */
static int full_program_name(const char *name, const char *cwd, char *out, size_t n)
{
    char dirs[3][PATH_MAX + 8], win[PATH_MAX * 2], path[4096];
    const char *last = name, *s;
    int nd = 0, d, e, denied;
    struct stat st;

    for (s = name; *s; s++) if (*s == '\\' || *s == '/') last = s + 1;
    if (!*last) return 0;
    if (cwd && z_path(cwd, dirs[nd], sizeof(dirs[nd]))) nd++;
    if (last == name) {
        strcpy(dirs[nd++], "C:\\windows\\system32");
        strcpy(dirs[nd++], "C:\\windows");
    }
    for (d = 0; d < nd; d++)
        for (e = 0; e < (strchr(last, '.') ? 1 : 2); e++) {
            size_t dl = strlen(dirs[d]);
            if ((size_t)snprintf(win, sizeof(win), "%s%s%s%s", dirs[d], dl && dirs[d][dl - 1] == '\\' ? "" : "\\",
                                 name, e ? ".exe" : "") >= sizeof(win)) continue;
            if (!sg_image_unix_path(g_launch_prefix, win, path, sizeof(path), &denied) || denied) continue;
            if (stat(path, &st) < 0 || !S_ISREG(st.st_mode)) continue;
            if ((size_t)snprintf(out, n, "%s", win) >= n) return 0;
            return 1;
        }
    return 0;
}

/* Before the prompt: the program as the file the machine's prefix runs.
 * A drive path in another prefix than the machine's is the file the
 * requester's own open file is (sg-elevate opened it there, as the person):
 * shown and run by its true name, on Z:. Nothing sent for it: refused, as
 * access denied. A bare or relative name gets its full name. 0: refused. */
/* The true name, as a Z: path, of the requester's open file FD (sg-elevate
 * opened it as the person): a regular file still there by that name, unless
 * the way to it is closed to this account. 0: none. */
static int true_name(int fd, char *out, size_t n)
{
    char kernel[PATH_MAX], link[64];
    struct stat st, by_name;
    ssize_t k;

    if (fd < 0 || fstat(fd, &st) < 0 || !S_ISREG(st.st_mode)) return 0;
    snprintf(link, sizeof(link), "/proc/self/fd/%d", fd);
    if ((k = readlink(link, kernel, sizeof(kernel) - 1)) <= 0) return 0;
    kernel[k] = 0;
    if (stat(kernel, &by_name) == 0 ? (by_name.st_dev != st.st_dev || by_name.st_ino != st.st_ino) : (errno != EACCES))
        return 0;
    return z_path(kernel, out, n);
}

static int pin_program(char **argv, int argc, char **envp, const char *cwd, int image, int doc)
{
    static char named[PATH_MAX * 2 + 8], doc_named[PATH_MAX * 2 + 8];
    char kernel[PATH_MAX], link[64];
    const char *req = requested_prefix(envp);
    struct stat st, by_name;
    ssize_t n;

    if (argc < 2 || strcmp(argv[0], "wine")) return 1;
#ifndef SG_MUTANT_BROKER_FOREIGN_AS_WRITTEN
    if (req && !same_dir(req, g_launch_prefix)) {
        /* the document it opens, named there: by its true name too */
        int d = sg_doc_arg(argv + 1, argc - 1);
        if (d && true_name(doc, doc_named, sizeof(doc_named))) {
            logmsg("%s is in another prefix (%s): shown and opened as %s", argv[d + 1], req, doc_named);
            argv[d + 1] = doc_named;
        }
    }
    if (drive_path(argv[1])) {
        if (!req || same_dir(req, g_launch_prefix)) return 1;
        if (image < 0 || fstat(image, &st) < 0 || !S_ISREG(st.st_mode)) {
            logmsg("%s is in another prefix (%s) and nothing was sent for it: refused", argv[1], req);
            return 0;
        }
        snprintf(link, sizeof(link), "/proc/self/fd/%d", image);
        if ((n = readlink(link, kernel, sizeof(kernel) - 1)) <= 0) return 0;
        kernel[n] = 0;
        /* the file must still be there by that name (not a deleted or
         * anonymous one), unless the way to it is closed to this account */
        if (stat(kernel, &by_name) == 0 ? (by_name.st_dev != st.st_dev || by_name.st_ino != st.st_ino)
                                         : (errno != EACCES)) {
            logmsg("%s in the prefix %s is not a file by its own name (%s): refused", argv[1], req, kernel);
            return 0;
        }
        if (!z_path(kernel, named, sizeof(named))) return 0;
        logmsg("%s is in another prefix (%s): shown and run as %s, in the machine's", argv[1], req, named);
        argv[1] = named;
        return 1;
    }
#else
    (void)req; (void)st; (void)by_name; (void)n; (void)kernel; (void)link; (void)image; (void)doc; (void)doc_named;
#endif
#ifndef SG_MUTANT_BROKER_BARE_NAME_AS_WRITTEN
    if (drive_path(argv[1]) || argv[1][0] == '\\' || argv[1][0] == '/') return 1;
    if (full_program_name(argv[1], cwd, named, sizeof(named))) argv[1] = named;
#else
    (void)cwd;
#endif
    return 1;
}

/* Where copies are run from: a folder of the SYSTEM account's own, under
 * folders nobody else may rename or replace things in. */
static const char *g_staging_root = "/var/lib/stained-glass/state/elevate";

enum image_state { IMAGE_READABLE, IMAGE_STAGE, IMAGE_DENIED };

/* Can the elevated program be read? The request's program (argv[1] of
 * "wine PROGRAM ...") by its name; else the requester's open file IMAGE,
 * when the kernel's own name for it is that program -- what the consent
 * prompt shows. IMAGE_DENIED: closed to this account and nothing to take
 * it from, so the request fails as access denied, before any prompt, as
 * Windows' CreateProcess would. A program that is not a drive path, or not
 * there, is left to Wine as before. */
static enum image_state check_image(char **argv, int argc, char **envp, int image)
{
    char path[4096], canon[PATH_MAX], kernel[PATH_MAX], link[64];
    int denied, fd;
    ssize_t n;
    struct stat st;

    if (argc < 2 || strcmp(argv[0], "wine")) return IMAGE_READABLE;
    if (!sg_image_unix_path(request_prefix(envp), argv[1], path, sizeof(path), &denied)) return IMAGE_READABLE;
#ifndef SG_MUTANT_BROKER_NO_IMAGE_CHECK
    if (!denied) {
        if ((fd = open(path, O_RDONLY | O_CLOEXEC | O_NOCTTY | O_NONBLOCK)) >= 0) { close(fd); return IMAGE_READABLE; }
        if (errno != EACCES && errno != EPERM) return IMAGE_READABLE;
    }
    if (image < 0 || fstat(image, &st) < 0 || !S_ISREG(st.st_mode)) return IMAGE_DENIED;
    snprintf(link, sizeof(link), "/proc/self/fd/%d", image);
    if ((n = readlink(link, kernel, sizeof(kernel) - 1)) <= 0) return IMAGE_DENIED;
    kernel[n] = 0;
    if (!sg_image_canonical(path, canon, sizeof(canon))) return IMAGE_DENIED;
    /* past a folder this account cannot open, the request's names are as
     * written; Windows names ignore case (the part before is the real one) */
#ifndef SG_MUTANT_BROKER_IMAGE_ANY_FILE
    if (strcasecmp(kernel, canon)) {
        logmsg("the program sent is %s, not the one asked for (%s): refused", kernel, canon);
        return IMAGE_DENIED;
    }
#endif
    return IMAGE_STAGE;
#else
    (void)denied; (void)fd; (void)n; (void)st; (void)canon; (void)kernel; (void)link; (void)image;
    return IMAGE_READABLE;
#endif
}

/* Copy IMAGE into a new folder of the staging root and point argv[1] at
 * the copy (as a Windows path on Z:). DIR gets the folder, FILE the copy. */
static int stage_image(char **argv, char **envp, int image, char *dir, size_t dn, char *file, size_t fn)
{
    static char winpath[PATH_MAX + 4];
    char kernel[PATH_MAX], link[64], buf[65536], zlink[PATH_MAX + 32], target[8];
    const char *name, *root = getenv("SG_ELEVATE_STAGING");
    struct stat st;
    off_t off = 0;
    ssize_t n;
    int out, i;

    if (!root || !*root) root = g_staging_root;
    /* Z: must be the root, for the copy's Windows path */
    snprintf(zlink, sizeof(zlink), "%s/dosdevices/z:", request_prefix(envp));
    if ((n = readlink(zlink, target, sizeof(target) - 1)) != 1 || target[0] != '/') return -1;
    snprintf(link, sizeof(link), "/proc/self/fd/%d", image);
    if ((n = readlink(link, kernel, sizeof(kernel) - 1)) <= 0) return -1;
    kernel[n] = 0;
    name = strrchr(kernel, '/') ? strrchr(kernel, '/') + 1 : kernel;
    if (!*name) return -1;
    if (mkdir(root, 0700) < 0 && errno != EEXIST) return -1;
    if (lstat(root, &st) < 0 || !S_ISDIR(st.st_mode) || st.st_uid != geteuid() || (st.st_mode & 077)) {
        logmsg("staging folder %s is not this account's alone", root);
        return -1;
    }
    if ((size_t)snprintf(dir, dn, "%s/XXXXXX", root) >= dn || !mkdtemp(dir)) return -1;
    if ((size_t)snprintf(file, fn, "%s/%s", dir, name) >= fn) { rmdir(dir); return -1; }
    if ((out = open(file, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0700)) < 0) { rmdir(dir); return -1; }
    while ((n = pread(image, buf, sizeof(buf), off)) > 0) {
        if (write_full(out, buf, (size_t)n)) { n = -1; break; }
        off += n;
    }
    if (close(out) < 0 || n < 0) { unlink(file); rmdir(dir); return -1; }
    snprintf(winpath, sizeof(winpath), "Z:%s", file);
    for (i = 0; winpath[i]; i++) if (winpath[i] == '/') winpath[i] = '\\';
    argv[1] = winpath;
    return 0;
}

/* The requester's few environment variables an elevated program keeps:
 * the requester's look (modes, accent), which sg-elevated-run checks value by
 * value before using, a plain locale name, and -- with a debug request's
 * standard error, ERRFD -- Wine's debug channels. The prefix is the
 * machine's, never the requester's (i1153): request_prefix(). */
static void request_env(char **envp, int errfd)
{
    for (; *envp; envp++) {
        static const char *ok[] = {
#ifdef SG_MUTANT_BROKER_REQUESTER_PREFIX
            "WINEPREFIX=",
#endif
            "SG_USER_APPS_LIGHT=", "SG_USER_SYSTEM_LIGHT=", "SG_USER_ACCENT=", NULL };
        int i;
        for (i = 0; ok[i]; i++)
            if (!strncmp(*envp, ok[i], strlen(ok[i]))) { putenv(*envp); break; }
        if (!strncmp(*envp, "LANG=", 5) && locale_ok(*envp + 5)) setenv("LANG", *envp + 5, 1);
        /* "Run with debugging": Wine's debug channels, when the request also
         * brought the requester's standard error to log into. The requester
         * could already write there; the program is one it chose itself. */
        if (errfd >= 0 && !strncmp(*envp, "WINEDEBUG=", 10) && debug_channels_ok(*envp + 10)) {
            putenv(*envp);
            dup2(errfd, 2);
        }
    }
#ifndef SG_MUTANT_BROKER_REQUESTER_PREFIX
    setenv("WINEPREFIX", g_launch_prefix, 1);
#endif
}

/* i1099 (b): the document a program opens (sg_doc_arg) -- msiexec's
 * package, regedit's .reg, the script of cmd or powershell -- closed to this
 * account: the person's open file DOC, when the kernel's own name for it is
 * the one the request names (and the prompt shows), is copied as the program
 * is (stage_image) and the copy opened. The argument's index, or 0: readable
 * by its name (as before), not one of those, or nothing usable -- the program
 * then fails its own way, as it did. */
static int check_doc(char **argv, int argc, int doc)
{
    char path[4096], canon[PATH_MAX], kernel[PATH_MAX], link[64];
    int d, denied, fd;
    ssize_t n;
    struct stat st;

    if (argc < 3 || strcmp(argv[0], "wine") || !(d = sg_doc_arg(argv + 1, argc - 1))) return 0;
    d++;
    if (!sg_image_unix_path(g_launch_prefix, argv[d], path, sizeof(path), &denied)) return 0;
#ifndef SG_MUTANT_BROKER_NO_DOC_CHECK
    if (!denied) {
        if ((fd = open(path, O_RDONLY | O_CLOEXEC | O_NOCTTY | O_NONBLOCK)) >= 0) { close(fd); return 0; }
        if (errno != EACCES && errno != EPERM) return 0;
    }
    if (doc < 0 || fstat(doc, &st) < 0 || !S_ISREG(st.st_mode)) return 0;
    snprintf(link, sizeof(link), "/proc/self/fd/%d", doc);
    if ((n = readlink(link, kernel, sizeof(kernel) - 1)) <= 0) return 0;
    kernel[n] = 0;
    if (!sg_image_canonical(path, canon, sizeof(canon))) return 0;
#ifndef SG_MUTANT_BROKER_DOC_ANY_FILE
    if (strcasecmp(kernel, canon)) {
        logmsg("the document sent is %s, not the one asked for (%s): not used", kernel, canon);
        return 0;
    }
#endif
    return d;
#else
    (void)denied; (void)fd; (void)n; (void)st; (void)canon; (void)kernel; (void)link; (void)doc;
    return 0;
#endif
}

/* Copy the document DOC as stage_image copies a program, and point
 * argv[D] at the copy. */
static int stage_doc(char **argv, int d, int doc, char *dir, size_t dn, char *file, size_t fn)
{
    static char winpath[PATH_MAX + 4];
    char *a[3] = { "wine", NULL, NULL }, *noenv[1] = { NULL };
    if (stage_image(a, noenv, doc, dir, dn, file, fn)) return -1;
    snprintf(winpath, sizeof(winpath), "%s", a[1]);
    argv[d] = winpath;
    return 0;
}

static int launch(char **argv, char **envp, const char *cwd, const char *system_user,
                  const struct surface *sf, uid_t requester_uid, int conn, int errfd,
                  const struct staged *st)
{
    struct passwd *pw = getpwnam(system_user);
    pid_t pid = fork(), prog;
    int sfd[2];
    if (pid < 0) return 0;
    if (pid) return 1;             /* parent: the broker keeps serving */

    setsid();
    signal(SIGCHLD, SIG_DFL);      /* the broker ignores it; this child waits */
    signal(SIGPIPE, SIG_IGN);
    /* i1099: the person's own copies (made before the prompt): run and opened */
    if (st->file[0][0]) logmsg("the program is closed to this account: running the person's copy %s", argv[1]);
    if (st->file[1][0]) logmsg("the document is closed to this account: opening the person's copy %s", argv[st->arg[1]]);
    {
        unsigned char launched = 0;
        write_full(conn, &launched, 1);
    }
    /* sfd: sg-elevated-run tells the program's own exit on it (program_code) */
    if (pipe2(sfd, O_CLOEXEC) < 0) sfd[0] = sfd[1] = -1;
    if ((prog = fork()) < 0) _exit(1);
    if (prog) {
        uint32_t code;
        if (sfd[1] >= 0) close(sfd[1]);
        code = program_code(sfd[0], prog);
        write_full(conn, &code, sizeof(code));
        close(conn);
        if (st->file[0][0] || st->file[1][0]) {
            /* the copy stays while what the program started may still read
             * it: until sg-elevated-run (it waits for them all) is gone */
            struct staged mine = *st;
            while (waitpid(prog, NULL, 0) < 0 && errno == EINTR) ;
            unstage(&mine);
        }
        _exit(0);
    }
    close(conn);
    if (sfd[0] >= 0) close(sfd[0]);
    /* the elevated programs' own control group, before anything of the
     * program runs */
    if (elevated_cgroup_enter() < 0) _exit(126);
    /* a clean environment: only what the client passed, plus the SYSTEM
     * account's own identity */
    clearenv();
    if (pw) {
        setenv("USER", pw->pw_name, 1);
        setenv("LOGNAME", pw->pw_name, 1);
        setenv("HOME", pw->pw_dir && pw->pw_dir[0] ? pw->pw_dir : "/var/lib/stained-glass", 1);
    }
    /* Fixed, never the requester's: root-owned directories only, Wine's included
     * (an elevated Windows program is started as "wine ...": B56 VM gate, exit 127). */
    setenv("PATH", "/opt/wine-sg/bin:/usr/local/bin:/usr/bin:/bin", 1);
    setenv("SG_IN_BROKER", "1", 1);   /* the elevated program must not re-broker */
    /* a language: with none, the elevated program ran in the "C" locale and
     * an installer could not make a file with a non-ASCII name (Go's MSI
     * failed with 1603). The requester's when it is a plain locale name. */
    setenv("LANG", "C.UTF-8", 1);
    /* Only a fixed set of environment variables from the requester are honoured.
     * The requester is not trusted: a hostile client could otherwise send
     * LD_PRELOAD, PATH or WINEDLLOVERRIDES and run its own code as the SYSTEM
     * account. Everything else is dropped. */
    /* Not the requester's DISPLAY, WAYLAND_DISPLAY, XAUTHORITY or runtime
     * directory: those are the session's, which an elevated program must not
     * use (and cannot: they are the requester's). */
    request_env(envp, errfd);
    if (errfd >= 0) close(errfd);
    if (cwd && cwd[0] && chdir(cwd) != 0) { if (chdir("/") != 0) {} }
    if (sf && sf->control[0]) {
        char uidbuf[16], *xargv[260];
        int i, n = 0;
        snprintf(uidbuf, sizeof(uidbuf), "%u", (unsigned)requester_uid);
        xargv[n++] = (char *)g_elevated_run;
        xargv[n++] = "--control"; xargv[n++] = (char *)sf->control;
        xargv[n++] = "--uid"; xargv[n++] = uidbuf;
        xargv[n++] = "--";
        for (i = 0; argv[i] && n < 259; i++) xargv[n++] = argv[i];
        xargv[n] = NULL;
        if (sfd[1] >= 0) {
            char fdbuf[16];
            int fd = dup(sfd[1]);   /* without close-on-exec, for sg-elevated-run */
            if (fd >= 0) { snprintf(fdbuf, sizeof(fdbuf), "%d", fd); setenv("SG_ELEVATED_STATUS_FD", fdbuf, 1); }
        }
        execv(g_elevated_run, xargv);
        _exit(127);
    }
    execvp(argv[0], argv);
    _exit(127);
}

int main(void)
{
    const char *sockpath = getenv("SG_BROKER_SOCK");
    const char *helper = getenv("SG_BROKER_PAMCHECK");
    const char *logpath = getenv("SG_BROKERD_LOG");
    const char *env;
    int sv[2], lfd; pid_t mon;
    struct sockaddr_un addr;

    if (!sockpath) sockpath = "/run/stained-glass-broker/broker.sock";
    if (!helper) helper = "/usr/libexec/stained-glass/sg-rdp-pamcheck";
    /* Elevation is asked for at this machine: no remote host for PAM (a name
     * there was looked up in DNS, 8 s per password check) */
    setenv("SG_PAMCHECK_RHOST", "", 1);

    /* Daemonise unless asked to stay in the foreground (systemd Type=simple,
     * and the gate, set SG_BROKER_FOREGROUND). Like wineserver, the parent
     * returns at once and the session continues without a held process. */
    if (!getenv("SG_BROKER_FOREGROUND")) {
        pid_t d = fork();
        if (d < 0) return 1;
        if (d) return 0;
        setsid();
    }
    if ((env = getenv("SG_ADMIN_GROUP"))) g_admin_group = env;
    if ((env = getenv("SG_SYSTEM_USER"))) g_system_user = env;
    if ((env = getenv("SG_SEAT_DIR"))) g_seat_dir = env;
    if ((env = getenv("SG_CONSENT_UI"))) g_consent_ui = env;
    if ((env = getenv("SG_ELEVATED_RUN"))) g_elevated_run = env;
    if ((env = getenv("SG_POLKIT_RESPOND"))) g_polkit_respond = env;
    if ((env = getenv("SG_LOGON_TICKET_DIR"))) g_ticket_dir = env;
    if ((env = getenv("SG_LAUNCH_WINE"))) g_launch_wine = env;
    if ((env = getenv("SG_LAUNCH_PREFIX"))) g_launch_prefix = env;
    /* PAM policy for elevation credential prompts */
    setenv("SG_REMOTE_PAM_SERVICE", "stained-glass-elevate", 0);
    g_log = logpath ? fopen(logpath, "a") : stderr;
    if (!g_log) g_log = stderr;
    signal(SIGPIPE, SIG_IGN);
    signal(SIGCHLD, SIG_IGN);       /* reap fire-and-forget launches */

    /* the listening socket is created while still root, in a root-owned dir,
     * then opened to all (SO_PEERCRED is how we know who really connected) */
    unlink(sockpath);
    if ((lfd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0)) < 0) { logmsg("socket: %s", strerror(errno)); return 1; }
    memset(&addr, 0, sizeof(addr)); addr.sun_family = AF_UNIX;
    snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", sockpath);
    if (bind(lfd, (struct sockaddr *)&addr, sizeof(addr)) < 0) { logmsg("bind %s: %s", sockpath, strerror(errno)); return 1; }
    chmod(sockpath, 0666);
    if (listen(lfd, 16) < 0) { logmsg("listen: %s", strerror(errno)); return 1; }

    /* as root, before the monitor forks: both start elevated programs */
    elevated_cgroup_setup();
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sv) < 0 || (mon = fork()) < 0) return 1;
    if (!mon) { close(sv[1]); close(lfd); monitor_loop(sv[0], helper); _exit(0); }
    close(sv[0]); g_monitor = sv[1];

    /* the logon tickets' directory: the SYSTEM account's alone (it, and the
     * machine wineserver that runs as it, read them) */
    {
        struct passwd *spw = getpwnam(g_system_user);
        if (mkdir(g_ticket_dir, 0700) < 0 && errno != EEXIST) logmsg("mkdir %s: %s", g_ticket_dir, strerror(errno));
        if (spw && geteuid() == 0 && chown(g_ticket_dir, spw->pw_uid, spw->pw_gid) < 0)
            logmsg("chown %s: %s", g_ticket_dir, strerror(errno));
        chmod(g_ticket_dir, 0700);
    }
    if (geteuid() == 0 && drop_privileges(g_system_user) < 0) { logmsg("cannot drop to %s", g_system_user); return 1; }
    logmsg("ready as %s, admins=%s, socket=%s", g_system_user, g_admin_group, sockpath);

    for (;;) {
        struct ucred cred; socklen_t clen = sizeof(cred);
        struct passwd *rpw;
        char blob[MAXBLOB]; uint32_t len;
        int conn = accept(lfd, NULL, NULL);
        unsigned char status = 2;
        char who[MAXFIELD] = "";
        char *cwd, *p, *end, *argv[256], *envp[64];
        int argc = 0, envc = 0, admin, errfd = -1, image = -1, second = -1, third = -1, doc = -1, docarg = 0;

        if (conn < 0) { if (errno == EINTR) continue; break; }
        if (getsockopt(conn, SOL_SOCKET, SO_PEERCRED, &cred, &clen) < 0 || !(rpw = getpwuid(cred.uid))) {
            close(conn); continue;
        }
        if (read_request_len(conn, &len, &errfd, &second, &third) || len == 0 || len > sizeof(blob) || read_full(conn, blob, len)) {
            if (errfd >= 0) close(errfd);
            if (second >= 0) close(second);
            if (third >= 0) close(third);
            close(conn); continue;
        }
        blob[len - 1] = 0;   /* ensure the last string is terminated */

        /* parse: cwd, env KV..., empty, argv... */
        p = blob; end = blob + len;
        cwd = p; p += strlen(p) + 1;
        while (p < end && *p) { if (envc < (int)(sizeof(envp)/sizeof(envp[0])) - 1) envp[envc++] = p; p += strlen(p) + 1; }
        if (p < end) p += 1;   /* skip the empty separator */
        /* every argument to the end, an empty one ("") too: stopping at the
         * first empty one dropped the rest (David 2026-10-08: the kiosk app
         * -- '/admin kiosk "Sonos" "C:\...\Sonos.exe" "" ...' lost its last
         * three -- and "Nobody" for the automatic sign-in were not kept) */
#ifndef SG_MUTANT_BROKER_DROPS_EMPTY_ARGS
        while (p < end) { if (argc < (int)(sizeof(argv)/sizeof(argv[0])) - 1) argv[argc++] = p; p += strlen(p) + 1; }
#else
        while (p < end && *p) { if (argc < (int)(sizeof(argv)/sizeof(argv[0])) - 1) argv[argc++] = p; p += strlen(p) + 1; }
#endif
        envp[envc] = NULL; argv[argc] = NULL;
        /* which descriptor is the program (sg-elevate's SG_REQUEST_IMAGE, i1099) */
        request_fds(envp, envc, &errfd, &second, &third, &image, &doc);
        request_window(envp, envc);
        {
            if (image >= 0 && cwd[0] == '@') { close(image); image = -1; }
            if (doc >= 0 && cwd[0] == '@') { close(doc); doc = -1; }
        }
        /* LogonUser (wine-sg 1709): a password check and a one-time ticket;
         * never logged with its environment. It has no program to run (an
         * older broker answers a request without one with a refusal at once,
         * never with a consent prompt) */
        if (!strcmp(cwd, "@logon")) {
            handle_logon(conn, &cred, rpw, envp, envc);
            explicit_bzero(blob, len);
            close(conn);
            if (errfd >= 0) close(errfd);
            if (getenv("SG_BROKER_ONCE")) break;
            continue;
        }

        if (!strcmp(cwd, "@launch")) {
            handle_launch(conn, &cred, rpw, envp, envc, argv, argc);
            close(conn);
            if (errfd >= 0) close(errfd);
            if (getenv("SG_BROKER_ONCE")) break;
            continue;
        }

        if (argc == 0) { write_full(conn, &status, 1); close(conn); if (errfd >= 0) close(errfd); continue; }

        /* Console shadow consent (sg-rdp-authd's monitor): cwd "@shadow",
         * SHADOW_REQUESTER, SHADOW_MODE (view|control), SHADOW_UID. Only
         * root may ask -- or, where the broker does not run as the SYSTEM
         * account (the gate), the broker's own account. The answer grants
         * nothing by itself: the monitor makes the connection. */
        if (!strcmp(cwd, "@shadow")) {
            const char *who_asks = NULL, *mode = NULL;
            long target = -1;
            int i, ok = 0;

            if (cred.uid != 0 && !(cred.uid == geteuid() && strcmp(rpw->pw_name, g_system_user))) {
                logmsg("shadow: refused a request from %s, not the Remote Desktop service", rpw->pw_name);
            } else {
                for (i = 0; i < envc; i++) {
                    if (!strncmp(envp[i], "SHADOW_REQUESTER=", 17)) who_asks = envp[i] + 17;
                    else if (!strncmp(envp[i], "SHADOW_MODE=", 12)) mode = envp[i] + 12;
                    else if (!strncmp(envp[i], "SHADOW_UID=", 11)) target = strtol(envp[i] + 11, NULL, 10);
                }
                if (who_asks && plain_name(who_asks) && mode && (!strcmp(mode, "view") || !strcmp(mode, "control")) &&
                    target > 0) {
                    logmsg("shadow: %s asks to %s the console session of uid %ld", who_asks,
                           !strcmp(mode, "view") ? "view" : "view and control", target);
                    ok = obtain_shadow_consent(who_asks, (uid_t)target, mode);
                    logmsg("shadow: %s", ok ? "accepted at the console" : "not accepted");
                }
            }
            status = ok ? 0 : 1;
            write_full(conn, &status, 1);
            close(conn);
            if (errfd >= 0) close(errfd);
            if (getenv("SG_BROKER_ONCE")) break;
            continue;
        }

        /* Screen sharing's remote control (xdg-desktop-portal-sg): cwd
         * "@capture", CAPTURE_APP (the asking program, as the portal knows
         * it: maybe nothing), CAPTURE_MODE (control), and the portal's
         * connection for the compositor as the passed descriptor. The person
         * asks about their own console session only; once they allow it on
         * the secure surface, the broker -- the SYSTEM account, which the
         * compositor lets do so -- hands the connection over as a controlling
         * shadow (SHADOW control): privileged, framed, ended by Ctrl+Alt+Del.
         * The answer grants nothing else. */
        if (!strcmp(cwd, "@capture")) {
            const char *app = "", *mode = NULL;
            struct surface sf;
            char reply[96] = "";
            int i, ok = 0;

            for (i = 0; i < envc; i++) {
                if (!strncmp(envp[i], "CAPTURE_APP=", 12)) app = envp[i] + 12;
                else if (!strncmp(envp[i], "CAPTURE_MODE=", 13)) mode = envp[i] + 13;
            }
            if (errfd < 0 || !mode || strcmp(mode, "control")) {
                logmsg("capture: a malformed request from %s; refused", rpw->pw_name);
            } else if (app[0] && !plain_name(app)) {
                logmsg("capture: %s named the program oddly; refused", rpw->pw_name);
            } else {
                logmsg("capture: %s asks to let %s use the keyboard and pointer", rpw->pw_name, app[0] ? app : "a program");
#ifndef SG_MUTANT_CAPTURE_NO_CONSENT
                ok = obtain_capture_consent(cred.uid, app[0] ? app : "-", mode);
#else
                ok = 1;
#endif
                if (ok && find_surface_in(cred.uid, &sf, 1)) {
                    /* the descriptor goes, taken or not */
                    if (surface_command_fd(&sf, "SHADOW control\n", errfd, reply, sizeof(reply)) ||
                        strncmp(reply, "OK shadow", 9)) {
                        logmsg("capture: the compositor did not take the connection (%s)", reply[0] ? reply : "no answer");
                        ok = 0;
                    }
                } else {
                    if (ok) logmsg("capture: no console session to hand the connection to");
                    ok = 0;
                    close(errfd);
                }
                errfd = -1;
                logmsg("capture: %s", ok ? "allowed: the program has the keyboard and pointer" : "not allowed");
            }
            status = ok ? 0 : 1;
            write_full(conn, &status, 1);
            close(conn);
            if (errfd >= 0) close(errfd);
            if (getenv("SG_BROKER_ONCE")) break;
            continue;
        }

        admin = is_admin_name(rpw->pw_name);

        /* polkit (sg-polkit-agent): a Linux program asks to act as an
         * administrator -- pkexec, a disk or backup tool. The same consent on
         * the secure surface; then root tells polkitd who authenticated. The
         * request: cwd "@polkit", the environment POLKIT_COOKIE,
         * POLKIT_ACTION and POLKIT_IDENTITIES (the uids polkit would accept,
         * comma-separated), and what to show as the program. */
        if (!strcmp(cwd, "@polkit")) {
            const char *cookie = NULL, *action = NULL, *ids = NULL;
            struct surface used;
            int i, ok = 0;

            for (i = 0; i < envc; i++) {
                if (!strncmp(envp[i], "POLKIT_COOKIE=", 14)) cookie = envp[i] + 14;
                else if (!strncmp(envp[i], "POLKIT_ACTION=", 14)) action = envp[i] + 14;
                else if (!strncmp(envp[i], "POLKIT_IDENTITIES=", 18)) ids = envp[i] + 18;
            }
            if (!cookie || !action || !ids) { write_full(conn, &status, 1); close(conn); if (errfd >= 0) close(errfd); continue; }
            logmsg("polkit request from %s (%s): %s (%s)", rpw->pw_name, admin ? "administrator" : "standard user",
                   action, argv[0]);
            memset(&used, 0, sizeof(used));
            if (obtain_consent(admin, rpw->pw_name, cred.uid, argv, who, sizeof(who), &used, NULL)) {
                const char *by = who[0] ? who : rpw->pw_name;
                struct passwd *bpw = getpwnam(by);
                char list[MAXFIELD], *tok, *save = NULL;

                /* the one who consented must be one polkit would take */
                snprintf(list, sizeof(list), "%s", ids);
                for (tok = strtok_r(list, ",", &save); tok && bpw; tok = strtok_r(NULL, ",", &save))
                    if ((uid_t)strtoul(tok, NULL, 10) == bpw->pw_uid) ok = 1;
                if (!ok) logmsg("polkit: %s is not one polkit asked for (%s); refusing", by, ids);
                else if (!polkit_respond(cred.uid, bpw->pw_uid, cookie)) {
                    logmsg("polkit: polkitd did not take the answer for %s", action);
                    ok = 0;
                }
                if (ok) {
                    const char *st[4] = { by, computer_name(), ADMIN_PRIVILEGES, action };
                    audit(4672, 1, 12548, st, 4);
                    logmsg("polkit: %s for %s, authorised by %s", action, rpw->pw_name, by);
                }
                status = ok ? 0 : 2;
            } else {
                status = 1;
                logmsg("polkit: denied for %s: %s", rpw->pw_name, action);
            }
            write_full(conn, &status, 1);
            close(conn);
            if (errfd >= 0) close(errfd);
            if (getenv("SG_BROKER_ONCE")) break;
            continue;
        }

        logmsg("request from %s (%s): %s", rpw->pw_name, admin ? "administrator" : "standard user", argv[0]);

        /* i1099: a program the SYSTEM account cannot read; i1153: the
         * program by its true name, in the machine's prefix */
        {
            enum image_state is = pin_program(argv, argc, envp, cwd, image, doc) ? check_image(argv, argc, envp, image)
                                                                               : IMAGE_DENIED;
            if (is != IMAGE_DENIED) docarg = check_doc(argv, argc, doc);
            if (!docarg && doc >= 0) { close(doc); doc = -1; }
            if (is != IMAGE_STAGE && image >= 0) { close(image); image = -1; }
            if (is == IMAGE_DENIED) {
                status = 3;
                if (doc >= 0) { close(doc); doc = -1; }
                logmsg("refused for %s: the SYSTEM account cannot read %s", rpw->pw_name, argv[1]);
                write_full(conn, &status, 1);
                close(conn);
                if (errfd >= 0) close(errfd);
                if (getenv("SG_BROKER_ONCE")) break;
                continue;
            }
        }

        /* the person's copies, before the prompt (struct staged); the prompt
         * shows the request's names, the program then gets the copies */
        struct staged staged;
        memset(&staged, 0, sizeof(staged));
        if (image >= 0) {
            const char *orig = argv[1];
            if (stage_image(argv, envp, image, staged.dir[0], sizeof(staged.dir[0]), staged.file[0], sizeof(staged.file[0]))) {
                staged.file[0][0] = 0;
                status = 2;
                logmsg("could not copy the program to run it");
                write_full(conn, &status, 1);
                close(conn);
                close(image);
                if (doc >= 0) close(doc);
                if (errfd >= 0) close(errfd);
                if (getenv("SG_BROKER_ONCE")) break;
                continue;
            }
            snprintf(staged.win[0], sizeof(staged.win[0]), "%s", argv[1]);
            staged.of[0] = argv[1] = (char *)orig;
            staged.arg[0] = 1;
            close(image); image = -1;
        }
        if (doc >= 0 && docarg > 0) {
            const char *orig = argv[docarg];
            if (!stage_doc(argv, docarg, doc, staged.dir[1], sizeof(staged.dir[1]), staged.file[1], sizeof(staged.file[1]))) {
                snprintf(staged.win[1], sizeof(staged.win[1]), "%s", argv[docarg]);
                staged.of[1] = orig;
                staged.arg[1] = docarg;
            } else {
                staged.file[1][0] = 0;
                logmsg("could not copy the document: the program gets its name");
            }
            argv[docarg] = (char *)orig;
        }
        if (doc >= 0) { close(doc); doc = -1; }

        struct surface used;
        memset(&used, 0, sizeof(used));
        if (obtain_consent(admin, rpw->pw_name, cred.uid, argv, who, sizeof(who), &used, &staged)) {
            const char *by = who[0] ? who : rpw->pw_name;
            if (strcmp(by, rpw->pw_name)) {
                /* 4648: a standard user's program ran on an administrator's credentials */
                const char *st[5] = { rpw->pw_name, computer_name(), by, computer_name(), argv[0] };
                audit(4648, 1, 12544, st, 5);
            }
            {
                /* 4672: the elevated program has an administrator's privileges */
                const char *st[4] = { by, computer_name(), ADMIN_PRIVILEGES, argv[0] };
                audit(4672, 1, 12548, st, 4);
            }
            if (errfd >= 0) logmsg("with debug logging, into the requester's log");
            if (staged.file[0][0]) argv[1] = staged.win[0];
            if (staged.file[1][0]) argv[staged.arg[1]] = staged.win[1];
            if (launch(argv, envp, cwd, g_system_user, &used, cred.uid, conn, errfd, &staged)) {
                if (errfd >= 0) close(errfd);
                if (image >= 0) close(image);
                if (doc >= 0) close(doc);
                logmsg("elevated for %s, authorised by %s: %s", rpw->pw_name, who[0] ? who : rpw->pw_name, argv[0]);
                close(conn);   /* the launching child answers */
                if (getenv("SG_BROKER_ONCE")) break;
                continue;
            }
            status = 2;
        } else {
            status = 1;
            logmsg("denied for %s: %s", rpw->pw_name, argv[0]);
        }
        unstage(&staged);
        write_full(conn, &status, 1);
        close(conn);
        if (errfd >= 0) close(errfd);
        if (image >= 0) close(image);
        if (doc >= 0) close(doc);
        if (getenv("SG_BROKER_ONCE")) break;   /* one request, for the gate */
    }
    return 0;
}
