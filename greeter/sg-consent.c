/* The elevation consent prompt (the permission prompt), ADR 0012.
 *
 * Runs on the compositor's secure surface: its own X server on the privileged
 * socket, while the compositor shows and sends input to nothing else (SECURE
 * mode). Programs in the user's session can neither see it, click it, nor type
 * into it. sg-brokerd starts it (through sg-consent-ui) and decides; this
 * program only asks.
 *
 *   sg-consent.exe /consent admin <requester> <program...>
 *       An administrator asked: Yes / No.
 *   sg-consent.exe /consent cred <requester> <program...>
 *       A standard user asked: an administrator's name and password.
 *   sg-consent.exe /consent capture <program>|- control
 *       Screen sharing's remote control (xdg-desktop-portal-sg): a program
 *       in this session asks to use the keyboard and pointer, with the
 *       screen -- remote support, a remote desktop server: Yes / No.
 *   sg-consent.exe /consent shadow <requester> view|control
 *       Over Remote Desktop, <requester> (an administrator) asks to see --
 *       or see and control -- this session, which stays at the console
 *       (console shadow, E1 pattern A): Yes / No, answered by the person at
 *       the console.
 *
 * Protocol on the pipes it was started with, line-based:
 *
 *   -> ALLOW                      (admin mode) Yes
 *   -> CRED <user>\t<password>    (cred mode) credentials to check
 *   -> DENY                       No, Escape, or closed
 *   <- FAILURE <text>             (cred mode) rejected; ask again
 *   <- DONE                       finished; exit
 *
 * Keys: Escape denies; Enter presses the focused button (No, to start with, in
 * the Yes/No prompt) or, in a text field, submits; Tab, Left and Right move;
 * Alt+Y and Alt+N are the buttons' mnemonics. There is deliberately no bare-
 * letter shortcut: a stray key must never answer an elevation prompt. The keys
 * matter beyond convenience -- remote support drives this prompt with the
 * privileged virtual keyboard, and so does the gate.
 *
 * SPDX-License-Identifier: AGPL-3.0-or-later
 */
#include <windows.h>
#include <stdio.h>
#include <string.h>
#include <wintrust.h>
#include <softpub.h>
#include <wincrypt.h>
#include <stdlib.h>
#include <shlwapi.h>
#include "sg-ease.h"

#define ID_YES    201
#define ID_NO     202
#define ID_USER   203
#define ID_PASS   204
#define ID_STATUS 205
#define ID_EASE   206

#define PANEL_W 560
#define PANEL_H_ADMIN 334
#define PANEL_H_CRED  444

static HANDLE g_in, g_out;
static HWND g_main, g_user, g_pass, g_status, g_yes, g_no;
static HFONT g_font_big, g_font, g_font_bold;
static HBRUSH g_bg, g_panel, g_accent_br;
static BOOL g_cred_mode, g_shadow_mode, g_capture_mode, g_done, g_waiting;
static char g_requester[128], g_program[1024];
static RECT g_panel_rc;
static int g_main_w = 1, g_main_h = 1;   /* the main window's size as this program sees it */
static WPARAM g_armed;       /* the answer key whose press we saw */
static DWORD g_shown_at;

/* The panel: white, with the project's purple along the top -- the prompt's banner. */
static const COLORREF COL_DIM    = RGB(0x10, 0x10, 0x18);
static const COLORREF COL_PANEL  = RGB(0xFF, 0xFF, 0xFF);
static const COLORREF COL_ACCENT = RGB(0x7B, 0x2F, 0xBE);
static const COLORREF COL_TEXT   = RGB(0x1A, 0x1A, 0x1A);
static const COLORREF COL_SUBTLE = RGB(0x60, 0x60, 0x60);
static const COLORREF COL_ERR    = RGB(0xC4, 0x2B, 0x1C);

static void send_line( const char *fmt, ... )
{
    char buf[1024];
    va_list ap;
    DWORD written;
    int n;

    va_start( ap, fmt );
    n = vsnprintf( buf, sizeof(buf) - 1, fmt, ap );
    va_end( ap );
    if (n < 0 || n > (int)sizeof(buf) - 2) n = sizeof(buf) - 2;
    buf[n++] = '\n';
    WriteFile( g_out, buf, n, &written, NULL );
    SecureZeroMemory( buf, sizeof(buf) );
}

static BOOL read_line( char *buf, size_t max )
{
    size_t n = 0;
    DWORD got;
    char c;

    while (n + 1 < max)
    {
        if (!ReadFile( g_in, &c, 1, &got, NULL ) || !got) return FALSE;
        if (c == '\n') break;
        if (c != '\r') buf[n++] = c;
    }
    buf[n] = 0;
    return TRUE;
}

static void finish_why( const char *verdict, const char *why )
{
    if (g_done) return;
    fprintf( stderr, "sg-consent: %s (%s)\n", verdict ? verdict : "done", why );
    g_done = TRUE;
    if (verdict) send_line( "%s", verdict );
    PostMessageA( g_main, WM_CLOSE, 0, 0 );
}
#define finish( v ) finish_why( v, __func__ )

static void set_status( const char *text, BOOL error )
{
    SetWindowLongPtrA( g_status, GWLP_USERDATA, error );
    SetWindowTextA( g_status, text );
    InvalidateRect( g_status, NULL, TRUE );
}

static void submit_yes( void )
{
    char user[256], pass[256];

    if (g_done || g_waiting) return;
    if (!g_cred_mode) { finish( "ALLOW" ); return; }

    GetWindowTextA( g_user, user, sizeof(user) );
    GetWindowTextA( g_pass, pass, sizeof(pass) );
    if (!user[0]) { set_status( "Enter an administrator's user name.", TRUE ); SetFocus( g_user ); return; }
    if (strchr( user, '\t' ) || strchr( pass, '\t' ) || strchr( pass, '\n' ))
    {
        set_status( "That password cannot be used here.", TRUE );
        return;
    }
    g_waiting = TRUE;
    EnableWindow( g_yes, FALSE );
    /* what is being checked stays as it was while it is checked */
    SendMessageA( g_user, EM_SETREADONLY, TRUE, 0 );
    SendMessageA( g_pass, EM_SETREADONLY, TRUE, 0 );
    set_status( "Checking...", FALSE );
    send_line( "CRED %s\t%s", user, pass );
    SetWindowTextA( g_pass, "" );
    SecureZeroMemory( pass, sizeof(pass) );
}

#define WM_BROKER_LINE (WM_APP + 1)
#define WM_BROKER_EOF  (WM_APP + 2)

static DWORD WINAPI reader_thread( void *arg )
{
    HWND hwnd = arg;
    char line[1024];

    while (read_line( line, sizeof(line) ))
    {
        char *copy = _strdup( line );
        if (copy) PostMessageA( hwnd, WM_BROKER_LINE, 0, (LPARAM)copy );
    }
    PostMessageA( hwnd, WM_BROKER_EOF, 0, 0 );
    return 0;
}

static void handle_broker_line( char *line )
{
    if (!strncmp( line, "FAILURE ", 8 ))
    {
        g_waiting = FALSE;
        EnableWindow( g_yes, TRUE );
        SendMessageA( g_user, EM_SETREADONLY, FALSE, 0 );
        SendMessageA( g_pass, EM_SETREADONLY, FALSE, 0 );
        set_status( line + 8, TRUE );
        SetFocus( g_pass );
    }
    else if (!strncmp( line, "DONE", 4 ))
        finish( NULL );
}

static HWND make_label( HWND parent, const char *text, int x, int y, int w, int h, HFONT font, int id )
{
    HWND wnd = CreateWindowExA( 0, "STATIC", text, WS_CHILD | WS_VISIBLE | SS_LEFT,
                                x, y, w, h, parent, (HMENU)(INT_PTR)id, NULL, NULL );
    SendMessageA( wnd, WM_SETFONT, (WPARAM)font, TRUE );
    return wnd;
}

static LRESULT CALLBACK wndproc( HWND hwnd, UINT msg, WPARAM wp, LPARAM lp )
{
    switch (msg)
    {
    case WM_ERASEBKGND:
    {
        HDC dc = (HDC)wp;
        RECT rc, band;
        GetClientRect( hwnd, &rc );
        FillRect( dc, &rc, g_bg );
        FillRect( dc, &g_panel_rc, g_panel );
        band = g_panel_rc;
        band.bottom = band.top + 6;
        FillRect( dc, &band, g_accent_br );
        return 1;
    }
    case WM_CTLCOLORSTATIC:
    {
        HDC dc = (HDC)wp;
        HWND ctl = (HWND)lp;
        SetBkColor( dc, COL_PANEL );
        if (ctl == g_status)
            SetTextColor( dc, GetWindowLongPtrA( ctl, GWLP_USERDATA ) ? COL_ERR : COL_SUBTLE );
        else if (GetDlgCtrlID( ctl ) == 0x7ff) SetTextColor( dc, COL_SUBTLE );
        else SetTextColor( dc, COL_TEXT );
        return (LRESULT)g_panel;
    }
    case WM_DRAWITEM:
        if (wp == ID_EASE)
        {
            sg_ease_draw( (const DRAWITEMSTRUCT *)lp, COL_PANEL, RGB(0xD8, 0xD8, 0xD8), COL_TEXT );
            return TRUE;
        }
        break;
    case WM_COMMAND:
        if (LOWORD( wp ) == ID_EASE) { sg_ease_menu( hwnd, (HWND)lp ); return 0; }
        if (LOWORD( wp ) == ID_YES) submit_yes();
        else if (LOWORD( wp ) == ID_NO) finish_why( "DENY", "No button" );
        return 0;
    case WM_BROKER_LINE:
        handle_broker_line( (char *)lp );
        free( (char *)lp );
        return 0;
    case WM_BROKER_EOF:
        /* The broker went away: nothing can be granted any more. */
        g_done = TRUE;
        PostMessageA( hwnd, WM_CLOSE, 0, 0 );
        return 0;
    case WM_CLOSE:
        if (!g_done) { finish_why( "DENY", "WM_CLOSE" ); return 0; }
        DestroyWindow( hwnd );
        return 0;
    case WM_DESTROY:
        PostQuitMessage( 0 );
        return 0;
    }
    return DefWindowProcA( hwnd, msg, wp, lp );
}

/* The program's file name: the first word of the command (quoted or not),
 * without its folder */
static void program_name( char *out, size_t size )
{
    const char *p = g_program, *end, *base;
    size_t n;

    if (*p == '"') { p++; end = strchr( p, '"' ); }
    else end = strchr( p, ' ' );
    if (!end) end = p + strlen( p );
    for (base = p; p < end; p++) if (*p == '\\' || *p == '/') base = p + 1;
    n = (size_t)(end - base);
    if (!n) { snprintf( out, size, "%s", g_program ); return; }
    if (n >= size) n = size - 1;
    memcpy( out, base, n );
    out[n] = 0;
}

/* i1099 (c): the copy the broker made of a file this account cannot read
 * (the program, or the document it opens), for the name the command gives it:
 * SG_CONSENT_COPYn for SG_CONSENT_COPYn_OF. The signature checked is the
 * copy's -- the very file that then runs -- as Windows checks the file it is
 * asked to run. */
static BOOL copy_for( const WCHAR *name, WCHAR *copy, DWORD cch )
{
#ifndef SG_MUTANT_CONSENT_NO_COPY
    WCHAR of[MAX_PATH], key[32];
    int i;

    for (i = 1; i <= 2; i++)
    {
        swprintf( key, ARRAYSIZE(key), L"SG_CONSENT_COPY%d_OF", i );
        if (!GetEnvironmentVariableW( key, of, ARRAYSIZE(of) ) || lstrcmpiW( of, name )) continue;
        swprintf( key, ARRAYSIZE(key), L"SG_CONSENT_COPY%d", i );
        if (GetEnvironmentVariableW( key, copy, cch ) && copy[0]) return TRUE;
    }
#else
    (void)name; (void)copy; (void)cch;
#endif
    return FALSE;
}

static BOOL is_file_or_copy( const WCHAR *name )
{
    WCHAR copy[MAX_PATH];
    DWORD attr = GetFileAttributesW( name );
    return (attr != INVALID_FILE_ATTRIBUTES && !(attr & FILE_ATTRIBUTE_DIRECTORY)) || copy_for( name, copy, MAX_PATH );
}

/* The file the request would run, from the command: a quoted first word, else
 * the shortest run of words that names a file (C:\Program Files\x.exe -a, as
 * CreateProcess reads it), else a bare name on the search path. For msiexec,
 * the package it installs: that is what the person is asked about. */
static BOOL program_file( WCHAR *out, DWORD cch )
{
    WCHAR cmd[1024], *p, *end, save, *base;

    if (!MultiByteToWideChar( CP_ACP, 0, g_program, -1, cmd, ARRAYSIZE(cmd) )) return FALSE;
    p = cmd;
    if (*p == '"')
    {
        if (!(end = wcschr( ++p, '"' ))) return FALSE;
        *end++ = 0;
        lstrcpynW( out, p, cch );
    }
    else
    {
        for (end = p;; end++)
        {
            if (*end && *end != ' ') continue;
            save = *end; *end = 0;
            if (is_file_or_copy( p )) { lstrcpynW( out, p, cch ); *end = save; break; }
            *end = save;
            if (!*end)
            {
                /* no file by that name: a bare name on the search path */
                if ((end = wcschr( p, ' ' ))) *end++ = 0;
                else end = p + lstrlenW( p );
                if (!SearchPathW( NULL, p, L".exe", cch, out, NULL )) return FALSE;
                break;
            }
        }
        if (*end == ' ') end++;
    }
    for (base = out, p = out; *p; p++) if (*p == '\\' || *p == '/') base = p + 1;
    if (!lstrcmpiW( base, L"msiexec.exe" ) || !lstrcmpiW( base, L"msiexec" ))
    {
        /* /i, /package (or -i), then the package, quoted or one word */
        for (p = end; *p; p++)
        {
            int n;
            if ((*p != '/' && *p != '-') || (p > end && p[-1] != ' ')) continue;
            n = !_wcsnicmp( p + 1, L"package ", 8 ) ? 9 : !_wcsnicmp( p + 1, L"i ", 2 ) ? 3 : 0;
            if (!n) continue;
            p += n;
            while (*p == ' ') p++;
            if (*p == '"') { if ((end = wcschr( ++p, '"' ))) *end = 0; }
            else if ((end = wcschr( p, ' ' ))) *end = 0;
            lstrcpynW( out, p, cch );
            break;
        }
    }
    return is_file_or_copy( out );
}

/* Is the file one of the system's own programs: in the system folders,
 * directly in the Windows folder (not in its Temp), or in Stained Glass's
 * /usr/libexec/stained-glass? Only an administrator can put a file there. */
static BOOL is_system_file( const WCHAR *path )
{
    WCHAR full[MAX_PATH], dir[MAX_PATH], *base = NULL;
    UINT n;

    if (!GetFullPathNameW( path, MAX_PATH, full, &base ) || !base) return FALSE;
    base[-1] = 0;   /* full is now the folder */
    if ((n = GetSystemDirectoryW( dir, MAX_PATH )) && !lstrcmpiW( full, dir )) return TRUE;
    if ((n = GetSystemWow64DirectoryW( dir, MAX_PATH )) && !lstrcmpiW( full, dir )) return TRUE;
    if ((n = GetWindowsDirectoryW( dir, MAX_PATH )) && !lstrcmpiW( full, dir )) return TRUE;
#ifndef SG_MUTANT_CONSENT_LIBEXEC_UNKNOWN
    /* or one of Stained Glass's own programs: /usr/libexec/stained-glass, root's alone (SG Store's
     * elevated uninstall step, sg-store64.exe --elevated-uninstall-run, said "Publisher: Unknown") */
    {
        typedef char * (CDECL *unix_name_t)( const WCHAR * );
        static const char ours[] = "/usr/libexec/stained-glass/";
        unix_name_t unix_name = (unix_name_t)(void *)GetProcAddress( GetModuleHandleA( "kernel32.dll" ),
                                                                     "wine_get_unix_file_name" );
        char *name;
        BOOL ret = FALSE;

        base[-1] = '\\';   /* the whole path again */
        if (unix_name && (name = unix_name( full )))
        {
            ret = !strncmp( name, ours, sizeof(ours) - 1 ) && !strstr( name, "/../" );
            HeapFree( GetProcessHeap(), 0, name );
        }
        if (ret) return TRUE;
    }
#endif
    return FALSE;
}

/* The file's own description (its version information's FileDescription). */
static BOOL file_description( const WCHAR *path, char *out, size_t size )
{
    DWORD handle, len = GetFileVersionInfoSizeW( path, &handle );
    WORD *lang;
    WCHAR key[64], *desc;
    UINT n;
    BYTE *info;
    BOOL ok = FALSE;

    if (!len || !(info = malloc( len ))) return FALSE;
    if (GetFileVersionInfoW( path, 0, len, info ))
    {
        if (VerQueryValueW( info, L"\\VarFileInfo\\Translation", (void **)&lang, &n ) && n >= 4)
            swprintf( key, ARRAYSIZE(key), L"\\StringFileInfo\\%04x%04x\\FileDescription", lang[0], lang[1] );
        else
            lstrcpyW( key, L"\\StringFileInfo\\040904b0\\FileDescription" );
        if (VerQueryValueW( info, key, (void **)&desc, &n ) && n > 1 && desc[0])
            ok = WideCharToMultiByte( CP_ACP, 0, desc, -1, out, (int)size, NULL, NULL ) > 1;
    }
    free( info );
    return ok;
}

/* Who signed the file, if its signature is valid and its chain ends in a
 * root trusted for code signing (WinVerifyTrust, as Windows asks it). No
 * revocation or download: the prompt must not wait on the network. */
static BOOL verified_publisher( const WCHAR *path, char *out, size_t size )
{
    GUID action = WINTRUST_ACTION_GENERIC_VERIFY_V2;
    WINTRUST_FILE_INFO file = { sizeof(file) };
    WINTRUST_DATA data = { sizeof(data) };
    CRYPT_PROVIDER_DATA *prov;
    CRYPT_PROVIDER_SGNR *signer;
    CRYPT_PROVIDER_CERT *cert;
    BOOL ok = FALSE;

    file.pcwszFilePath = path;
    data.dwUIChoice = WTD_UI_NONE;
    data.fdwRevocationChecks = WTD_REVOKE_NONE;
    data.dwUnionChoice = WTD_CHOICE_FILE;
    data.pFile = &file;
    data.dwStateAction = WTD_STATEACTION_VERIFY;
    data.dwProvFlags = WTD_CACHE_ONLY_URL_RETRIEVAL | WTD_REVOCATION_CHECK_NONE;
    if (!WinVerifyTrust( (HWND)INVALID_HANDLE_VALUE, &action, &data ) &&
        (prov = WTHelperProvDataFromStateData( data.hWVTStateData )) &&
        (signer = WTHelperGetProvSignerFromChain( prov, 0, FALSE, 0 )) &&
        (cert = WTHelperGetProvCertFromChain( signer, 0 )))
        ok = CertGetNameStringA( cert->pCert, CERT_NAME_SIMPLE_DISPLAY_TYPE, 0, NULL, out, (DWORD)size ) > 1;
    data.dwStateAction = WTD_STATEACTION_CLOSE;
    WinVerifyTrust( (HWND)INVALID_HANDLE_VALUE, &action, &data );
    return ok;
}

/* The name in bold and the publisher line, as Windows' prompt shows them: a
 * signed program by its own description and its verified publisher; an
 * unsigned one by its file name -- what it says about itself is not
 * trusted -- and "Publisher: Unknown"; the system's own programs as the
 * system's. A Linux program (pkexec) has no publisher line. */
struct description { char name[260], publisher[300]; };
#ifndef SG_MUTANT_CONSENT_SHORT_WAIT
#define DESCRIBE_WAIT_MS 30000
#else
#define DESCRIBE_WAIT_MS 4000
#endif
static struct description g_desc;

/* fills its own copy: one that times out keeps writing only there */
static DWORD WINAPI describe_thread( void *arg )
{
    struct description *d = arg;
    WCHAR path[MAX_PATH], copy[MAX_PATH];
    const WCHAR *check = path;
    char who[256];

    if (!program_file( path, MAX_PATH )) return 0;
    if (copy_for( path, copy, MAX_PATH )) check = copy;
    WideCharToMultiByte( CP_ACP, 0, PathFindFileNameW( path ), -1, d->name, sizeof(d->name), NULL, NULL );
    {   /* the gate: a verification as slow as a large installer's first read */
        char delay[16];
        if (GetEnvironmentVariableA( "SG_CONSENT_TEST_VERIFY_DELAY_MS", delay, sizeof(delay) )) Sleep( atoi( delay ) );
    }
    if (is_system_file( path ))
        snprintf( d->publisher, sizeof(d->publisher), "Publisher: Stained Glass (part of the system)" );
#ifndef SG_MUTANT_CONSENT_TRUSTS_UNSIGNED
    else if (verified_publisher( check, who, sizeof(who) ))
#else
    else if (lstrcpyA( who, "anyone" ))
#endif
    {
        snprintf( d->publisher, sizeof(d->publisher), "Verified publisher: %s", who );
        file_description( check, d->name, sizeof(d->name) );
    }
    else
        snprintf( d->publisher, sizeof(d->publisher), "Publisher: Unknown" );
    return 0;
}

static void describe_program( void )
{
    struct description *d;
    HANDLE thread;

    program_name( g_desc.name, sizeof(g_desc.name) );
    g_desc.publisher[0] = 0;
    if (g_program[0] == '/') return;   /* a Linux program */
    if (!(d = calloc( 1, sizeof(*d) ))) return;
    lstrcpyA( d->name, g_desc.name );
    /* Windows' prompt waits for the check. Hashing a large installer just
     * downloaded reads it all from disk: Dropbox's 300 MB one took 5.5 s on
     * qa5 (1.4 s once cached), and a 4 s limit called it "Publisher: Unknown".
     * Half a minute at most; the prompt shows either way. */
    if ((thread = CreateThread( NULL, 0, describe_thread, d, 0, NULL )))
    {
        if (WaitForSingleObject( thread, DESCRIBE_WAIT_MS ) == WAIT_OBJECT_0) { g_desc = *d; free( d ); }
        else snprintf( g_desc.publisher, sizeof(g_desc.publisher), "Publisher: Unknown" );   /* d stays the thread's */
        CloseHandle( thread );
    }
    else free( d );
}

/* The program's command, as it was handed over: argument index and those
 * after it, unescaped as CommandLineToArgvW reads Wine's command line. The
 * command was cut at its first quote: Wine writes a quote inside an argument
 * as \", which the prompt then showed (sg-brokerd showed quotes as "?"). */
static BOOL program_from_argv( int index )
{
    WCHAR **argv;
    int argc, i;
    size_t n = 0;

#ifdef SG_MUTANT_CONSENT_RAW_PROGRAM
    return FALSE;
#endif
    if (!(argv = CommandLineToArgvW( GetCommandLineW(), &argc ))) return FALSE;
    if (argc <= index) { LocalFree( argv ); return FALSE; }
    g_program[0] = 0;
    for (i = index; i < argc && n + 1 < sizeof(g_program); i++)
    {
        int got;
        if (i > index) g_program[n++] = ' ';
        got = WideCharToMultiByte( CP_ACP, 0, argv[i], -1, g_program + n, (int)(sizeof(g_program) - n), NULL, NULL );
        if (got <= 0) break;
        n += (size_t)got - 1;
    }
    g_program[n < sizeof(g_program) ? n : sizeof(g_program) - 1] = 0;
    LocalFree( argv );
    if (!g_program[0]) snprintf( g_program, sizeof(g_program), "(unknown program)" );
    return TRUE;
}

/* Parse "/consent admin|cred <requester> <program...>". */
static BOOL parse_cmdline( const char *cmd )
{
    const char *p;
    size_t n;

    if (!cmd || strncmp( cmd, "/consent ", 9 )) return FALSE;
    p = cmd + 9;
    if (!strncmp( p, "admin ", 6 )) { g_cred_mode = FALSE; p += 6; }
    else if (!strncmp( p, "cred ", 5 )) { g_cred_mode = TRUE; p += 5; }
    else if (!strncmp( p, "shadow ", 7 )) { g_cred_mode = FALSE; g_shadow_mode = TRUE; p += 7; }
    else if (!strncmp( p, "capture ", 8 )) { g_cred_mode = FALSE; g_capture_mode = TRUE; p += 8; }
    else return FALSE;
    n = strcspn( p, " " );
    if (!n || n >= sizeof(g_requester)) return FALSE;
    memcpy( g_requester, p, n );
    g_requester[n] = 0;
    p += n;
    while (*p == ' ') p++;
    snprintf( g_program, sizeof(g_program), "%s", *p ? p : "(unknown program)" );
    /* Wine quotes an argument that has spaces in it. */
    n = strlen( g_program );
    if (n >= 2 && g_program[0] == '"' && g_program[n - 1] == '"')
    {
        memmove( g_program, g_program + 1, n - 2 );
        g_program[n - 2] = 0;
    }
    /* exe, /consent, mode, requester, program */
    program_from_argv( 4 );
    return TRUE;
}

/* "Program location: <command>" in its box (LOC_W x LOC_H, wrapped as the
 * label wraps it). A long one used to be cut at the box's bottom edge --
 * Notepad++'s installer from a Temp folder showed "...005a389a\np", without
 * its file name. As Windows' prompt does, the middle of a path gives way
 * ("C:\Users\...\Temp\npp.8.6.Installer.x64.exe"); the program's file name is
 * never cut. Each argument's path gives way too (msiexec /i <package>); only
 * when every folder is gone do trailing arguments end in "...". */
#define LOC_W (PANEL_W - 48)
#define LOC_H 56
#define LOC_FMT (DT_WORDBREAK | DT_EDITCONTROL | DT_NOPREFIX | DT_EXPANDTABS)
#define LOC_PREFIX "Program location: "

struct loc_piece { const char *s; int len; BOOL dir, elided; int token; };

static BOOL loc_fits( HDC dc, const char *text )
{
    RECT rc = { 0, 0, LOC_W, 0 };
    DrawTextA( dc, text, -1, &rc, LOC_FMT | DT_CALCRECT );
    return rc.bottom <= LOC_H && rc.right <= LOC_W;
}

static void loc_render( const struct loc_piece *p, int n, char *out, size_t size )
{
    size_t o = 0;
    int i;

    for (i = 0; i < n; i++)
    {
        const char *s = p[i].s;
        int len = p[i].len;
        if (p[i].elided)
        {
            if (i && p[i - 1].elided) continue;   /* a run of folders is one "..." */
            s = "...\\";
            len = 4;
        }
        if (o + len + 1 > size) break;
        memcpy( out + o, s, len );
        o += len;
    }
    out[o] = 0;
}

/* where the program's own path ends: a quoted one at its quote; an unquoted
 * one with blanks in it at the end of its ".exe" (as CreateProcess tries it),
 * else at the first blank */
static const char *program_end( const char *s )
{
    static const char *exts[] = { ".exe", ".com", ".msi", ".bat", ".cmd" };
    const char *blank = strchr( s, ' ' ), *q;
    unsigned int i;

    if (*s == '"') return (q = strchr( s + 1, '"' )) ? q + 1 : s + strlen( s );
    for (q = s; *q; q++)
        for (i = 0; i < ARRAYSIZE(exts); i++)
            if (!_strnicmp( q, exts[i], 4 ) && (!q[4] || q[4] == ' ')) return q + 4;
    return blank ? blank : s + strlen( s );
}

/* the command shown in the prompt's box, fitted */
static void fit_location( HDC dc, const char *program, char *out, size_t size )
{
    static struct loc_piece p[512];
    char buf[1200];
    const char *s = program;
    int n = 0, token = 0, i;

    snprintf( out, size, LOC_PREFIX "%s", program );
#ifdef SG_MUTANT_CONSENT_NO_ELIDE
    return;
#endif
    if (loc_fits( dc, out )) return;

    /* tokens (a quoted one whole), each cut at its backslashes: the folders
     * between the first piece (the drive, "/D=C:") and the last (the file) */
    while (*s && n < (int)ARRAYSIZE(p) - 2)
    {
        const char *end = s, *seg;
        BOOL quoted = FALSE;
        if (*s == ' ')
        {
            while (*end == ' ') end++;
            p[n].s = s; p[n].len = (int)(end - s); p[n].dir = p[n].elided = FALSE; p[n++].token = -1;
            s = end;
            continue;
        }
        if (!token) end = program_end( s );
        else while (*end && (quoted || *end != ' ')) { if (*end == '"') quoted = !quoted; end++; }
        token++;
        for (seg = s; seg < end && n < (int)ARRAYSIZE(p) - 1;)
        {
            const char *bs = memchr( seg, '\\', end - seg );
            const char *next = bs ? bs + 1 : end;
            p[n].s = seg; p[n].len = (int)(next - seg); p[n].elided = FALSE; p[n].token = token;
            /* a folder: between the first piece and the file after the last backslash */
            p[n].dir = bs && seg != s;
            n++;
            seg = next;
        }
        s = end;
    }

    /* fold the middle folder of the token with the most folder text left,
     * until it fits */
    for (;;)
    {
        int best_tok = 0, best_len = 0, t, first, last, count, k, pick = -1, mid;
        for (t = 1; t <= token; t++)
        {
            int len = 0;
            for (i = 0; i < n; i++) if (p[i].token == t && p[i].dir && !p[i].elided) len += p[i].len;
            if (len > best_len) { best_len = len; best_tok = t; }
        }
        if (!best_tok) break;
        for (first = -1, last = -1, count = 0, i = 0; i < n; i++)
            if (p[i].token == best_tok && p[i].dir) { if (first < 0) first = i; last = i; count++; }
        /* the folder nearest the middle that is still shown */
        mid = (first + last) / 2;
        for (k = 0; k <= count && pick < 0; k++)
        {
            if (mid - k >= first && p[mid - k].dir && !p[mid - k].elided) pick = mid - k;
            else if (mid + k <= last && p[mid + k].dir && !p[mid + k].elided) pick = mid + k;
        }
        if (pick < 0) break;
        p[pick].elided = TRUE;
        memcpy( buf, LOC_PREFIX, sizeof(LOC_PREFIX) - 1 );
        loc_render( p, n, buf + sizeof(LOC_PREFIX) - 1, sizeof(buf) - sizeof(LOC_PREFIX) + 1 );
        snprintf( out, size, "%s", buf );
        if (loc_fits( dc, out )) return;
    }

    /* still too long: the arguments' end gives way, never the program */
    {
        size_t keep = sizeof(LOC_PREFIX) - 1, len = strlen( out );
        char prog[1200];
        for (i = 0; i < n && p[i].token == 1; i++) ;   /* the program token, as shown */
        loc_render( p, i, prog, sizeof(prog) );
        keep += strlen( prog );
        snprintf( buf, sizeof(buf), "%s", out );
        while (len > keep)
        {
            len--;
            snprintf( out, size, "%.*s...", (int)len, buf );
            if (loc_fits( dc, out )) return;
        }
        snprintf( out, size, "%.*s", (int)keep, buf );
    }
}

static HFONT location_font( void )
{
    return CreateFontA( -15, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, "Segoe UI" );
}


/* GitHub #37: Windows shows the prompt over a dimmed picture of the desktop. The
 * compositor took that picture as the prompt came (it never leaves the compositor);
 * this tells it where the prompt's windows are -- the panel, and any other window
 * shown on this prompt's screen (the On-Screen Keyboard, a menu) -- and it shows the
 * picture, dimmed, everywhere else on the prompt's screen (sg-lockctl SECURERECT,
 * the compositor's control socket, SG_LOCK_CONTROL from sg-brokerd). Only the look:
 * nothing about who answers, the input or the timeout. */
struct sg_rects { char text[512]; int n; };

static BOOL CALLBACK collect_rect( HWND hwnd, LPARAM lp )
{
    struct sg_rects *r = (struct sg_rects *)lp;
    RECT rc;
    size_t len = strlen( r->text );
    if (hwnd == g_main || !IsWindowVisible( hwnd ) || r->n >= 8 || !GetWindowRect( hwnd, &rc ) ||
        rc.right <= rc.left || rc.bottom <= rc.top) return TRUE;
    snprintf( r->text + len, sizeof(r->text) - len, " %ld %ld %ld %ld", rc.left, rc.top, rc.right - rc.left, rc.bottom - rc.top );
    r->n++;
    return TRUE;
}

static DWORD WINAPI secure_rect_thread( void *arg )
{
    char last[512] = "";
    (void)arg;
    if (!getenv( "SG_LOCK_CONTROL" )) return 0;
    /* the X server's pixels: this program is scaled by Wine (it is not DPI aware);
     * a DPI-aware thread reads the windows' real places */
    SetThreadDpiAwarenessContext( DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 );
    for (;;)
    {
        struct sg_rects r = { "", 0 };
        RECT whole;
#ifndef SG_MUTANT_CONSENT_NO_RECT
        GetWindowRect( g_main, &whole );
        {
            /* the panel, in the main window's own (scaled) coordinates: to the real ones */
            double fx = (double)(whole.right - whole.left) / g_main_w, fy = (double)(whole.bottom - whole.top) / g_main_h;
            snprintf( r.text, sizeof(r.text), "%ld %ld %ld %ld", whole.left + (long)(g_panel_rc.left * fx), whole.top + (long)(g_panel_rc.top * fy),
                      (long)((g_panel_rc.right - g_panel_rc.left) * fx + 0.999), (long)((g_panel_rc.bottom - g_panel_rc.top) * fy + 0.999) );
        }
        r.n = 1;
        EnumWindows( collect_rect, (LPARAM)&r );
#endif
        if (r.n && strcmp( r.text, last ))
        {
            char cmd[600];
            STARTUPINFOA si = { sizeof(si) };
            PROCESS_INFORMATION pi;
            SECURITY_ATTRIBUTES sa = { sizeof(sa), NULL, TRUE };
            /* its answer must not reach our standard output: that is the broker's pipe */
            HANDLE nul = CreateFileA( "NUL", GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, 0, NULL );
            BOOL ok;
            si.dwFlags = STARTF_USESTDHANDLES;
            si.hStdInput = si.hStdOutput = si.hStdError = nul;
            snprintf( cmd, sizeof(cmd), "\\\\?\\unix\\usr\\libexec\\stained-glass\\sg-lockctl SECURERECT %s", r.text );
            ok = nul != INVALID_HANDLE_VALUE && CreateProcessA( NULL, cmd, NULL, NULL, TRUE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi );
            if (nul != INVALID_HANDLE_VALUE) CloseHandle( nul );
            if (ok)
            {
                WaitForSingleObject( pi.hProcess, 3000 );
                CloseHandle( pi.hThread );
                CloseHandle( pi.hProcess );
                strcpy( last, r.text );
            }
        }
        Sleep( 250 );
    }
    return 0;
}

/* Where the panel goes (i1631). The prompt's X server is one screen over every monitor (a
 * rootful Xwayland the size of the whole layout), so its Wine has one monitor; centred on it, the
 * panel sat across the seam between two monitors. As Windows' consent prompt, it goes centred on
 * the display the requesting window is on, else on the main display. sg-consent-ui writes where
 * each monitor is (SG_LOCK_MONITORS: "x y w h name" lines, as the lock screen's), names the
 * requester's main display (SG_LOCK_MAIN) and passes where the requesting window's centre is
 * (SG_CONSENT_WINDOW: "x y" in ten-thousandths of the requester's screen, from the broker's
 * request). The file is in the layout's pixels and this program may be scaled (sg_ui_scale):
 * both go through the screen's share. With nothing usable: the middle of the whole screen. */
static void panel_place( int sw, int sh, int pw, int ph, int *px, int *py )
{
    const char *path = getenv( "SG_LOCK_MONITORS" ), *want = getenv( "SG_LOCK_MAIN" ), *win = getenv( "SG_CONSENT_WINDOW" );
    RECT mon[8], *on = NULL;
    char line[128], name[64];
    int x, y, w, h, n = 0, i, lw = 0, lh = 0, cx, cy;
    FILE *f;

    *px = (sw - pw) / 2;
    *py = (sh - ph) / 2;
#ifdef SG_MUTANT_CONSENT_ACROSS_SEAM
    return;
#endif
    if (!path || !*path || !(f = fopen( path, "r" ))) return;
    while (n < 8 && fgets( line, sizeof(line), f ))
    {
        name[0] = 0;
        if (sscanf( line, "%d %d %d %d %63s", &x, &y, &w, &h, name ) < 4 || w < 64 || h < 64 || x < 0 || y < 0 ||
            x > 65536 || y > 65536 || w > 65536 || h > 65536) continue;
        SetRect( &mon[n], x, y, x + w, y + h );
        if (x + w > lw) lw = x + w;
        if (y + h > lh) lh = y + h;
        if (!on && want && *want && !strcmp( name, want )) on = &mon[n];
        n++;
    }
    fclose( f );
    if (!n || sw <= 0 || sh <= 0) return;
    /* the requesting window's display, when it is on one */
#ifndef SG_MUTANT_CONSENT_IGNORES_WINDOW
    if (win && sscanf( win, "%d %d", &cx, &cy ) == 2 && cx >= 0 && cx <= 10000 && cy >= 0 && cy <= 10000)
    {
        POINT pt = { (LONG)((long long)cx * lw / 10000), (LONG)((long long)cy * lh / 10000) };
        for (i = 0; i < n; i++) if (PtInRect( &mon[i], pt )) { on = &mon[i]; break; }
    }
#endif
    /* else the main display; not named or not among them: the one at the layout's top-left, else the first */
    for (i = 0; !on && i < n; i++) if (!mon[i].left && !mon[i].top) on = &mon[i];
    if (!on) on = &mon[0];
    x = (int)((long long)on->left * sw / lw);
    y = (int)((long long)on->top * sh / lh);
    w = (int)((long long)(on->right - on->left) * sw / lw);
    h = (int)((long long)(on->bottom - on->top) * sh / lh);
    *px = x + (w > pw ? (w - pw) / 2 : 0);
    *py = y + (h > ph ? (h - ph) / 2 : 0);
}

int WINAPI WinMain( HINSTANCE inst, HINSTANCE prev, LPSTR cmdline, int show )
{
    WNDCLASSA wc = {0};
    MSG msg;
    int sw, sh;
    int ph, px, py, y;
    char line[1200];
    HWND first, wnd;
    HDESK desk;

    (void)prev; (void)show;
    g_in = GetStdHandle( STD_INPUT_HANDLE );
    g_out = GetStdHandle( STD_OUTPUT_HANDLE );
    /* "/describe <program...>": what the prompt would say about it (the gate) */
    if (cmdline && !strncmp( cmdline, "/describe ", 10 ))
    {
        size_t n;
        snprintf( g_program, sizeof(g_program), "%s", cmdline + 10 );
        n = strlen( g_program );
        if (n >= 2 && g_program[0] == '"' && g_program[n - 1] == '"')   /* as parse_cmdline */
        {
            memmove( g_program, g_program + 1, n - 2 );
            g_program[n - 2] = 0;
        }
        program_from_argv( 2 );   /* exe, /describe, program */
        describe_program();
        send_line( "name %s", g_desc.name );
        send_line( "publisher %s", g_desc.publisher );
        send_line( "location %s", g_program );
        {   /* and as the box shows it, in the box's font */
            HDC dc = CreateCompatibleDC( NULL );
            HFONT font = location_font(), old = SelectObject( dc, font );
            fit_location( dc, g_program, line, sizeof(line) );
            SelectObject( dc, old );
            DeleteObject( font );
            DeleteDC( dc );
            send_line( "shown %s", line );
        }
        return 0;
    }
    if (!parse_cmdline( cmdline ))
    {
        send_line( "DENY" );
        return 2;
    }

    /* A desktop of our own. Wine binds a desktop to the X server of the
     * explorer that first served it; the shared "Default" desktop would still
     * belong to the previous prompt's X server, already torn down, and its
     * death closed the next prompt a moment after it opened. A fresh desktop
     * gets an explorer on this prompt's own X server. */
    snprintf( line, sizeof(line), "sg-consent-%lu", GetCurrentProcessId() );
    if ((desk = CreateDesktopA( line, NULL, NULL, 0, GENERIC_ALL, NULL ))) SetThreadDesktop( desk );
    sw = GetSystemMetrics( SM_CXSCREEN );
    sh = GetSystemMetrics( SM_CYSCREEN );

    g_bg = CreateSolidBrush( COL_DIM );
    g_panel = CreateSolidBrush( COL_PANEL );
    g_accent_br = CreateSolidBrush( COL_ACCENT );
    g_font_big = CreateFontA( -22, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, "Segoe UI" );
    g_font = location_font();
    g_font_bold = CreateFontA( -16, 0, 0, 0, FW_SEMIBOLD, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, "Segoe UI" );

    wc.lpfnWndProc = wndproc;
    wc.hInstance = inst;
    wc.hCursor = LoadCursorA( NULL, (LPCSTR)IDC_ARROW );
    wc.lpszClassName = "SgConsent";
    RegisterClassA( &wc );

    ph = g_cred_mode ? PANEL_H_CRED : PANEL_H_ADMIN;
    panel_place( sw, sh, PANEL_W, ph, &px, &py );
    SetRect( &g_panel_rc, px, py, px + PANEL_W, py + ph );

    g_main = CreateWindowExA( WS_EX_TOPMOST, "SgConsent", g_shadow_mode ? "Remote Desktop request" :
                              g_capture_mode ? "Remote control request" : "Permission required",
                              WS_POPUP | WS_VISIBLE, 0, 0, sw, sh, NULL, NULL, inst, NULL );

    y = py + 22;
    if (g_capture_mode)
    {
        /* A program in this session -- remote support, a remote desktop
         * server -- asks for the keyboard and pointer (it can already see
         * the screen, as any program may). Its name is what the portal knew
         * of it, if anything. */
        if (!strcmp( g_requester, "-" )) snprintf( g_requester, sizeof(g_requester), "A program" );
        make_label( g_main, "Remote control", px + 24, y, PANEL_W - 48, 20, g_font, 0x7ff );
        y += 28;
        snprintf( line, sizeof(line), "%s wants to control your keyboard and mouse. Do you allow it?", g_requester );
        make_label( g_main, line, px + 24, y, PANEL_W - 48, 84, g_font_big, 0 );
        y += 90;
        make_label( g_main, "It will see your screen and can type and click along with you, as remote support does.",
                    px + 24, y, PANEL_W - 48, 40, g_font, 0x7ff );
        y += 44;
        make_label( g_main, "A coloured frame shows while it lasts. Ctrl+Alt+Del ends it.",
                    px + 24, y, PANEL_W - 48, 20, g_font, 0x7ff );
        y += 30;
    }
    else if (g_shadow_mode)
    {
        /* Someone asks, over Remote Desktop, to watch (or work in) this
         * session while its user stays here. The requester's name is the
         * account Remote Desktop signed in, not anything they typed. */
        BOOL control = !strcmp( g_program, "control" );
        make_label( g_main, "Remote Desktop", px + 24, y, PANEL_W - 48, 20, g_font, 0x7ff );
        y += 28;
        snprintf( line, sizeof(line), control ? "%s wants to view and control your session remotely. Do you accept?"
                                              : "%s wants to view your session remotely. Do you accept?", g_requester );
        make_label( g_main, line, px + 24, y, PANEL_W - 48, 84, g_font_big, 0 );
        y += 90;
        make_label( g_main, control ? "They will see your screen and can use the keyboard and mouse along with you."
                                    : "They will see everything on your screen, but cannot type or click.",
                    px + 24, y, PANEL_W - 48, 40, g_font, 0x7ff );
        y += 44;
        make_label( g_main, "A coloured frame shows while it lasts. Ctrl+Alt+Del ends it.",
                    px + 24, y, PANEL_W - 48, 20, g_font, 0x7ff );
        y += 30;
    }
    else
    {
        make_label( g_main, "Stained Glass needs your permission", px + 24, y, PANEL_W - 48, 20, g_font, 0x7ff );
        y += 28;
        make_label( g_main, "Do you want to allow this app to make changes to your device?",
                    px + 24, y, PANEL_W - 48, 56, g_font_big, 0 );
        y += 62;
        /* the program's name in bold, and the whole command below it, as
         * Windows' "Program location": a long one ("msiexec.exe /i C:\...\x.msi")
         * was cut to its first words */
        describe_program();
        make_label( g_main, g_desc.name, px + 24, y, PANEL_W - 48, 22, g_font_bold, 0 );
        y += 26;
        if (g_desc.publisher[0])
        {
            make_label( g_main, g_desc.publisher, px + 24, y, PANEL_W - 48, 20, g_font, 0x7ff );
            y += 24;
        }
        {
            HDC dc = GetDC( g_main );
            HFONT old = SelectObject( dc, g_font );
            fit_location( dc, g_program, line, sizeof(line) );
            SelectObject( dc, old );
            ReleaseDC( g_main, dc );
        }
        wnd = make_label( g_main, line, px + 24, y, LOC_W, LOC_H, g_font, 0x7ff );
        /* wrapped as fit_location measured it; a path's "&" is not a mnemonic */
        SetWindowLongA( wnd, GWL_STYLE, GetWindowLongA( wnd, GWL_STYLE ) | SS_EDITCONTROL | SS_NOPREFIX );
        InvalidateRect( wnd, NULL, TRUE );
        y += LOC_H + 4;
        snprintf( line, sizeof(line), "Requested by %s. It will run as an administrator.", g_requester );
        make_label( g_main, line, px + 24, y, PANEL_W - 48, 20, g_font, 0x7ff );
        y += 30;
    }

    if (g_cred_mode)
    {
        make_label( g_main, "To continue, enter an administrator user name and password.",
                    px + 24, y, PANEL_W - 48, 20, g_font, 0 );
        y += 28;
        g_user = CreateWindowExA( WS_EX_CLIENTEDGE, "EDIT", "", WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_AUTOHSCROLL,
                                  px + 24, y, PANEL_W - 48, 28, g_main, (HMENU)ID_USER, inst, NULL );
        SendMessageA( g_user, WM_SETFONT, (WPARAM)g_font, TRUE );
        y += 34;
        g_pass = CreateWindowExA( WS_EX_CLIENTEDGE, "EDIT", "",
                                  WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_PASSWORD | ES_AUTOHSCROLL,
                                  px + 24, y, PANEL_W - 48, 28, g_main, (HMENU)ID_PASS, inst, NULL );
        SendMessageA( g_pass, WM_SETFONT, (WPARAM)g_font, TRUE );
        y += 36;
    }

    g_status = make_label( g_main, "", px + 24, py + ph - 76, PANEL_W - 48, 20, g_font, ID_STATUS );
    g_yes = CreateWindowExA( 0, "BUTTON", "&Yes", WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_PUSHBUTTON,
                             px + PANEL_W - 24 - 2 * 120 - 10, py + ph - 48, 120, 32, g_main, (HMENU)ID_YES, inst, NULL );
    g_no = CreateWindowExA( 0, "BUTTON", "&No", WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_DEFPUSHBUTTON,
                            px + PANEL_W - 24 - 120, py + ph - 48, 120, 32, g_main, (HMENU)ID_NO, inst, NULL );
    SendMessageA( g_yes, WM_SETFONT, (WPARAM)g_font, TRUE );
    SendMessageA( g_no, WM_SETFONT, (WPARAM)g_font, TRUE );
    /* Ease of Access, bottom left of the panel: a keyboard for a computer
     * without one -- in this prompt's own X server and desktop (sg-ease.h) */
    if (g_cred_mode) sg_ease_button( g_main, px + 20, py + ph - 52, 40, ID_EASE, inst );

    CreateThread( NULL, 0, reader_thread, g_main, 0, NULL );
    if (g_cred_mode) sg_ease_start();
    g_shown_at = GetTickCount();
    SetForegroundWindow( g_main );
    g_main_w = sw > 0 ? sw : 1;
    g_main_h = sh > 0 ? sh : 1;
    CreateThread( NULL, 0, secure_rect_thread, NULL, 0, NULL );
    /* Safe default: in the Yes/No prompt focus rests on No, so a stray Enter
     * denies; with credentials it starts in the user name. */
    first = g_cred_mode ? g_user : g_no;
    SetFocus( first );

    while (GetMessageA( &msg, NULL, 0, 0 ) > 0)
    {
        /* Answers act on a key's release, and only for a key whose press
         * this prompt saw: a key already held when the prompt appeared --
         * which the compositor re-delivers as a press when the prompt's X
         * server gains focus -- must not answer it. That is how the previous
         * prompt's Escape used to decline the next one. Repeats never arm. */
        if ((msg.message == WM_KEYDOWN || msg.message == WM_SYSKEYDOWN) && !g_done)
        {
            BOOL repeat = (msg.lParam >> 30) & 1;
            switch (msg.wParam)
            {
            case VK_ESCAPE: case VK_RETURN: case 'Y': case 'N':
                if (msg.wParam >= 'A' && msg.message != WM_SYSKEYDOWN) break;   /* only Alt+Y / Alt+N */
                if (!repeat && GetTickCount() - g_shown_at > 250) g_armed = msg.wParam;
                continue;
            case VK_TAB: case VK_LEFT: case VK_RIGHT:
            {
                HWND focus = GetFocus();
                BOOL back;
                if (msg.wParam != VK_TAB && focus != g_yes && focus != g_no) break;
                back = msg.wParam == VK_LEFT || (msg.wParam == VK_TAB && GetKeyState( VK_SHIFT ) < 0);
                if ((focus = GetNextDlgTabItem( g_main, focus, back ))) SetFocus( focus );
                continue;
            }
            }
        }
        if ((msg.message == WM_KEYUP || msg.message == WM_SYSKEYUP) && !g_done && msg.wParam == g_armed)
        {
            HWND focus = GetFocus();
            g_armed = 0;
            switch (msg.wParam)
            {
            case VK_ESCAPE: finish_why( "DENY", "Escape" ); break;
            case 'N':       finish_why( "DENY", "Alt+N" ); break;
            case 'Y':       submit_yes(); break;
            case VK_RETURN:
                if (focus == g_no) finish_why( "DENY", "Enter on No" );
                else if (focus == g_yes || g_cred_mode) submit_yes();
                break;
            }
            continue;
        }
        TranslateMessage( &msg );
        DispatchMessageA( &msg );
    }
    return 0;
}
