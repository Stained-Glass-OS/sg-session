/* Between the Windows login screen and PAM.
 *
 * The greeter is a Windows program (ADR 0008) because remote-support tools can
 * only see a Windows login screen. It must not be the thing that decides
 * whether a login succeeds, so this sits between it and greetd: the greeter
 * collects, greetd's PAM stack decides.
 *
 * The transport is a pair of pipes created here, before forking the greeter.
 * Wine has no AF_UNIX, and a loopback port would be reachable by every local
 * user and need a shared secret to close that hole again; a pipe handed to a
 * child is reachable by nobody else, which is the kernel's guarantee rather
 * than ours.
 *
 * greetd's IPC is length-prefixed JSON on $GREETD_SOCK. The JSON here is
 * written and parsed by hand: the messages are four shapes, and a parser we
 * can read in full is worth more in an authentication path than a dependency.
 *
 * SPDX-License-Identifier: AGPL-3.0-or-later
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pwd.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

static int greetd_fd = -1;

/* The last account signed in here, which the login screen offers first, as
 * Windows' does (David 2026-10-02): a person who always signs in does not
 * type their name each time. Kept by the greeter's own user (tmpfiles:
 * /var/lib/sg-greeter); SG_GREETER_LAST_USER: another file (the tests). */
static char session_user[256];

static const char *last_user_file( void )
{
    const char *f = getenv( "SG_GREETER_LAST_USER" );
    return f && *f ? f : "/var/lib/sg-greeter/last-user";
}

static void remember_user( const char *user )
{
    char tmp[4096];
    FILE *f;
    snprintf( tmp, sizeof(tmp), "%s.tmp", last_user_file() );
    if (!user[0] || !(f = fopen( tmp, "w" ))) return;
    fprintf( f, "%s\n", user );
    if (fclose( f ) == 0) rename( tmp, last_user_file() );
}

/* the last account, if it is still a person's (a uid of 1000 or more), else "" */
static void last_user( char *out, size_t len )
{
    FILE *f = fopen( last_user_file(), "r" );
    struct passwd *pw;
    char *nl;
    out[0] = 0;
    if (!f) return;
    if (!fgets( out, len, f )) out[0] = 0;
    fclose( f );
    if ((nl = strchr( out, '\n' ))) *nl = 0;
    /* a domain account (DOMAIN\name) is only known to the directory */
    if (strchr( out, '\\' )) return;
    if (!(pw = getpwnam( out )) || pw->pw_uid < 1000) out[0] = 0;
}
/* This computer's own accounts, for the login screen to list (bottom left, as
 * Windows lists them): people's -- a uid of 1000 or more, a shell to log in
 * with -- from the local account database (a directory's accounts are not
 * enumerated: "Other user" is for them). David 2026-11-13: local accounts
 * could only be typed in. SG_GREETER_PASSWD: another passwd file (the gate). */
static int local_users( char names[][64], int max )
{
    const char *alt = getenv( "SG_GREETER_PASSWD" );
    FILE *f = fopen( alt && *alt ? alt : "/etc/passwd", "r" );
    struct passwd *pw;
    int n = 0;
    if (!f) return 0;
    while (n < max && (pw = fgetpwent( f )))
    {
        const char *sh = pw->pw_shell ? pw->pw_shell : "";
        if (pw->pw_uid < 1000 || pw->pw_uid >= 60000) continue;
        if (!sh[0] || strstr( sh, "nologin" ) || strstr( sh, "/false" )) continue;
        if (strlen( pw->pw_name ) >= 64) continue;
        snprintf( names[n++], 64, "%s", pw->pw_name );
    }
    fclose( f );
    return n;
}

static int to_greeter = -1;    /* we write, greeter reads  */
static int from_greeter = -1;  /* greeter writes, we read  */

static void logmsg( const char *fmt, ... )
{
    va_list ap;
    va_start( ap, fmt );
    fputs( "[sg-greet-bridge] ", stderr );
    vfprintf( stderr, fmt, ap );
    fputc( '\n', stderr );
    va_end( ap );
}

/* --- greetd IPC ---------------------------------------------------------- */

static int greetd_connect( void )
{
    const char *path = getenv( "GREETD_SOCK" );
    struct sockaddr_un addr;
    int fd;

    if (!path) { logmsg( "GREETD_SOCK is not set; not running under greetd" ); return -1; }
    if ((fd = socket( AF_UNIX, SOCK_STREAM, 0 )) < 0) return -1;
    memset( &addr, 0, sizeof(addr) );
    addr.sun_family = AF_UNIX;
    snprintf( addr.sun_path, sizeof(addr.sun_path), "%s", path );
    if (connect( fd, (struct sockaddr *)&addr, sizeof(addr) ) < 0)
    {
        logmsg( "connect %s: %s", path, strerror(errno) );
        close( fd );
        return -1;
    }
    return fd;
}

static int write_all( int fd, const void *buf, size_t len )
{
    const char *p = buf;
    while (len)
    {
        ssize_t n = write( fd, p, len );
        if (n <= 0) { if (errno == EINTR) continue; return -1; }
        p += n; len -= (size_t)n;
    }
    return 0;
}

static int read_all( int fd, void *buf, size_t len )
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

/* greetd frames every message with a native-endian uint32 length. */
static int greetd_send( const char *json )
{
    uint32_t len = (uint32_t)strlen( json );
    if (write_all( greetd_fd, &len, sizeof(len) ) < 0) return -1;
    return write_all( greetd_fd, json, len );
}

static char *g_pending;   /* a message read ahead (the live sign-in) */

static char *greetd_recv( void )
{
    uint32_t len;
    char *buf;

    if (g_pending) { buf = g_pending; g_pending = NULL; return buf; }
    if (read_all( greetd_fd, &len, sizeof(len) ) < 0) return NULL;
    if (len > (1u << 20)) return NULL;
    if (!(buf = malloc( len + 1 ))) return NULL;
    if (read_all( greetd_fd, buf, len ) < 0) { free( buf ); return NULL; }
    buf[len] = 0;
    return buf;
}

/* Escape for a JSON string literal. Passwords reach greetd through here, so
 * every byte that could end the string early has to be handled. */
static void json_escape( const char *in, char *out, size_t max )
{
    size_t o = 0;
    for (; *in && o + 7 < max; in++)
    {
        unsigned char c = (unsigned char)*in;
        switch (c)
        {
        case '"':  memcpy( out + o, "\\\"", 2 ); o += 2; break;
        case '\\': memcpy( out + o, "\\\\", 2 ); o += 2; break;
        case '\n': memcpy( out + o, "\\n", 2 );  o += 2; break;
        case '\r': memcpy( out + o, "\\r", 2 );  o += 2; break;
        case '\t': memcpy( out + o, "\\t", 2 );  o += 2; break;
        default:
            if (c < 0x20) o += (size_t)snprintf( out + o, max - o, "\\u%04x", c );
            else out[o++] = (char)c;
        }
    }
    out[o] = 0;
}

/* Enough JSON to read greetd's replies: find "key":"value" or "key":"..." and
 * copy the value out, undoing the escapes greetd may have put in. */
static int json_string( const char *json, const char *key, char *out, size_t max )
{
    char pat[64];
    const char *p;
    size_t o = 0;

    snprintf( pat, sizeof(pat), "\"%s\"", key );
    if (!(p = strstr( json, pat ))) return 0;
    p += strlen( pat );
    while (*p == ' ' || *p == ':') p++;
    if (*p != '"') return 0;
    p++;
    while (*p && *p != '"' && o + 1 < max)
    {
        if (*p == '\\' && p[1])
        {
            p++;
            switch (*p)
            {
            case 'n': out[o++] = '\n'; break;
            case 'r': out[o++] = '\r'; break;
            case 't': out[o++] = '\t'; break;
            default:  out[o++] = *p;   break;
            }
            p++;
        }
        else out[o++] = *p++;
    }
    out[o] = 0;
    return 1;
}

/* --- talking to the greeter ---------------------------------------------- */

static void to_ui( const char *fmt, ... )
{
    char buf[2048];
    va_list ap;
    int n;

    va_start( ap, fmt );
    n = vsnprintf( buf, sizeof(buf) - 2, fmt, ap );
    va_end( ap );
    if (n < 0) return;
    if (to_greeter < 0) { logmsg( "%s", buf ); return; }   /* no greeter: signing in the live account */
    buf[n++] = '\n';
    write_all( to_greeter, buf, (size_t)n );
}

static int from_ui( char *buf, size_t max )
{
    size_t i = 0;
    while (i < max - 1)
    {
        char c;
        ssize_t n = read( from_greeter, &c, 1 );
        if (n <= 0) { if (n < 0 && errno == EINTR) continue; return 0; }
        if (c == '\n') break;
        if (c != '\r') buf[i++] = c;
    }
    buf[i] = 0;
    return 1;
}

/* --- the exchange -------------------------------------------------------- */

/* greetd's error, as a sentence (see the "error" case) */
static const char *failure_words( const char *etype, const char *text )
{
    static const struct { const char *code, *words; } pam[] = {
        { "AUTH_ERR", "The user name or password is incorrect. Try again." },
        { "USER_UNKNOWN", "The user name or password is incorrect. Try again." },
        { "PERM_DENIED", "The user name or password is incorrect. Try again." },
        { "MAXTRIES", "Too many attempts. Wait a moment, then try again." },
        { "ACCT_EXPIRED", "Your account has expired. Ask your administrator." },
        { "NEW_AUTHTOK_REQD", "Your password must be changed. Ask your administrator." },
        { "AUTHINFO_UNAVAIL", "Sign-in is not available right now. Try again later." },
    };
    size_t i;
    if (!strcmp( etype, "auth_error" )) return "The user name or password is incorrect. Try again.";
    for (i = 0; i < sizeof(pam) / sizeof(pam[0]); i++)
        if (strstr( text, pam[i].code )) return pam[i].words;
    if (!strncmp( text, "pam_", 4 ) || strstr( text, "PAM" ))
        return "Sign-in did not work. Try again, or ask your administrator.";
    return text;
}

/* Whether this person has a session of their own running for Remote Desktop (sg-rdp-authd's unit, there while
 * several people have accounts here): one person has one session (ledger i1881). systemd answers anyone. */
static int remote_session( const char *user )
{
#ifdef SG_MUTANT_CONSOLE_SECOND_SESSION
    return 0;
#else
    const char *systemctl = getenv( "SG_GREETER_SYSTEMCTL" );
    const struct passwd *pw = getpwnam( user );
    char unit[64];
    int status = 0;
    pid_t pid;

    if (!pw) return 0;
    snprintf( unit, sizeof(unit), "sg-rdp-session-%u.service", (unsigned)pw->pw_uid );
    if ((pid = fork()) < 0) return 0;
    if (!pid)
    {
        int null = open( "/dev/null", O_RDWR );
        if (null >= 0) { dup2( null, 0 ); dup2( null, 1 ); dup2( null, 2 ); }
        execl( systemctl ? systemctl : "/usr/bin/systemctl", "systemctl", "is-active", "--quiet", unit, (char *)NULL );
        _exit( 127 );
    }
    while (waitpid( pid, &status, 0 ) < 0 && errno == EINTR) ;
    return WIFEXITED( status ) && !WEXITSTATUS( status );
#endif
}

/* Drives one greetd message and tells the UI what happened. Returns 1 when the
 * session has started and we are done. */


static int handle_greetd_reply( const char *cmd_for_session )
{
    char *msg = greetd_recv();
    char type[64], text[1024], kind[32];
    int done = 0;

    if (!msg) { to_ui( "ERROR The login service closed the connection." ); return -1; }

    if (!json_string( msg, "type", type, sizeof(type) )) { free( msg ); return 0; }

    if (!strcmp( type, "auth_message" ))
    {
        json_string( msg, "auth_message", text, sizeof(text) );
        json_string( msg, "auth_message_type", kind, sizeof(kind) );
        if (!strcmp( kind, "secret" ))      to_ui( "PROMPT_SECRET %s", text );
        else if (!strcmp( kind, "visible" )) to_ui( "PROMPT_VISIBLE %s", text );
        else if (!strcmp( kind, "error" ))   to_ui( "ERROR %s", text );
        else                                 to_ui( "INFO %s", text );
    }
    else if (!strcmp( type, "success" ))
    {
        /* greetd answers "success" to each step; the session only starts once
         * we ask it to, which is what this second exchange is for. */
        if (cmd_for_session && remote_session( session_user ))
        {
            logmsg( "%s has a session on a remote connection: not signed in a second time", session_user );
            to_ui( "FAILURE You are already signed in on a remote connection. Connect with Remote Desktop and sign out there first." );
            greetd_send( "{\"type\":\"cancel_session\"}" );
            free( greetd_recv() );
        }
        else if (cmd_for_session)
        {
            char buf[2048], esc[1024];
            json_escape( cmd_for_session, esc, sizeof(esc) );
            snprintf( buf, sizeof(buf),
                      "{\"type\":\"start_session\",\"cmd\":[\"%s\"],\"env\":[]}", esc );
            if (greetd_send( buf ) < 0) { to_ui( "ERROR Could not start the session." ); free( msg ); return -1; }
            free( msg );
            msg = greetd_recv();
            if (msg && json_string( msg, "type", type, sizeof(type) ) && !strcmp( type, "success" ))
            {
                to_ui( "SUCCESS" );
#ifndef SG_MUTANT_NO_LAST_USER
                remember_user( session_user );
#endif
                done = 1;
            }
            else
            {
                if (msg && json_string( msg, "description", text, sizeof(text) ))
                    to_ui( "FAILURE %s", text );
                else to_ui( "FAILURE The session could not be started." );
            }
        }
        else done = 1;
    }
    else if (!strcmp( type, "error" ))
    {
        char etype[64];
        json_string( msg, "error_type", etype, sizeof(etype) );
        if (!json_string( msg, "description", text, sizeof(text) ))
            snprintf( text, sizeof(text), "Authentication failed." );
        /* Words a person understands, never PAM's codes: greetd's "error"
         * for an unknown user was "pam_authenticate: AUTH_ERR", shown as it
         * came. Wrong credentials (auth_error, or PAM saying so) are
         * Windows' sentence; the greeter says "password" alone at the lock
         * screen. Anything else is the service itself being unhappy, and
         * saying so -- without its internals -- saves a lot of guessing. */
        to_ui( "FAILURE %s", failure_words( etype, text ) );
        greetd_send( "{\"type\":\"cancel_session\"}" );
        free( greetd_recv() );
    }
    free( msg );
    return done;
}

/* greetd's next message, when it is an auth_message (its kind into KIND);
 * anything else is kept for handle_greetd_reply (g_pending) */

static char *greetd_peek_auth_message( char *kind, size_t len )
{
    char *msg = greetd_recv();
    char type[64];

    if (!msg) return NULL;
    if (json_string( msg, "type", type, sizeof(type) ) && !strcmp( type, "auth_message" ))
    {
        if (!json_string( msg, "auth_message_type", kind, len )) snprintf( kind, len, "?" );
        return msg;
    }
    g_pending = msg;
    return NULL;
}

/* The live session: "Try Stained Glass OS" on the installation media signs
 * in its live account, which has no password, with no greeter at all. Only
 * on a live boot (the media's "live" entry) and only that account -- the
 * account exists only there, made at boot in the volatile overlay -- and PAM
 * still decides: an account that asks for a password is not signed in. */
static int autologin( const char *user, const char *session_cmd )
{
    char cmdline[4096] = "", buf[512], *tok, *save = NULL;
#ifdef SG_TEST_CMDLINE   /* test builds only (test/live-autologin-test.sh) */
    FILE *f = fopen( SG_TEST_CMDLINE, "r" );
#else
    FILE *f = fopen( "/proc/cmdline", "r" );
#endif
    int live = 0, r;

    if (f) { if (!fgets( cmdline, sizeof(cmdline), f )) cmdline[0] = 0; fclose( f ); }
    for (tok = strtok_r( cmdline, " \n", &save ); tok; tok = strtok_r( NULL, " \n", &save ))
        if (!strcmp( tok, "systemd.volatile=overlay" )) live = 1;
    if (!live || strcmp( user, "live" ))
    {
        logmsg( "automatic sign-in is only for the live account on a live boot" );
        return 1;
    }
    if ((greetd_fd = greetd_connect()) < 0) return 1;
    snprintf( buf, sizeof(buf), "{\"type\":\"create_session\",\"username\":\"%s\"}", user );
    if (greetd_send( buf ) < 0) return 1;
#ifndef SG_MUTANT_AUTOLOGIN_NO_ANSWER
    /* A module after the password asks for it again: pam_exec's
     * expose_authtok (the keyring's sg-keyring-first, 0.1.0-148) when
     * pam_unix let the passwordless account in without one. The answer is
     * the password the account has -- none; pam_unix has already decided
     * (an account with a password is asked by pam_unix first, and an empty
     * answer fails it). Before, the live session never started ("Try
     * Stained Glass OS" brought Setup back: release s20). */
    {
        int i;
        for (i = 0; i < 4; i++)
        {
            char *msg = greetd_peek_auth_message( buf, sizeof(buf) );
            if (!msg) break;
            free( msg );
            logmsg( "the live account was asked for a password (%s): none", buf );
            if (greetd_send( "{\"type\":\"post_auth_message_response\",\"response\":\"\"}" ) < 0) return 1;
        }
    }
#endif
    if ((r = handle_greetd_reply( session_cmd )) > 0)
    {
        logmsg( "signed in the live session" );
        return 0;
    }
    logmsg( "the live account was not signed in" );
    greetd_send( "{\"type\":\"cancel_session\"}" );
    free( greetd_recv() );
    return 1;
}

int main( int argc, char **argv )
{
    const char *session_cmd = (argc > 1) ? argv[1] : "/usr/bin/sg-session-start";
    const char *greeter_cmd = (argc > 2) ? argv[2] : NULL;
    int up[2], down[2];
    pid_t child;
    char line[2048];

    if (getenv( "SG_GREET_AUTOLOGIN" )) return autologin( getenv( "SG_GREET_AUTOLOGIN" ), session_cmd );
    if (!greeter_cmd) { logmsg( "usage: sg-greet-bridge <session-cmd> <greeter-cmd>" ); return 2; }
    if ((greetd_fd = greetd_connect()) < 0) return 1;
    if (pipe( up ) < 0 || pipe( down ) < 0) { logmsg( "pipe: %s", strerror(errno) ); return 1; }

    if ((child = fork()) < 0) { logmsg( "fork: %s", strerror(errno) ); return 1; }
    if (!child)
    {
        /* The greeter reads down[0] as stdin and writes up[1] as stdout. Its
         * stderr is left alone so Wine's own diagnostics still reach the
         * journal instead of being parsed as protocol. */
        dup2( down[0], STDIN_FILENO );
        dup2( up[1], STDOUT_FILENO );
        close( up[0] ); close( up[1] ); close( down[0] ); close( down[1] );
        execl( "/bin/sh", "sh", "-c", greeter_cmd, (char *)NULL );
        _exit( 127 );
    }
    close( up[1] ); close( down[0] );
    from_greeter = up[0];
    to_greeter   = down[1];

    while (from_ui( line, sizeof(line) ))
    {
        if (!strncmp( line, "HELLO", 5 ))
        {
            /* The greeter says HELLO once its window exists: the moment it can
             * take input. Logged so anything waiting to sign in -- the boot
             * gate, an RMM tool -- has a real readiness signal, not a sleep. */
            char last[256];
            logmsg( "greeter ready" );
            to_ui( "READY" );
            last_user( last, sizeof(last) );
            if (last[0]) to_ui( "LASTUSER %s", last );
#ifndef SG_MUTANT_NO_LOCAL_USERS
            {
                char names[8][64];
                int i, n = local_users( names, 8 );
                if (n >= 2) for (i = 0; i < n; i++) to_ui( "LOCALUSER %s", names[i] );
            }
#endif
        }
        else if (!strncmp( line, "USER ", 5 ))
        {
            char buf[1024], esc[512];
            json_escape( line + 5, esc, sizeof(esc) );
            snprintf( session_user, sizeof(session_user), "%s", line + 5 );
            snprintf( buf, sizeof(buf), "{\"type\":\"create_session\",\"username\":\"%s\"}", esc );
            if (greetd_send( buf ) < 0) { to_ui( "ERROR The login service is unavailable." ); break; }
            if (handle_greetd_reply( session_cmd ) > 0) break;
        }
        else if (!strncmp( line, "CANCEL", 6 ))
        {
            /* "Other user" while the last one's password was asked for */
            greetd_send( "{\"type\":\"cancel_session\"}" );
            free( greetd_recv() );
        }
        else if (!strncmp( line, "REPLY ", 6 ))
        {
            char buf[2048], esc[1024];
            json_escape( line + 6, esc, sizeof(esc) );
            snprintf( buf, sizeof(buf),
                      "{\"type\":\"post_auth_message_response\",\"response\":\"%s\"}", esc );
            /* The password is in these buffers and nowhere else; clear both as
             * soon as greetd has it. */
            if (greetd_send( buf ) < 0) { to_ui( "ERROR The login service is unavailable." ); break; }
            memset( buf, 0, sizeof(buf) );
            memset( esc, 0, sizeof(esc) );
            memset( line, 0, sizeof(line) );
            if (handle_greetd_reply( session_cmd ) > 0) break;
        }
        memset( line, 0, sizeof(line) );
    }

    /* greetd starts the session itself once start_session succeeds, so the
     * greeter's job is over; let it close before we go. */
    close( to_greeter );
    waitpid( child, NULL, 0 );
    return 0;
}
