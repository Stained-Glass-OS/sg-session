/* The lock service (ADR 0009, ADR 0011).
 *
 * The compositor does the isolation: while locked, only privileged clients are
 * seen or sent input. This service supplies the lock screen and decides when
 * to unlock. It WATCHes the compositor's control socket; when the machine
 * locks -- Win+L, Ctrl+Alt+Del, LockWorkStation(), idle -- it starts the lock
 * UI on the privileged socket, checks what the UI collects against PAM, and
 * sends UNLOCK only when PAM says yes.
 *
 * Whose password? The session user's. That comes from SO_PEERCRED on the
 * connection to the compositor, which runs as the session user -- the kernel's
 * statement, not anybody's claim.
 *
 * Privilege separation as in sg-rdp-authd: a root monitor forked at startup
 * runs the PAM helper and nothing else; everything else, including the Wine
 * that draws the lock screen, runs as the machine session's account. A failed
 * guess costs 2s in the monitor.
 *
 * The UI speaks the greeter's line protocol on the pipes it is started with:
 *   <- HELLO                   -> PROMPT_SECRET <text>
 *   <- REPLY <password>        -> SUCCESS | FAILURE <text>
 *
 * SPDX-License-Identifier: AGPL-3.0-or-later
 */
#define _GNU_SOURCE
#include <errno.h>
#include <grp.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <dirent.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/prctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define MAXFIELD 512

static FILE *g_log;
static int g_monitor = -1;
static const char *g_control, *g_ui_cmd, *g_seat_dir;
static char g_control_buf[256], g_priv_buf[256];

static void logmsg( const char *fmt, ... )
{
    va_list ap;
    va_start( ap, fmt );
    fputs( "[sg-lockd] ", g_log );
    vfprintf( g_log, fmt, ap );
    fputc( '\n', g_log );
    fflush( g_log );
    va_end( ap );
}

static int write_full( int fd, const void *buf, size_t len )
{
    const char *p = buf;
    while (len)
    {
        ssize_t n = write( fd, p, len );
        if (n <= 0) { if (n < 0 && errno == EINTR) continue; return -1; }
        p += n; len -= (size_t)n;
    }
    return 0;
}

static int read_full( int fd, void *buf, size_t len )
{
    char *p = buf;
    while (len)
    {
        ssize_t n = read( fd, p, len );
        if (n <= 0) { if (n < 0 && errno == EINTR) continue; return -1; }
        p += n; len -= (size_t)n;
    }
    return 0;
}

/* ---- root monitor: PAM and nothing else -------------------------------- */

static int run_pamcheck( const char *helper, const char *user, const char *pass )
{
    int in[2], out[2], status = 0;
    char reply[64] = "";
    ssize_t n;
    pid_t pid;

    if (pipe( in ) < 0 || pipe( out ) < 0 || (pid = fork()) < 0) return 0;
    if (!pid)
    {
        dup2( in[0], 0 ); dup2( out[1], 1 );
        close( in[0] ); close( in[1] ); close( out[0] ); close( out[1] );
        execl( helper, helper, (char *)NULL );
        _exit( 127 );
    }
    close( in[0] ); close( out[1] );
    write_full( in[1], user, strlen( user ) + 1 );
    write_full( in[1], pass, strlen( pass ) + 1 );
    close( in[1] );
    n = read( out[0], reply, sizeof(reply) - 1 );
    close( out[0] );
    waitpid( pid, &status, 0 );
    if (n > 0) reply[n] = 0;
    return WIFEXITED( status ) && !WEXITSTATUS( status ) && !strncmp( reply, "OK", 2 );
}

static void monitor_loop( int fd, const char *helper )
{
    for (;;)
    {
        unsigned ulen, plen;
        char user[MAXFIELD], pass[MAXFIELD];
        unsigned char ok;

        if (read_full( fd, &ulen, sizeof(ulen) ) || read_full( fd, &plen, sizeof(plen) )) _exit( 0 );
        if (ulen >= MAXFIELD || plen >= MAXFIELD) _exit( 1 );
        if (read_full( fd, user, ulen ) || read_full( fd, pass, plen )) _exit( 0 );
        user[ulen] = 0; pass[plen] = 0;
        ok = (unsigned char)run_pamcheck( helper, user, pass );
        explicit_bzero( pass, sizeof(pass) );
        if (!ok) sleep( 2 );
        if (write_full( fd, &ok, 1 )) _exit( 0 );
    }
}

static int check_password( const char *user, const char *pass )
{
    unsigned ulen = (unsigned)strlen( user ), plen = (unsigned)strlen( pass );
    unsigned char ok = 0;
    if (ulen >= MAXFIELD || plen >= MAXFIELD) return 0;
    if (write_full( g_monitor, &ulen, sizeof(ulen) ) || write_full( g_monitor, &plen, sizeof(plen) ) ||
        write_full( g_monitor, user, ulen ) || write_full( g_monitor, pass, plen ) ||
        read_full( g_monitor, &ok, 1 ))
        return 0;
    return ok == 1;
}

/* ---- the compositor ---------------------------------------------------- */

static int control_connect( void )
{
    struct sockaddr_un addr = { .sun_family = AF_UNIX };
    int fd;
    if (strlen( g_control ) >= sizeof(addr.sun_path)) return -1;
    strcpy( addr.sun_path, g_control );
    if ((fd = socket( AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0 )) < 0) return -1;
    if (connect( fd, (struct sockaddr *)&addr, sizeof(addr) ) < 0) { close( fd ); return -1; }
    return fd;
}

static int control_command( const char *cmd, char *reply, size_t max )
{
    int fd = control_connect();
    ssize_t n;
    if (fd < 0) return -1;
    write_full( fd, cmd, strlen( cmd ) );
    n = read( fd, reply, max - 1 );
    close( fd );
    if (n <= 0) return -1;
    reply[n] = 0;
    return 0;
}

/* Find the session on this seat: a directory named by uid holding a control
 * socket whose compositor -- by SO_PEERCRED -- really runs as that uid. Anyone
 * in sgwine can make a directory there, so the name alone proves nothing; a
 * directory named for someone else, served by a different uid, is skipped.
 * Sets g_control, and SG_LOCK_PRIV for the lock UI. */
static int find_session( void )
{
    DIR *d = opendir( g_seat_dir );
    struct dirent *e;
    int found = 0;

    if (!d) return 0;
    while (!found && (e = readdir( d )))
    {
        char *end;
        long want = strtol( e->d_name, &end, 10 );
        struct ucred cred;
        socklen_t clen = sizeof(cred);
        int fd;

        if (!e->d_name[0] || *end || want < 0) continue;
        /* A truncated path could name a different socket: skip, never trim. */
        if ((size_t)snprintf( g_control_buf, sizeof(g_control_buf), "%s/%s/control.sock",
                              g_seat_dir, e->d_name ) >= sizeof(g_control_buf))
            continue;
        g_control = g_control_buf;
        if ((fd = control_connect()) < 0) continue;
        if (!getsockopt( fd, SOL_SOCKET, SO_PEERCRED, &cred, &clen ) && (long)cred.uid == want)
        {
            if ((size_t)snprintf( g_priv_buf, sizeof(g_priv_buf), "%s/%s/priv.sock",
                                  g_seat_dir, e->d_name ) < sizeof(g_priv_buf))
            {
                setenv( "SG_LOCK_PRIV", g_priv_buf, 1 );
                found = 1;
            }
        }
        else logmsg( "ignoring %s: not served by uid %ld", g_control_buf, want );
        close( fd );
    }
    closedir( d );
    return found;
}

/* ---- the user's lock-screen picture ----------------------------------------
 *
 * Settings publishes the user's choice (sg-settingsctl lockscreen, running as
 * the user) into a drop directory -- mode 1733, so anyone may create a file
 * there but nobody may list it or touch another's: <user> is the picture,
 * <user>.signin says whether the sign-in pane shows it ("0" or "1").
 *
 * This service, as the machine account, must not trust any of it: a file named
 * after this user may have been planted by someone else, may be a symlink to
 * something only the machine account can read, may be enormous or not a
 * picture at all. So: opened without following links, a regular file, owned by
 * the user whose session this is, at most SG_LOCKPIC_MAX bytes, starting like
 * a JPEG, PNG, BMP or GIF -- and then copied, from the descriptor that was
 * checked, into a private file the lock UI reads. Anything else is ignored and
 * the lock screen shows the system's picture. */
#define SG_LOCKPIC_MAX (32 << 20)

static const char *lockpic_dir( void )
{
    const char *d = getenv( "SG_LOCKSCREEN_DIR" );
    return d && *d ? d : "/var/lib/stained-glass/lockscreen";
}

/* Open DIR/NAME if it is a regular file of at most MAX bytes owned by UID. */
static int open_owned( const char *name, uid_t uid, off_t max, struct stat *st )
{
    char path[1024];
    int fd;
    if (strchr( name, '/' ) || (size_t)snprintf( path, sizeof(path), "%s/%s", lockpic_dir(), name ) >= sizeof(path)) return -1;
    if ((fd = open( path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_NOCTTY )) < 0) return -1;
    if (fstat( fd, st ) < 0 || !S_ISREG( st->st_mode ) || st->st_uid != uid || st->st_size <= 0 || st->st_size > max)
    {
        logmsg( "lock picture %s refused: %s", path, S_ISREG( st->st_mode ) && st->st_uid != uid ? "not the user's own file"
                                                   : "not a regular file of an acceptable size" );
        close( fd );
        return -1;
    }
    return fd;
}

static int is_picture( const unsigned char *h, size_t n )
{
    return (n >= 3 && h[0] == 0xFF && h[1] == 0xD8 && h[2] == 0xFF)                     /* JPEG */
        || (n >= 8 && !memcmp( h, "\x89PNG\r\n\x1a\n", 8 ))                            /* PNG  */
        || (n >= 2 && h[0] == 'B' && h[1] == 'M')                                        /* BMP  */
        || (n >= 6 && (!memcmp( h, "GIF87a", 6 ) || !memcmp( h, "GIF89a", 6 )));        /* GIF  */
}

/* Stage USER's picture into a private file; *signin gets 0 or 1. Returns the
 * staged file's path (malloc'd) or NULL for "use the system's picture". */
static char *lockpic_stage( const char *user, int *signin )
{
    struct passwd *pw = getpwnam( user );
    struct stat st;
    unsigned char buf[65536];
    char name[MAXFIELD + 16], *out = NULL;
    const char *tmp = getenv( "TMPDIR" );
    int fd, ofd = -1;
    ssize_t n;
    size_t total = 0, first = 1;

    *signin = 1;
    if (!pw) return NULL;
    snprintf( name, sizeof(name), "%s.signin", user );
    if ((fd = open_owned( name, pw->pw_uid, 16, &st )) >= 0)
    {
        char c = 0;
        if (read( fd, &c, 1 ) == 1 && c == '0') *signin = 0;
        close( fd );
    }
    if ((fd = open_owned( user, pw->pw_uid, SG_LOCKPIC_MAX, &st )) < 0) return NULL;
    if (asprintf( &out, "%s/sg-lockpic-XXXXXX", tmp && *tmp ? tmp : "/tmp" ) < 0) { close( fd ); return NULL; }
    if ((ofd = mkstemp( out )) < 0) goto fail;
    while ((n = read( fd, buf, sizeof(buf) )) > 0)
    {
        if (first && !is_picture( buf, (size_t)n )) { logmsg( "lock picture of %s refused: not a JPEG, PNG, BMP or GIF", user ); goto fail; }
        first = 0;
        total += (size_t)n;
        if (total > SG_LOCKPIC_MAX || write_full( ofd, buf, (size_t)n ) < 0) goto fail;
    }
    if (n < 0 || first) goto fail;
    close( fd ); close( ofd );
    return out;
fail:
    close( fd );
    if (ofd >= 0) { close( ofd ); unlink( out ); }
    free( out );
    return NULL;
}

/* The user's display scale (the session publishes it as <user>.scale in the
 * same drop directory, sg-common.sh sg_publish_scale): the lock screen is
 * drawn at it, as the session was -- not the screen's recommended one when
 * the user picked another. Trusted no more than the picture: the user's own
 * regular file, a number from 100 to 500. Returns 0 for none. */
static int lockscale_read( const char *user )
{
    struct passwd *pw = getpwnam( user );
    struct stat st;
    char name[MAXFIELD + 16], buf[17];
    ssize_t n;
    int fd, v;

#ifdef SG_MUTANT_LOCK_SCALE_IGNORED
    return 0;
#endif
    if (!pw) return 0;
    snprintf( name, sizeof(name), "%s.scale", user );
    if ((fd = open_owned( name, pw->pw_uid, 16, &st )) < 0) return 0;
    n = read( fd, buf, 16 );
    close( fd );
    if (n <= 0) return 0;
    buf[n] = 0;
    v = atoi( buf );
    return v >= 100 && v <= 500 ? v : 0;
}

/* The user's main display (the session publishes it as <user>.main beside
 * <user>.scale, sg-common.sh sg_publish_main): the lock screen puts the sign-in
 * on it (GitHub #49). Trusted no more than the scale: the user's own regular
 * file, an output's name (letters, digits, '.', '_', '-'). Empty for none. */
static void lockmain_read( const char *user, char *out, size_t size )
{
    struct passwd *pw = getpwnam( user );
    struct stat st;
    char name[MAXFIELD + 16], buf[33];
    ssize_t n;
    int fd;
    size_t i;

    out[0] = 0;
    if (!pw || size < 33) return;
    snprintf( name, sizeof(name), "%s.main", user );
    if ((fd = open_owned( name, pw->pw_uid, 32, &st )) < 0) return;
    n = read( fd, buf, 32 );
    close( fd );
    if (n <= 0) return;
    buf[n] = 0;
    buf[strcspn( buf, "\n" )] = 0;
    for (i = 0; buf[i]; i++)
        if (!((buf[i] >= 'A' && buf[i] <= 'Z') || (buf[i] >= 'a' && buf[i] <= 'z') || (buf[i] >= '0' && buf[i] <= '9') ||
              buf[i] == '.' || buf[i] == '_' || buf[i] == '-')) return;
    memcpy( out, buf, i + 1 );
}

/* ---- the lock UI ------------------------------------------------------- */

/* hello: it said HELLO (it is up); started: when (CLOCK_MONOTONIC s); fails: starts in a row that
 * never came up; restart_at: a restart waiting (0: none) */
struct ui { pid_t pid; int to, from; char *picture; int sas; int hello; long started, restart_at; int fails; };

static long now_s( void )
{
    struct timespec ts;
    clock_gettime( CLOCK_MONOTONIC, &ts );
    return (long)ts.tv_sec;
}

static long env_long( const char *name, long def )
{
    const char *v = getenv( name );
    long n = v ? atol( v ) : 0;
    return n > 0 ? n : def;
}

static int ui_start( struct ui *ui, const char *user, int sas )
{
    int up[2], down[2], signin;
    free( ui->picture );
    ui->picture = lockpic_stage( user, &signin );
    if (pipe( up ) < 0 || pipe( down ) < 0) return -1;
    if ((ui->pid = fork()) < 0) return -1;
    if (!ui->pid)
    {
        if (ui->picture) setenv( "SG_LOCK_PICTURE", ui->picture, 1 );
        else unsetenv( "SG_LOCK_PICTURE" );
        {
            char scale[16];
            int v = lockscale_read( user );
            snprintf( scale, sizeof(scale), "%d", v );
            if (v) setenv( "SG_LOCK_SCALE", scale, 1 );
            else unsetenv( "SG_LOCK_SCALE" );
        }
        setenv( "SG_LOCK_SIGNIN", signin ? "1" : "0", 1 );
        {
            char main_display[33];
            lockmain_read( user, main_display, sizeof(main_display) );
            if (main_display[0]) setenv( "SG_LOCK_MAIN", main_display, 1 );
            else unsetenv( "SG_LOCK_MAIN" );
        }
        /* the lock UI failed to come up this many times in a row: its simple stand-in, which
         * needs no Wine (sg-lock-ui, sg-lock-fallback) */
#ifndef SG_MUTANT_LOCK_NO_FALLBACK
        if (ui->fails >= env_long( "SG_LOCK_UI_FALLBACK_AFTER", 3 )) setenv( "SG_LOCK_FALLBACK", "1", 1 );
        else
#endif
            unsetenv( "SG_LOCK_FALLBACK" );
        if (sas) setenv( "SG_LOCK_MODE", "sas", 1 );
        else unsetenv( "SG_LOCK_MODE" );
        dup2( down[0], 0 ); dup2( up[1], 1 );
        close( up[0] ); close( up[1] ); close( down[0] ); close( down[1] );
        setsid();   /* its own process group, so teardown takes Xwayland too */
        {
            /* The command must hand the user on as "$1": `sh -c CMD NAME USER`
             * sets $1, but only a CMD that uses it passes it along -- the
             * first version did not, and the UI died on every start. */
            char cmd[1024];
            snprintf( cmd, sizeof(cmd), "exec %s \"$1\"", g_ui_cmd );
            execl( "/bin/sh", "sh", "-c", cmd, "sg-lock-ui", user, (char *)NULL );
        }
        _exit( 127 );
    }
    close( up[1] ); close( down[0] );
    ui->sas = sas;
    ui->hello = 0;
    ui->started = now_s();
    ui->restart_at = 0;
    ui->from = up[0];
    ui->to = down[1];
    return 0;
}

static void ui_stop( struct ui *ui )
{
    if (ui->pid <= 0) { ui->restart_at = 0; return; }
    close( ui->to ); close( ui->from );
    kill( -ui->pid, SIGTERM );
    for (int i = 0; i < 20 && waitpid( ui->pid, NULL, WNOHANG ) == 0; i++) usleep( 100000 );
    kill( -ui->pid, SIGKILL );
    waitpid( ui->pid, NULL, 0 );
    ui->pid = 0;
    ui->restart_at = 0;
    if (ui->picture) { unlink( ui->picture ); free( ui->picture ); ui->picture = NULL; }
}

static void ui_send( struct ui *ui, const char *fmt, ... )
{
    char buf[1024];
    va_list ap;
    int n;
    va_start( ap, fmt );
    n = vsnprintf( buf, sizeof(buf) - 2, fmt, ap );
    va_end( ap );
    if (n < 0) return;
    buf[n++] = '\n';
    write_full( ui->to, buf, (size_t)n );
}

static int read_line( int fd, char *buf, size_t max )
{
    size_t i = 0;
    while (i < max - 1)
    {
        char c;
        ssize_t n = read( fd, &c, 1 );
        if (n <= 0) { if (n < 0 && errno == EINTR) continue; return -1; }
        if (c == '\n') break;
        if (c != '\r') buf[i++] = c;
    }
    buf[i] = 0;
    return 0;
}

/* Handle one line from the lock UI. Returns 1 when unlocked. */
static int ui_line( struct ui *ui, const char *user, char *line )
{
    char reply[64];

    /* The security screen: its choices are the compositor's to carry out --
     * Lock through LOCK, the rest through SAS (which ends the screen and runs
     * Task Manager or sign-out in the session). */
    if (ui->sas && !strncmp( line, "HELLO", 5 ))
    {
        ui->hello = 1;
        ui->fails = 0;
        return 0;
    }
    if (ui->sas)
    {
        char cmd[32];
        if (!strcmp( line, "SAS lock" )) snprintf( cmd, sizeof(cmd), "LOCK\n" );
        else if (!strcmp( line, "SAS cancel" ) || !strcmp( line, "SAS taskmgr" ) || !strcmp( line, "SAS signout" ))
            snprintf( cmd, sizeof(cmd), "%s\n", line );
        else return 0;
        if (control_command( cmd, reply, sizeof(reply) )) logmsg( "security screen: %s failed", line );
        else logmsg( "security screen: %s (%s)", line + 4, reply );
        return 0;   /* the compositor's event ends the screen */
    }

    if (!strncmp( line, "HELLO", 5 ))
    {
        if (ui->fails) logmsg( "the lock UI is up again after %d failed start(s)", ui->fails );
        ui->hello = 1;
        ui->fails = 0;
        ui_send( ui, "PROMPT_SECRET Password for %s:", user );
    }
    else if (!strncmp( line, "REPLY ", 6 ))
    {
        int ok = check_password( user, line + 6 );
        explicit_bzero( line, strlen( line ) );
        if (!ok)
        {
            logmsg( "unlock refused for %s: wrong password", user );
            ui_send( ui, "FAILURE The password is incorrect." );
            ui_send( ui, "PROMPT_SECRET Password for %s:", user );
            return 0;
        }
        if (control_command( "UNLOCK\n", reply, sizeof(reply) ) || strncmp( reply, "OK unlocked", 11 ))
        {
            logmsg( "PAM accepted %s but the compositor refused UNLOCK: %s", user, reply );
            ui_send( ui, "FAILURE The session could not be unlocked." );
            return 0;
        }
        logmsg( "unlocked by %s", user );
        ui_send( ui, "SUCCESS" );
        return 1;
    }
    return 0;
}

/* ---- the session's winlogon.exe (wine-sg 9657, i0634) ---------------------
 *
 * On Windows every session has winlogon.exe running as SYSTEM, and
 * remote-support services (UltraVNC, AnyDesk) start their per-session helper
 * with a copy of its token. Its stand-in runs here, as the machine account,
 * in the session watched (SG_SESSION_UID: wine-sg puts a SYSTEM process into
 * that user's session), for as long as it is watched: it ends when the pipe
 * on its standard input closes -- when the session goes, or this service
 * does. Only SYSTEM can open it (a SYSTEM process's descriptor), as on
 * Windows. SG_WINLOGON_CMD replaces the command ("" disables it). */
struct winlogon { pid_t pid; int to; };

static void winlogon_start( struct winlogon *wl, uid_t uid )
{
    const char *cmd = getenv( "SG_WINLOGON_CMD" );
    int in[2];

    wl->pid = -1; wl->to = -1;
#ifdef SG_MUTANT_NO_WINLOGON
    return;
#endif
    if (!cmd) cmd = ". /usr/lib/stained-glass/sg-common.sh && sg_wine_env && WINEDEBUG=-all exec wine winlogon.exe";
    if (!*cmd || pipe2( in, O_CLOEXEC ) < 0) return;
    if ((wl->pid = fork()) < 0) { close( in[0] ); close( in[1] ); return; }
    if (!wl->pid)
    {
        char u[16];
        int nul = open( "/dev/null", O_RDWR );
        dup2( in[0], 0 );
        if (nul >= 0) { dup2( nul, 1 ); dup2( nul, 2 ); }
        setsid();
        snprintf( u, sizeof(u), "%u", (unsigned)uid );
        setenv( "SG_SESSION_UID", u, 1 );
        unsetenv( "SG_LOCK_PRIV" );
        execl( "/bin/sh", "sh", "-c", cmd, (char *)NULL );
        _exit( 127 );
    }
    close( in[0] );
    wl->to = in[1];
    logmsg( "winlogon.exe for uid %u's session (pid %d)", (unsigned)uid, (int)wl->pid );
}

static void winlogon_stop( struct winlogon *wl )
{
    int i;
    if (wl->to >= 0) close( wl->to );
    wl->to = -1;
    if (wl->pid <= 0) return;
    /* it ends at the end of its input; then its process group, should
     * anything of it linger */
    for (i = 0; i < 50 && waitpid( wl->pid, NULL, WNOHANG ) == 0; i++) usleep( 100000 );
    if (i == 50) { kill( -wl->pid, SIGKILL ); waitpid( wl->pid, NULL, 0 ); }
    wl->pid = -1;
}

/* ---- the sign-in screen's winlogon.exe (i0644) ------------------------------
 *
 * On Windows winlogon.exe runs in every session, the console's before anyone
 * signs in too: a remote-support service at a machine nobody is signed in to
 * finds it there and starts its helper with its token. The sign-in screen's
 * compositor (sg-login-ui, as the greeter account) has its control socket in
 * SG_GREETER_SEAT_DIR/<uid> -- not seat0: nobody's session to lock. This
 * watches only the greeter account's directory, and only a compositor that
 * really runs as that account (SO_PEERCRED): anyone in sgwine can make a
 * directory there. It follows the compositor with SESSION -- notifications
 * only; WATCH would make this the lock service of the sign-in screen
 * (Ctrl+Alt+Del's security screen) -- and keeps winlogon.exe in that session
 * as long as the compositor is up. Nothing here reaches the PAM monitor. */
static void greeter_loop( const char *dir, uid_t greeter_uid )
{
    char path[256], line[128];

    prctl( PR_SET_PDEATHSIG, SIGTERM );
    if ((size_t)snprintf( path, sizeof(path), "%s/%u/control.sock", dir, (unsigned)greeter_uid ) >= sizeof(path))
        return;
    g_control = path;
    for (;;)
    {
        struct winlogon wl = { -1, -1 };
        struct ucred cred;
        socklen_t clen = sizeof(cred);
        struct timeval tv = { 5, 0 };
        int fd = control_connect();

        if (getppid() == 1) _exit( 0 );
        if (fd < 0) { sleep( 1 ); continue; }
        if (getsockopt( fd, SOL_SOCKET, SO_PEERCRED, &cred, &clen ) < 0 || cred.uid != greeter_uid)
        {
            logmsg( "ignoring %s: not served by the sign-in screen's account", path );
            close( fd ); sleep( 5 ); continue;
        }
        setsockopt( fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv) );
        if (write_full( fd, "SESSION\n", 8 ) < 0 || read_line( fd, line, sizeof(line) ) < 0
            || strncmp( line, "OK session", 10 ))
        { close( fd ); sleep( 1 ); continue; }
        tv.tv_sec = 0;
        setsockopt( fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv) );
        logmsg( "watching the sign-in screen (uid %u)", (unsigned)greeter_uid );
#ifndef SG_MUTANT_NO_GREETER_WINLOGON
        winlogon_start( &wl, greeter_uid );
#endif
        /* its notifications mean nothing here; the end of the connection
         * is the compositor's end */
        while (read_line( fd, line, sizeof(line) ) == 0) ;
        winlogon_stop( &wl );
        close( fd );
        logmsg( "the sign-in screen went away" );
        sleep( 1 );
    }
}

static void greeter_start( void )
{
    const char *dir = getenv( "SG_GREETER_SEAT_DIR" );
    const char *name = getenv( "SG_GREETER_USER" );
    static char sibling[256];
    struct passwd *pw;
    pid_t pid;

    /* beside the seat's directory (/run/stained-glass-seat/seat0 ->
     * /run/stained-glass-seat/greeter), so a test's own seat directory never
     * leads to the machine's sign-in screen */
    if (!dir)
    {
        const char *slash = strrchr( g_seat_dir, '/' );
        if (!slash || (size_t)snprintf( sibling, sizeof(sibling), "%.*s/greeter", (int)(slash - g_seat_dir),
                                        g_seat_dir ) >= sizeof(sibling))
            return;
        dir = sibling;
    }
    if (!*dir) return;
    if (!name || !*name) name = "sggreet";
    if (!(pw = getpwnam( name ))) return;
    if ((pid = fork()) < 0) { logmsg( "cannot watch the sign-in screen" ); return; }
    if (pid) return;
    close( g_monitor );
    g_monitor = -1;
    greeter_loop( dir, pw->pw_uid );
    _exit( 0 );
}

/* The account's own USER, LOGNAME and HOME, as a login sets them. The service starts as root,
 * and only the ids changed: everything after -- the lock screen's Wine among it -- ran as the
 * machine account with USER=root and HOME=/root, so Wine's profile was C:\users\root, which
 * does not exist, nor its Temp folder (GitHub #48's sleep helper had no Temp). */
static void account_env( const struct passwd *pw )
{
#ifdef SG_MUTANT_LOCKD_ROOT_ENV
    return;
#endif
    setenv( "USER", pw->pw_name, 1 );
    setenv( "LOGNAME", pw->pw_name, 1 );
    setenv( "HOME", pw->pw_dir, 1 );
}

static int drop_privileges( const char *account )
{
    struct passwd *pw = getpwnam( account );
    if (!pw) return -1;
    if (initgroups( pw->pw_name, pw->pw_gid ) < 0 || setgid( pw->pw_gid ) < 0 || setuid( pw->pw_uid ) < 0) return -1;
    if (setuid( 0 ) == 0) return -1;
    account_env( pw );
    return 0;
}

int main( int argc, char **argv )
{
    const char *helper = getenv( "SG_LOCK_PAMCHECK" );
    const char *account = getenv( "SG_SYSTEM_USER" );
    const char *logpath = getenv( "SG_LOCKD_LOG" );
    int sv[2];
    pid_t mon;

    /* A fixed control socket (the gate), or a seat directory to scan. */
    g_control = getenv( "SG_LOCK_CONTROL" );
    g_seat_dir = getenv( "SG_SEAT_DIR" );
    if (!g_seat_dir) g_seat_dir = "/run/stained-glass-seat/seat0";
    g_ui_cmd = getenv( "SG_LOCK_UI" );
    if (!g_ui_cmd) g_ui_cmd = "/usr/lib/stained-glass/sg-lock-ui";
    if (!helper) helper = "/usr/libexec/stained-glass/sg-rdp-pamcheck";
    /* Its own PAM service, so an administrator can give unlocking a different
     * policy from remote login. The helper reads this. */
    setenv( "SG_REMOTE_PAM_SERVICE", "stained-glass-lock", 0 );
    /* The lock screen is at the console: a passwordless account may unlock. */
    setenv( "SG_PAMCHECK_CONSOLE", "1", 1 );
    if (!account) account = "sgsystem";
    /* The gate's hook: stage USER's picture as the service would and say
     * what the lock UI would be given. */
    /* The gate's hook: the environment the lock screen is started with for ACCOUNT (without
     * becoming it) */
    if (argc == 3 && !strcmp( argv[1], "--account-env" ))
    {
        struct passwd *pw = getpwnam( argv[2] );
        if (!pw) return 1;
        account_env( pw );
        printf( "USER=%s\nLOGNAME=%s\nHOME=%s\n", getenv( "USER" ) ? getenv( "USER" ) : "",
                getenv( "LOGNAME" ) ? getenv( "LOGNAME" ) : "", getenv( "HOME" ) ? getenv( "HOME" ) : "" );
        return 0;
    }
    if (argc == 3 && !strcmp( argv[1], "--stage-picture" ))
    {
        int signin;
        char *p;
        g_log = stderr;
        p = lockpic_stage( argv[2], &signin );
        {
            char main_display[33];
            lockmain_read( argv[2], main_display, sizeof(main_display) );
            printf( "PICTURE %s\nSIGNIN %d\nSCALE %d\nMAIN %s\n", p ? p : "-", signin, lockscale_read( argv[2] ),
                    main_display[0] ? main_display : "-" );
        }
        free( p );
        return 0;
    }
    g_log = logpath ? fopen( logpath, "a" ) : stderr;
    if (!g_log) g_log = stderr;
    int scan = !g_control;
    signal( SIGPIPE, SIG_IGN );

    if (socketpair( AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sv ) < 0 || (mon = fork()) < 0) return 1;
    if (!mon) { close( sv[1] ); monitor_loop( sv[0], helper ); _exit( 0 ); }
    close( sv[0] );
    g_monitor = sv[1];
    /* initgroups keeps the machine account's groups (sgwine), which the
     * shared Wine prefix needs; the PAM helper is the monitor's alone. */
    if (geteuid() == 0 && drop_privileges( account ) < 0) { logmsg( "cannot drop to %s", account ); return 1; }
    /* the sign-in screen's session (i0644): whenever this service scans the
     * seat, or the sign-in screen's directory is named */
    if (scan || getenv( "SG_GREETER_SEAT_DIR" )) greeter_start();

    for (;;)
    {
        struct ucred cred;
        socklen_t clen = sizeof(cred);
        struct passwd *pw;
        char user[MAXFIELD], ev[64];
        struct ui ui = { 0 };
        struct winlogon wl = { -1, -1 };
        int w;

        if (scan && !find_session()) { sleep( 1 ); continue; }
        w = control_connect();

        if (w < 0) { sleep( 1 ); continue; }
        /* The compositor runs as the session user: whose session this is. */
        if (getsockopt( w, SOL_SOCKET, SO_PEERCRED, &cred, &clen ) < 0 || !(pw = getpwuid( cred.uid )))
        { close( w ); sleep( 1 ); continue; }
        snprintf( user, sizeof(user), "%s", pw->pw_name );
        write_full( w, "WATCH\n", 6 );
        logmsg( "watching the session of %s", user );
        winlogon_start( &wl, cred.uid );

        for (;;)
        {
            struct pollfd pf[2] = { { w, POLLIN, 0 }, { ui.pid > 0 ? ui.from : -1, POLLIN, 0 } };
            long hello_s = env_long( "SG_LOCK_UI_HELLO_SECONDS", 60 ), t = now_s(), wait_s = -1;
            int pr;

            /* The machine stays locked whatever the lock UI does -- the compositor shows only
             * privileged clients -- so a lock UI that is not up must be brought back, or the person
             * faces a blank screen with no way to sign in (an upgrade left Wine's client and server
             * at different versions: the lock UI died at every start). Like LogonUI: always back. */
            if (ui.pid > 0 && !ui.hello) wait_s = ui.started + hello_s > t ? ui.started + hello_s - t : 0;
            if (ui.pid <= 0 && ui.restart_at) wait_s = ui.restart_at > t ? ui.restart_at - t : 0;
            pr = poll( pf, 2, wait_s < 0 ? -1 : (int)(wait_s * 1000) + 100 );
            if (pr < 0) { if (errno == EINTR) continue; break; }
            t = now_s();
            if (ui.pid <= 0 && ui.restart_at && t >= ui.restart_at)
            {
                logmsg( "starting the lock UI again (%d failed start(s) in a row%s)", ui.fails,
                        ui.fails >= env_long( "SG_LOCK_UI_FALLBACK_AFTER", 3 ) ? ": its stand-in" : "" );
                if (ui_start( &ui, user, ui.sas ) < 0) { logmsg( "could not start the lock UI" ); ui.restart_at = t + 5; }
                continue;
            }
#ifndef SG_MUTANT_LOCK_NO_WATCHDOG
            if (ui.pid > 0 && !ui.hello && t >= ui.started + hello_s)
            {
                int sas = ui.sas, fails = ui.fails + 1;
                logmsg( "the lock UI did not come up in %ld s; stopping it", hello_s );
                ui_stop( &ui );
                ui.sas = sas;
                ui.fails = fails;
                ui.restart_at = t + 1;
                continue;
            }
#endif
            if (pr == 0) continue;

            if (pf[0].revents)
            {
                if (read_line( w, ev, sizeof(ev) ) < 0) break;   /* compositor gone */
                if ((!strcmp( ev, "locked" ) || !strcmp( ev, "OK locked" )) && (ui.pid <= 0 || ui.sas))
                {
                    ui_stop( &ui );   /* the security screen, when Lock was chosen on it */
                    ui.fails = 0;
                    logmsg( "locked: starting the lock screen for %s", user );
                    if (ui_start( &ui, user, 0 ) < 0) logmsg( "could not start the lock UI" );
                }
                else if (!strcmp( ev, "sas" ) && ui.pid <= 0)
                {
                    ui.fails = 0;
                    logmsg( "Ctrl+Alt+Del: starting the security screen for %s", user );
                    if (ui_start( &ui, user, 1 ) < 0) logmsg( "could not start the security screen" );
                }
                else if (!strcmp( ev, "unlocked" ) || !strcmp( ev, "OK unlocked" ))
                {
                    ui_stop( &ui );
                    ui.fails = 0;
                }
            }
            if (ui.pid > 0 && pf[1].revents)
            {
                char line[MAXFIELD + 16];
                if (read_line( ui.from, line, sizeof(line) ) < 0)
                {
                    /* The lock UI died. The machine stays locked -- the
                     * compositor shows nothing but privileged clients -- so
                     * put it back. */
                    int sas = ui.sas, fails = ui.hello ? 1 : ui.fails + 1;
                    long delay = 1;
                    /* never a tight loop if it dies on start: 1, 2, 4 ... 30 s while it keeps failing */
                    for (int i = 1; i < fails && delay < 30; i++) delay *= 2;
                    if (delay > 30) delay = 30;
                    logmsg( "the lock UI exited while %s (%s); starting it again in %ld s",
                            sas ? "on the security screen" : "locked", ui.hello ? "it had been up" : "it never came up",
                            delay );
                    ui_stop( &ui );
                    ui.sas = sas;
                    ui.fails = fails;
#ifdef SG_MUTANT_LOCK_NO_FALLBACK
                    ui.fails = 0;
#endif
                    ui.restart_at = now_s() + delay;
                    continue;
                }
                if (ui_line( &ui, user, line ) == 1) ui_stop( &ui );
            }
        }
        ui_stop( &ui );
        winlogon_stop( &wl );
        close( w );
        logmsg( "compositor went away; waiting for the next one" );
        sleep( 1 );
    }
}
