/* The Stained Glass login screen.
 *
 * A Windows program, deliberately. RMM and remote-desktop tools are Windows
 * programs that attach to the console session and expect to find a Windows
 * login screen there; a Linux greeter is invisible to all of them, and a fleet
 * machine that cannot be reached when logged out is not supportable. See
 * ADR 0008.
 *
 * It does not decide anything. It collects what the user types and passes it
 * to sg-greet-bridge over the pipes it was started with; PAM, on the Linux
 * side, remains the only authority on whether a login succeeds.
 *
 * Protocol, line-based, greeter -> bridge and back:
 *
 *   <- READY                      bridge is up
 *   -> USER <name>                begin a session for this account
 *   <- PROMPT_SECRET <text>       ask for something, echo off
 *   <- PROMPT_VISIBLE <text>      ask for something, echo on
 *   -> REPLY <text>               the answer
 *   <- INFO <text> | ERROR <text> show this to the user
 *   <- SUCCESS                    authenticated; the session is starting
 *   <- FAILURE <text>             rejected; start again
 *   <- LASTUSER <name>            the last account signed in here: offered
 *                                 first, its password asked at once (Windows'
 *                                 login screen); "Other user" for anyone else
 *   -> CANCEL                     end the sign-in begun (Other user)
 *
 * SPDX-License-Identifier: AGPL-3.0-or-later
 */
#define COBJMACROS
#include <windows.h>
#include <wincodec.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include "sg-smooth.h"
#include "sg-ease.h"

#define ID_USER   101
#define ID_SECRET 102
#define ID_SUBMIT 103
#define ID_STATUS 104
#define ID_PROMPT 105
#define ID_POWER  106
#define ID_EASE   108
#define ID_OTHER  107
#define ID_LOCAL_FIRST 300   /* this computer's accounts, listed bottom left (LOCALUSER) */
#define ID_SAS_LOCK    110
#define ID_SAS_SIGNOUT 111
#define ID_SAS_TASKMGR 112
#define ID_SAS_CANCEL  113
#define ID_SHUTDOWN 201
#define ID_RESTART  202
#define ID_SLEEP    203
#define ID_HIBERNATE 204

static HANDLE g_in, g_out;
static HWND g_user, g_secret, g_submit, g_status, g_prompt, g_power;
static HFONT g_font_big, g_font, g_font_small;
static HBRUSH g_bg;
static HWND g_title;
/* The last account (LASTUSER): shown by name, its password asked at once;
 * g_user_label and the name box come back with "Other user" (g_other). */
static char g_last[256];
static BOOL g_last_mode;
static HWND g_user_label, g_other;
/* This computer's own accounts (LOCALUSER), listed bottom left above "Other
 * user" as Windows lists them: a click picks one, its password asked at once
 * (David 2026-11-13: local accounts could only be typed in) */
static char g_local[8][64];
static HWND g_local_btn[8];
static int g_nlocal;
static BOOL g_awaiting_secret = FALSE;
/* An answer sent and not yet taken or refused: the password box is greyed
 * and takes no typing until the service asks again, as Windows' login
 * screen takes none while it checks one (David 2026-11-13: after a wrong
 * password it let him type at once, then cleared that a second or two later
 * when the refusal came -- and Enter then sent what he had typed too) */
static BOOL g_checking = FALSE;
static BOOL g_done = FALSE;
/* Lock mode ("/lock <user>"): the session's user is fixed -- the lock service
 * got it from the kernel -- so the screen only asks for the password. */
static const char *g_lock_user;
/* Security-screen mode ("/sas <user>", Ctrl+Alt+Del): Lock, Sign out, Task
 * Manager, Cancel -- sg-lockd hands each to the compositor. */
static BOOL g_sas;
static HFONT g_font_link;

/* The lock-screen picture (Windows 10's "curtain"): the picture chosen in
 * Settings > Personalization > Lock screen, or the system's own, with the
 * time and date at the bottom left. A key, a click or the wheel lifts it and
 * shows the sign-in pane -- the same picture blurred and dimmed behind the
 * form (ShowOnSignIn), or the plain colour.
 *
 * The picture comes from the environment, never from a path the user names:
 * SG_LOCK_PICTURE is a private copy sg-lockd made after checking the user's
 * published file (owner, type, size); the login screen uses the system's
 * picture (SG_LOCK_DEFAULT_PICTURE, else the stained-glass wallpaper). */
static BOOL g_curtain;
/* keys held since before this screen appeared, and keys pressed while it is up */
static BOOL g_held[256], g_pressed[256];
static HBITMAP g_bmp_sharp, g_bmp_blur;   /* screen-sized, 32bpp */
static HBRUSH g_pattern;                  /* g_bmp_blur as a brush, for the statics */
static int g_sw, g_sh;
/* The monitors the lock screen's X screen spans, and the main display among them (GitHub #49).
 * The lock screen's X server is one screen over every monitor (a rootful Xwayland the size of
 * the whole layout), so it has one monitor of its own; sg-lock-ui writes where each real one is
 * (SG_LOCK_MONITORS: "x y w h name" lines) and sg-lockd names the user's main display
 * (SG_LOCK_MAIN). As Windows' LogonUI, the sign-in is on the main display and every display
 * shows the picture; centred on the whole screen, the password box sat across the seam between
 * two monitors and the power button below the smaller one's bottom. With none known: the screen. */
static RECT g_mon[8], g_main;
/* The screen: Wine's virtual screen, where it starts and its size. Not SM_CXSCREEN: Wine's
 * displays are the machine's (one wineserver), so the lock screen's Wine had the session's
 * monitors -- its main display's size and its place on the X screen -- and the lock screen sat
 * at the main display's size in its corner of the lock screen's own X screen, the rest black
 * (David 2026-12-15, a monitor that dropped and came back). The virtual screen is the whole
 * X screen whichever X server's monitors Wine has: the session's span the same layout. */
static int g_sx, g_sy;
/* No monitors file: the sign-in screen at boot (and a lock screen without one), on the X server
 * the compositor runs for it, where Wine sees every real monitor. As Windows' LogonUI, the
 * window with the sign-in covers the main (primary) display and each other display gets the
 * picture in a window of its own (backdrops below). One window over the whole virtual screen
 * cannot work there: Wine gives each monitor its own scale (a 1440p monitor beside a 1080p one
 * is 125% beside 100%), so a window across both had no consistent size -- the compositor cut
 * the 3584x1152 window down to a box in the middle of the 1440p monitor and the sign-in, centred
 * on the whole, fell outside it: no sign-in at all (GitHub #52, after #49's covering). */
static BOOL no_monitors_file( void )
{
    const char *path = getenv( "SG_LOCK_MONITORS" );
    return !path || !*path;
}
static void screen_rect( int *x, int *y, int *w, int *h )
{
#ifdef SG_MUTANT_GREETER_PRIMARY_SIZE
    *x = *y = 0; *w = GetSystemMetrics( SM_CXSCREEN ); *h = GetSystemMetrics( SM_CYSCREEN );
    return;
#endif
#ifndef SG_MUTANT_GREETER_BOOT_SPAN
    if (no_monitors_file())
    {
        static const POINT origin = { 0, 0 };
        MONITORINFO mi = { sizeof(mi) };
        if (GetMonitorInfoA( MonitorFromPoint( origin, MONITOR_DEFAULTTOPRIMARY ), &mi ) &&
            mi.rcMonitor.right > mi.rcMonitor.left && mi.rcMonitor.bottom > mi.rcMonitor.top)
        {
            *x = mi.rcMonitor.left;
            *y = mi.rcMonitor.top;
            *w = mi.rcMonitor.right - mi.rcMonitor.left;
            *h = mi.rcMonitor.bottom - mi.rcMonitor.top;
            return;
        }
    }
#endif
    *x = GetSystemMetrics( SM_XVIRTUALSCREEN );
    *y = GetSystemMetrics( SM_YVIRTUALSCREEN );
    *w = GetSystemMetrics( SM_CXVIRTUALSCREEN );
    *h = GetSystemMetrics( SM_CYVIRTUALSCREEN );
}
static int g_nmon;
static char g_mon_sig[512];
static HFONT g_font_clock, g_font_date, g_font_avatar;
static char g_clock_text[64];
static HWND g_focus_want;

/* Windows 10's sign-in screen is a flat blue field; matching it is the whole
 * point of this program existing. */
static const COLORREF COL_BG     = RGB(0x1F, 0x4E, 0x79);
static const COLORREF COL_TEXT   = RGB(0xFF, 0xFF, 0xFF);
static const COLORREF COL_ERR    = RGB(0xFF, 0xD1, 0x6A);


/* ---- the picture ------------------------------------------------------- */

/* Decode FILE (a Unix path) with WIC into top-down BGRX pixels. */
static BYTE *load_picture( const char *unix_path, UINT *w, UINT *h )
{
    IWICImagingFactory *factory = NULL;
    IWICBitmapDecoder *dec = NULL;
    IWICBitmapFrameDecode *frame = NULL;
    IWICFormatConverter *conv = NULL;
    WCHAR path[MAX_PATH + 16];
    BYTE *bits = NULL;
    int n;

    n = MultiByteToWideChar( CP_UTF8, 0, unix_path, -1, path + 8, MAX_PATH );
    if (n <= 1) return NULL;
    memcpy( path, L"\\\\?\\unix", 8 * sizeof(WCHAR) );
    for (WCHAR *p = path + 8; *p; p++) if (*p == '/') *p = '\\';

    if (FAILED(CoCreateInstance( &CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER,
                                 &IID_IWICImagingFactory, (void **)&factory ))) return NULL;
    if (SUCCEEDED(IWICImagingFactory_CreateDecoderFromFilename( factory, path, NULL, GENERIC_READ,
                                                                WICDecodeMetadataCacheOnDemand, &dec ))
        && SUCCEEDED(IWICBitmapDecoder_GetFrame( dec, 0, &frame ))
        && SUCCEEDED(IWICImagingFactory_CreateFormatConverter( factory, &conv ))
        && SUCCEEDED(IWICFormatConverter_Initialize( conv, (IWICBitmapSource *)frame, &GUID_WICPixelFormat32bppBGR,
                                                     WICBitmapDitherTypeNone, NULL, 0.0, WICBitmapPaletteTypeCustom ))
        && SUCCEEDED(IWICFormatConverter_GetSize( conv, w, h ))
        && *w > 0 && *h > 0 && *w <= 16384 && *h <= 16384
        && (bits = malloc( (size_t)*w * *h * 4 )))
    {
        if (FAILED(IWICFormatConverter_CopyPixels( conv, NULL, *w * 4, *w * *h * 4, bits ))) { free( bits ); bits = NULL; }
    }
    if (conv) IWICFormatConverter_Release( conv );
    if (frame) IWICBitmapFrameDecode_Release( frame );
    if (dec) IWICBitmapDecoder_Release( dec );
    IWICImagingFactory_Release( factory );
    return bits;
}

/* Resample SRC (sw x sh) to fill DW x DH, cropping the overflow evenly (the
 * "Fill" wallpaper style): an area average when shrinking, bilinear when
 * growing. dim is 0-256 (256 = unchanged). */
static void resample( const BYTE *src, int sw, int sh, BYTE *dst, int dw, int dh, int dim )
{
    double scale = (double)dw / sw > (double)dh / sh ? (double)dw / sw : (double)dh / sh;
    double ox = (sw * scale - dw) / 2, oy = (sh * scale - dh) / 2;
    for (int y = 0; y < dh; y++)
    {
        double sy0 = (y + oy) / scale, sy1 = (y + 1 + oy) / scale;
        for (int x = 0; x < dw; x++)
        {
            double sx0 = (x + ox) / scale, sx1 = (x + 1 + ox) / scale;
            unsigned acc[3] = { 0, 0, 0 }, cnt = 0;
            BYTE *d = dst + ((size_t)y * dw + x) * 4;
            if (scale < 1.0)
            {
                int ax = (int)sx0, bx = (int)sx1, ay = (int)sy0, by = (int)sy1;
                if (bx <= ax) bx = ax + 1;
                if (by <= ay) by = ay + 1;
                if (bx > sw) bx = sw;
                if (by > sh) by = sh;
                for (int yy = ay; yy < by; yy++)
                    for (int xx = ax; xx < bx; xx++)
                    {
                        const BYTE *s = src + ((size_t)yy * sw + xx) * 4;
                        acc[0] += s[0]; acc[1] += s[1]; acc[2] += s[2]; cnt++;
                    }
                if (!cnt) cnt = 1;
                for (int c = 0; c < 3; c++) d[c] = (BYTE)(acc[c] / cnt * dim / 256);
            }
            else
            {
                double fx = (sx0 + sx1) / 2 - 0.5, fy = (sy0 + sy1) / 2 - 0.5;
                int x0, y0, x1, y1;
                double tx, ty;
                if (fx < 0) fx = 0;
                if (fy < 0) fy = 0;
                x0 = (int)fx; y0 = (int)fy; tx = fx - x0; ty = fy - y0;
                x1 = x0 + 1 < sw ? x0 + 1 : x0; y1 = y0 + 1 < sh ? y0 + 1 : y0;
                if (x0 >= sw) x0 = x1 = sw - 1;
                if (y0 >= sh) y0 = y1 = sh - 1;
                for (int c = 0; c < 3; c++)
                {
                    double a = src[((size_t)y0 * sw + x0) * 4 + c] * (1 - tx) + src[((size_t)y0 * sw + x1) * 4 + c] * tx;
                    double b = src[((size_t)y1 * sw + x0) * 4 + c] * (1 - tx) + src[((size_t)y1 * sw + x1) * 4 + c] * tx;
                    d[c] = (BYTE)((a * (1 - ty) + b * ty) * dim / 256);
                }
            }
            d[3] = 0;
        }
    }
}

static HBITMAP make_dib( int w, int h, BYTE **bits )
{
    BITMAPINFO bi = {{ sizeof(BITMAPINFOHEADER), w, -h, 1, 32, BI_RGB }};
    return CreateDIBSection( NULL, &bi, DIB_RGB_COLORS, (void **)bits, NULL, 0 );
}

/* The monitors as SG_LOCK_MONITORS has them now, into mon[]/*main; their text into sig. FALSE
 * when there is no such file or nothing usable in it (the whole screen is then the one).
 * The file is in the X screen's pixels; at a display scale above 100% Wine scales this program, and
 * its screen is smaller than that (3584x1152 for 4480x1440 at 125%): each monitor is its share of
 * the layout. Compared as they were, no monitor fitted, and the sign-in went back across the seam
 * with the power button out of sight. */
static BOOL read_monitors( RECT *mon, int *count, RECT *main, char *sig, int sigsize )
{
    const char *path = getenv( "SG_LOCK_MONITORS" ), *want = getenv( "SG_LOCK_MAIN" );
    char line[128], name[64];
    int x, y, w, h, n = 0, m = -1, i, len = 0, lw = 0, lh = 0;
    FILE *f;

    sig[0] = 0;
    *count = 0;
#ifdef SG_MUTANT_LOCK_ONE_SCREEN
    return FALSE;
#endif
    if (!path || !*path || !(f = fopen( path, "r" ))) return FALSE;
    while (n < 8 && fgets( line, sizeof(line), f ))
    {
        name[0] = 0;
        if (sscanf( line, "%d %d %d %d %63s", &x, &y, &w, &h, name ) < 4 || w < 64 || h < 64 ||
            x < 0 || y < 0 || x > 65536 || y > 65536 || w > 65536 || h > 65536) continue;
#ifdef SG_MUTANT_LOCK_MONITORS_UNSCALED
        if (x + w > g_sw || y + h > g_sh) continue;
#endif
        SetRect( &mon[n], x, y, x + w, y + h );
        if (x + w > lw) lw = x + w;
        if (y + h > lh) lh = y + h;
        if (want && *want && !strcmp( name, want )) m = n;
        if (len < sigsize) len += snprintf( sig + len, sigsize - len, "%d %d %d %d %s;", x, y, w, h, name );
        n++;
    }
    fclose( f );
    if (!n) return FALSE;
#ifndef SG_MUTANT_LOCK_MONITORS_UNSCALED
    for (i = 0; i < n; i++)
        SetRect( &mon[i], MulDiv( mon[i].left, g_sw, lw ), MulDiv( mon[i].top, g_sh, lh ),
                 MulDiv( mon[i].right, g_sw, lw ), MulDiv( mon[i].bottom, g_sh, lh ) );
#endif
    /* no main display named, or not among them: the one at the top-left corner, else the first */
    for (i = 0; m < 0 && i < n; i++) if (!mon[i].left && !mon[i].top) m = i;
    *main = mon[m < 0 ? 0 : m];
    *count = n;
    return TRUE;
}

/* g_mon, g_nmon, g_main for a g_sw x g_sh screen */
static void take_monitors( void )
{
    if (!read_monitors( g_mon, &g_nmon, &g_main, g_mon_sig, sizeof(g_mon_sig) ))
    {
        SetRect( &g_main, 0, 0, g_sw, g_sh );
        g_mon[0] = g_main;
        g_nmon = 1;
    }
}

/* The picture over each monitor, as each shows it whole (cropped to its shape), into a
 * g_sw x g_sh image: one picture over all of them was cut at the seams. */
static void resample_monitors( const BYTE *src, int w, int h, BYTE *dst, int dim )
{
    for (int i = 0; i < g_nmon; i++)
    {
        int mw = g_mon[i].right - g_mon[i].left, mh = g_mon[i].bottom - g_mon[i].top;
        BYTE *part;
        if (g_nmon == 1 && mw == g_sw && mh == g_sh) { resample( src, w, h, dst, g_sw, g_sh, dim ); return; }
        if (!(part = malloc( (size_t)mw * mh * 4 ))) continue;
        resample( src, w, h, part, mw, mh, dim );
        for (int y = 0; y < mh; y++)
            memcpy( dst + (((size_t)(g_mon[i].top + y)) * g_sw + g_mon[i].left) * 4, part + (size_t)y * mw * 4,
                    (size_t)mw * 4 );
        free( part );
    }
}

/* Build the sharp and the blurred screens from the picture, if there is one.
 * The blur is the picture shrunk to 1/24 and grown back, dimmed: Windows 10's
 * acrylic sign-in background, near enough, at no cost. */
static void prepare_picture( void )
{
    const char *path = getenv( "SG_LOCK_PICTURE" ), *signin = getenv( "SG_LOCK_SIGNIN" );
    BYTE *src, *sharp, *blur, *tiny;
    UINT w, h;
    int tw = g_sw / 24 > 8 ? g_sw / 24 : 8, th = g_sh / 24 > 8 ? g_sh / 24 : 8;

#ifdef SG_MUTANT_NOPIC
    path = NULL;
#endif
    if (!path || !*path) path = getenv( "SG_LOCK_DEFAULT_PICTURE" );
    if (!path || !*path) path = "/usr/share/stained-glass/wallpapers/stained-glass.jpg";
    if (!(src = load_picture( path, &w, &h ))) return;
    if ((g_bmp_sharp = make_dib( g_sw, g_sh, &sharp ))) resample_monitors( src, w, h, sharp, 256 );
    if (!(signin && !strcmp( signin, "0" )) && (tiny = malloc( (size_t)tw * th * 4 )))
    {
        resample( src, w, h, tiny, tw, th, 150 );
        if ((g_bmp_blur = make_dib( g_sw, g_sh, &blur ))) resample_monitors( tiny, tw, th, blur, 256 );
        free( tiny );
        if (g_bmp_blur) g_pattern = CreatePatternBrush( g_bmp_blur );
    }
    free( src );
}

/* ---- the other displays ------------------------------------------------ */

/* Each display other than the main one, when Wine sees them (no monitors file): a window of
 * its own showing the picture -- sharp behind the curtain, blurred after, as the main one --
 * that never takes the focus; a click on it lifts the curtain like a click on the main one. */
#define MAX_BACK 7
static HWND g_main_hwnd, g_back[MAX_BACK];
static RECT g_back_rc[MAX_BACK];
static HBITMAP g_back_sharp[MAX_BACK], g_back_blur[MAX_BACK];
static int g_nback;

struct monlist { RECT rc[MAX_BACK]; int n; };
static BOOL CALLBACK other_monitor( HMONITOR m, HDC dc, LPRECT rc, LPARAM lp )
{
    struct monlist *l = (struct monlist *)lp;
    MONITORINFO mi = { sizeof(mi) };
    (void)dc; (void)rc;
    if (GetMonitorInfoA( m, &mi ) && !(mi.dwFlags & MONITORINFOF_PRIMARY) && l->n < MAX_BACK &&
        mi.rcMonitor.right - mi.rcMonitor.left >= 64 && mi.rcMonitor.bottom - mi.rcMonitor.top >= 64)
        l->rc[l->n++] = mi.rcMonitor;
    return TRUE;
}

static void back_pictures( int i )
{
    const char *path = getenv( "SG_LOCK_PICTURE" ), *signin = getenv( "SG_LOCK_SIGNIN" );
    int w = g_back_rc[i].right - g_back_rc[i].left, h = g_back_rc[i].bottom - g_back_rc[i].top;
    int tw = w / 24 > 8 ? w / 24 : 8, th = h / 24 > 8 ? h / 24 : 8;
    BYTE *src, *bits, *tiny;
    UINT sw, sh;

    if (g_back_sharp[i]) { DeleteObject( g_back_sharp[i] ); g_back_sharp[i] = NULL; }
    if (g_back_blur[i]) { DeleteObject( g_back_blur[i] ); g_back_blur[i] = NULL; }
    if (!path || !*path) path = getenv( "SG_LOCK_DEFAULT_PICTURE" );
    if (!path || !*path) path = "/usr/share/stained-glass/wallpapers/stained-glass.jpg";
    if (!(src = load_picture( path, &sw, &sh ))) return;
    if ((g_back_sharp[i] = make_dib( w, h, &bits ))) resample( src, sw, sh, bits, w, h, 256 );
    if (!(signin && !strcmp( signin, "0" )) && (tiny = malloc( (size_t)tw * th * 4 )))
    {
        resample( src, sw, sh, tiny, tw, th, 150 );
        if ((g_back_blur[i] = make_dib( w, h, &bits ))) resample( tiny, tw, th, bits, w, h, 256 );
        free( tiny );
    }
    free( src );
}

/* the backdrops as the displays are now: made, moved, or closed */
static void sync_backdrops( void )
{
    struct monlist l = { .n = 0 };
    int i;

#ifndef SG_MUTANT_GREETER_BOOT_SPAN
    if (no_monitors_file()) EnumDisplayMonitors( NULL, NULL, other_monitor, (LPARAM)&l );
#endif
    for (i = 0; i < MAX_BACK; i++)
    {
        if (i < l.n && g_back[i] && EqualRect( &l.rc[i], &g_back_rc[i] )) continue;
        if (g_back[i]) { DestroyWindow( g_back[i] ); g_back[i] = NULL; }
        if (g_back_sharp[i]) { DeleteObject( g_back_sharp[i] ); g_back_sharp[i] = NULL; }
        if (g_back_blur[i]) { DeleteObject( g_back_blur[i] ); g_back_blur[i] = NULL; }
        if (i >= l.n) continue;
        g_back_rc[i] = l.rc[i];
        back_pictures( i );
        g_back[i] = CreateWindowExA( WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, "SgGreeterBack", "", WS_POPUP,
                                     l.rc[i].left, l.rc[i].top, l.rc[i].right - l.rc[i].left,
                                     l.rc[i].bottom - l.rc[i].top, NULL, NULL, GetModuleHandleA( NULL ), NULL );
        if (g_back[i]) ShowWindow( g_back[i], SW_SHOWNOACTIVATE );
    }
    g_nback = l.n;
}

static void lift_curtain( HWND hwnd );

static LRESULT CALLBACK back_proc( HWND hwnd, UINT msg, WPARAM wp, LPARAM lp )
{
    int i;
    for (i = 0; i < MAX_BACK && g_back[i] != hwnd; i++) ;
    switch (msg)
    {
    case WM_MOUSEACTIVATE:
        return MA_NOACTIVATE;
    case WM_ERASEBKGND:
        return 1;
    case WM_PAINT:
    {
        PAINTSTRUCT ps;
        HDC dc = BeginPaint( hwnd, &ps );
        HBITMAP b = i < MAX_BACK ? (g_curtain ? g_back_sharp[i] : g_back_blur[i]) : NULL;
        if (i < MAX_BACK && !b) b = g_back_sharp[i];
        if (b)
        {
            HDC mem = CreateCompatibleDC( dc );
            HGDIOBJ old = SelectObject( mem, b );
            BitBlt( dc, ps.rcPaint.left, ps.rcPaint.top, ps.rcPaint.right - ps.rcPaint.left,
                    ps.rcPaint.bottom - ps.rcPaint.top, mem, ps.rcPaint.left, ps.rcPaint.top, SRCCOPY );
            SelectObject( mem, old );
            DeleteDC( mem );
        }
        else FillRect( dc, &ps.rcPaint, g_bg );
        EndPaint( hwnd, &ps );
        return 0;
    }
    case WM_LBUTTONDOWN:
    case WM_RBUTTONDOWN:
    case WM_MOUSEWHEEL:
        if (g_main_hwnd) lift_curtain( g_main_hwnd );
        return 0;
    }
    return DefWindowProcA( hwnd, msg, wp, lp );
}

static void format_clock( char *time_text, int tcch, char *date_text, int dcch )
{
    SYSTEMTIME st;
    char picture[64], monthday[32];

    GetLocalTime( &st );
    if (!GetTimeFormatA( LOCALE_USER_DEFAULT, TIME_NOSECONDS | TIME_NOTIMEMARKER, &st, NULL, time_text, tcch ))
        snprintf( time_text, tcch, "%d:%02d", st.wHour, st.wMinute );
    /* the weekday, then the day and month in the region's order: "Thursday,
     * October 29" (en-US), "Thursday 29 October" (en-GB) */
#ifndef SG_MUTANT_GREETER_US_DATE
    if (GetLocaleInfoA( LOCALE_USER_DEFAULT, LOCALE_SMONTHDAY, monthday, sizeof(monthday) ) > 1)
#else
    if ((monthday[0] = 0))
#endif
        snprintf( picture, sizeof(picture), monthday[0] == 'M' ? "dddd, %s" : "dddd %s", monthday );
    else
        lstrcpyA( picture, "dddd, MMMM d" );
    if (!GetDateFormatA( LOCALE_USER_DEFAULT, 0, &st, picture, date_text, dcch ))
        snprintf( date_text, dcch, "%04d-%02d-%02d", st.wYear, st.wMonth, st.wDay );
}

static void shadow_text( HDC dc, int x, int y, const char *text )
{
    SetTextColor( dc, RGB(0x20, 0x20, 0x20) );
    TextOutA( dc, x + 2, y + 2, text, (int)strlen( text ) );
    SetTextColor( dc, COL_TEXT );
    TextOutA( dc, x, y, text, (int)strlen( text ) );
}

static void paint( HWND hwnd )
{
    PAINTSTRUCT ps;
    HDC dc = BeginPaint( hwnd, &ps ), mem = CreateCompatibleDC( dc ), pic = CreateCompatibleDC( dc );
    HBITMAP buf = CreateCompatibleBitmap( dc, g_sw, g_sh ), oldbuf = SelectObject( mem, buf );
    HBITMAP back = g_curtain ? g_bmp_sharp : g_bmp_blur;

    if (back)
    {
        HGDIOBJ old = SelectObject( pic, back );
        BitBlt( mem, 0, 0, g_sw, g_sh, pic, 0, 0, SRCCOPY );
        SelectObject( pic, old );
    }
    else FillRect( mem, &(RECT){ 0, 0, g_sw, g_sh }, g_bg );

    SetBkMode( mem, TRANSPARENT );
    if (g_curtain)
    {
        char date[128];
        int mh = g_main.bottom - g_main.top, m = mh / 16;
        format_clock( g_clock_text, sizeof(g_clock_text), date, sizeof(date) );
        SelectObject( mem, g_font_clock );
        shadow_text( mem, g_main.left + m, g_main.bottom - m - mh * 22 / 100, g_clock_text );
        SelectObject( mem, g_font_date );
        shadow_text( mem, g_main.left + m + 4, g_main.bottom - m - mh * 7 / 100, date );
    }
    else if (g_lock_user && !g_sas)
    {
        /* The account picture: a circle with the user's initial. */
        int mh = g_main.bottom - g_main.top, r = mh / 13, cx = (g_main.left + g_main.right) / 2,
            cy = g_main.top + mh / 2 - 60 - 130 - r - 16;
        char initial[2] = { (char)toupper( (unsigned char)g_lock_user[0] ), 0 };
        HBRUSH b = CreateSolidBrush( RGB(0x7B, 0x2F, 0xBE) );
        HGDIOBJ ob = SelectObject( mem, b ), op = SelectObject( mem, GetStockObject( NULL_PEN ) );
        SIZE sz;
        if (cy - r > g_main.top + 8)
        {
            sg_ellipse( mem, cx - r, cy - r, cx + r, cy + r );
            SelectObject( mem, g_font_avatar );
            GetTextExtentPoint32A( mem, initial, 1, &sz );
            SetTextColor( mem, COL_TEXT );
            TextOutA( mem, cx - sz.cx / 2, cy - sz.cy / 2, initial, 1 );
        }
        SelectObject( mem, ob ); SelectObject( mem, op );
        DeleteObject( b );
    }
    BitBlt( dc, ps.rcPaint.left, ps.rcPaint.top, ps.rcPaint.right - ps.rcPaint.left,
            ps.rcPaint.bottom - ps.rcPaint.top, mem, ps.rcPaint.left, ps.rcPaint.top, SRCCOPY );
    SelectObject( mem, oldbuf );
    DeleteObject( buf );
    DeleteDC( pic ); DeleteDC( mem );
    EndPaint( hwnd, &ps );
}

static void show_form( HWND hwnd, BOOL show )
{
    for (HWND c = GetWindow( hwnd, GW_CHILD ); c; c = GetWindow( c, GW_HWNDNEXT ))
    {
        /* The password box appears only once the service asks for it. */
        if (c == g_secret && !g_awaiting_secret) continue;
        /* the name box or the last account's "Other user", by the mode */
        if (show && (c == g_user || c == g_user_label) && g_last_mode) continue;
        if (show && c == g_other && !g_last_mode) continue;
        ShowWindow( c, show ? SW_SHOWNA : SW_HIDE );
    }
}

/* Lift the curtain: the sign-in pane, with the focus where it belongs. */
static void lift_curtain( HWND hwnd )
{
    if (!g_curtain) return;
    g_curtain = FALSE;
    show_form( hwnd, TRUE );
    InvalidateRect( hwnd, NULL, TRUE );
    for (int i = 0; i < MAX_BACK; i++) if (g_back[i]) InvalidateRect( g_back[i], NULL, FALSE );
    SetFocus( g_focus_want ? g_focus_want : g_user );
    UpdateWindow( hwnd );
}

/* SetFocus, or remember it for when the curtain lifts. */
static void want_focus( HWND c )
{
    g_focus_want = c;
    if (!g_curtain) SetFocus( c );
}

static void send_line( const char *fmt, ... )
{
    char buf[1024];
    va_list ap;
    DWORD written;
    int n;

    va_start( ap, fmt );
    n = vsnprintf( buf, sizeof(buf) - 2, fmt, ap );
    va_end( ap );
    if (n < 0) return;
    buf[n++] = '\n';
    WriteFile( g_out, buf, (DWORD)n, &written, NULL );
    FlushFileBuffers( g_out );
}

/* One line from the bridge. Reads a byte at a time: these are short control
 * lines, and buffering across messages would mean holding a reply we have not
 * acted on yet. */
static BOOL read_line( char *buf, size_t max )
{
    size_t i = 0;
    DWORD got;

    while (i < max - 1)
    {
        if (!ReadFile( g_in, buf + i, 1, &got, NULL ) || !got) return FALSE;
        if (buf[i] == '\n') break;
        if (buf[i] != '\r') i++;
    }
    buf[i] = 0;
    return TRUE;
}

static void set_status( const char *text, BOOL is_error )
{
    SetWindowTextA( g_status, text );
    SetWindowLongPtrA( g_status, GWLP_USERDATA, is_error );
    InvalidateRect( g_status, NULL, TRUE );
}

static void checking( BOOL on )
{
#ifdef SG_MUTANT_TYPE_WHILE_CHECKING
    on = FALSE;
#endif
    g_checking = on;
    EnableWindow( g_secret, !on );
}

static void submit( void )
{
    char buf[512];

    if (g_done || g_checking) return;
    if (!g_awaiting_secret && (g_lock_user || g_last_mode)) return;   /* waiting for the prompt */
    if (!g_awaiting_secret)
    {
        GetWindowTextA( g_user, buf, sizeof(buf) );
        if (!buf[0]) { set_status( "Enter a user name.", TRUE ); return; }
        set_status( "Signing in...", FALSE );
        EnableWindow( g_submit, FALSE );
        send_line( "USER %s", buf );
    }
    else
    {
        GetWindowTextA( g_secret, buf, sizeof(buf) );
        set_status( "Signing in...", FALSE );
        EnableWindow( g_submit, FALSE );
        checking( TRUE );
        send_line( "REPLY %s", buf );
        /* Do not keep it in the control, and do not keep it here either. */
        SetWindowTextA( g_secret, "" );
        SecureZeroMemory( buf, sizeof(buf) );
    }
}

/* The last account, offered by name (on), or the name box again ("Other
 * user"): the sign-in begun for it is ended first. */
static void last_user_mode( BOOL on )
{
    if (!on && g_last_mode) send_line( "CANCEL" );
    g_last_mode = on;
    g_awaiting_secret = FALSE;
    checking( FALSE );
    SetWindowTextA( g_secret, "" );
    SetWindowTextA( g_prompt, "" );
    ShowWindow( g_secret, SW_HIDE );
    SetWindowTextA( g_user, on ? g_last : "" );
    /* behind the curtain nothing is shown: lifting it shows by the mode */
    ShowWindow( g_user, on || g_curtain ? SW_HIDE : SW_SHOW );
    ShowWindow( g_user_label, on || g_curtain ? SW_HIDE : SW_SHOW );
    ShowWindow( g_other, on && !g_curtain ? SW_SHOW : SW_HIDE );
    SetWindowTextA( g_title, on ? g_last : "Stained Glass OS" );
    set_status( "", FALSE );
    EnableWindow( g_submit, TRUE );
    if (on) send_line( "USER %s", g_last );   /* its password, asked at once */
    else want_focus( g_user );
}

/* an account of the list picked: the sign-in begun for another is ended, this
 * one's begins */
static void pick_local( int i )
{
    if (i < 0 || i >= g_nlocal || g_done) return;
    if (g_last_mode) send_line( "CANCEL" );
    g_last_mode = FALSE;
    lstrcpynA( g_last, g_local[i], sizeof(g_last) );
    last_user_mode( TRUE );
}

/* One line from the bridge, on the UI thread. */
static void handle_bridge_line( HWND hwnd, char *line )
{
    if (!strncmp( line, "PROMPT_SECRET ", 14 ) || !strncmp( line, "PROMPT_VISIBLE ", 15 ))
    {
        char text[128];
        size_t n;
        /* PAM's prompt, labelled like "User name": no trailing colon, and
         * "Password" when PAM gives no words (the box had no label) */
        lstrcpynA( text, line + (line[7] == 'S' ? 14 : 15), sizeof(text) );
        for (n = strlen( text ); n && (text[n - 1] == ' ' || text[n - 1] == ':'); n--) text[n - 1] = 0;
        if (!text[0]) lstrcpynA( text, line[7] == 'S' ? "Password" : "Answer", sizeof(text) );
        g_awaiting_secret = TRUE;
        SetWindowTextA( g_prompt, text );
        /* The live system's account has no password: say so, rather than
         * leave someone who never set one locked out. */
        if (g_lock_user && !strcmp( g_lock_user, "live" ))
            set_status( "The live account has no password: select Sign in.", FALSE );
        if (!g_curtain) ShowWindow( g_secret, SW_SHOW );
        checking( FALSE );
        EnableWindow( g_submit, TRUE );
        want_focus( g_secret );
    }
    else if (!strncmp( line, "SUCCESS", 7 ))
    {
        g_done = TRUE;
        set_status( "Welcome", FALSE );
        PostMessage( hwnd, WM_CLOSE, 0, 0 );
    }
    else if (!strncmp( line, "FAILURE ", 8 ))
    {
        /* At the lock screen the user is fixed and the service re-prompts;
         * at the login screen, start over from the user name. */
        g_awaiting_secret = FALSE;
        SetWindowTextA( g_secret, "" );
        if (g_last_mode)
        {
            /* the same account again: its password is asked once more --
             * the box stays greyed until it is (PROMPT_SECRET) */
            EnableWindow( g_submit, TRUE );
            set_status( strcmp( line + 8, "The user name or password is incorrect. Try again." ) ? line + 8
                        : "The password is incorrect. Try again.", TRUE );
            send_line( "USER %s", g_last );
            return;
        }
        if (!g_lock_user)
        {
            checking( FALSE );
            SetWindowTextA( g_prompt, "" );
            ShowWindow( g_secret, SW_HIDE );
            want_focus( g_user );
        }
        EnableWindow( g_submit, TRUE );
        /* the lock screen's user is fixed: only the password can be wrong */
        if (g_lock_user && !strcmp( line + 8, "The user name or password is incorrect. Try again." ))
            set_status( "The password is incorrect. Try again.", TRUE );
        else set_status( line + 8, TRUE );
    }
    else if (!strncmp( line, "ERROR ", 6 ))
    {
        checking( FALSE );
        EnableWindow( g_submit, TRUE );
        set_status( line + 6, TRUE );
    }
#ifndef SG_MUTANT_LOCALUSER_IGNORED
    else if (!strncmp( line, "LOCALUSER ", 10 ) && !g_lock_user && !g_sas && !g_done && g_nlocal < 8 && line[10])
    {
        int i, sh = g_main.bottom, ox = g_main.left;
        lstrcpynA( g_local[g_nlocal], line + 10, sizeof(g_local[0]) );
        g_local_btn[g_nlocal] = CreateWindowExA( 0, "BUTTON", g_local[g_nlocal],
                                                 WS_CHILD | WS_TABSTOP | BS_OWNERDRAW | (g_curtain ? 0 : WS_VISIBLE),
                                                 24, 0, 220, 48, hwnd, (HMENU)(INT_PTR)(ID_LOCAL_FIRST + g_nlocal),
                                                 GetModuleHandleA( NULL ), NULL );
        g_nlocal++;
        /* stacked upwards from above "Other user" */
        for (i = 0; i < g_nlocal; i++)
            SetWindowPos( g_local_btn[i], NULL, ox + 24, sh - 76 - 52 * (g_nlocal - i), 220, 48, SWP_NOZORDER | SWP_NOACTIVATE );
    }
#endif
    else if (!strncmp( line, "LASTUSER ", 9 ) && !g_lock_user && !g_sas && !g_done)
    {
#ifndef SG_MUTANT_IGNORE_LAST_USER
        lstrcpynA( g_last, line + 9, sizeof(g_last) );
        last_user_mode( TRUE );
#endif
    }
    else if (!strncmp( line, "INFO ", 5 ))
    {
        set_status( line + 5, FALSE );
    }
}

#define WM_BRIDGE_LINE (WM_APP + 1)
#define WM_BRIDGE_EOF  (WM_APP + 2)

/* Reads the bridge on its own thread and posts each line to the window.
 *
 * Blocking reads, not polling: the first version polled with PeekNamedPipe
 * from a timer, and PeekNamedPipe fails with ERROR_NOT_SUPPORTED on a Unix
 * pipe inherited through Wine -- which is exactly what the bridge hands us --
 * so it never read a byte. A gate that stood a shell script in for this
 * program could not see that. A reader thread works with any handle, and the
 * UI thread still never blocks on I/O. */
static DWORD WINAPI reader_thread( void *arg )
{
    HWND hwnd = arg;
    char line[1024];

    while (read_line( line, sizeof(line) ))
    {
        char *copy = _strdup( line );
        SecureZeroMemory( line, sizeof(line) );
        if (copy) PostMessageA( hwnd, WM_BRIDGE_LINE, 0, (LPARAM)copy );
    }
    PostMessageA( hwnd, WM_BRIDGE_EOF, 0, 0 );
    return 0;
}

/* ---- Sleep and Hibernate ----------------------------------------------------
 * As Start's power menu does (sg-shell sg-start.c): sg-session's sg-settingsctl
 * (SG_SETTINGSCTL names another, the gate's stand-in) asks logind -- `sleep-caps`
 * whether this account may suspend or hibernate ("challenge" counts as no: no
 * one could answer a password prompt here), `sleep suspend|hibernate` does it
 * (nothing to lock first: this is the lock screen, or no one is signed in).
 * polkit lets the login and lock screens' accounts sleep the machine, as it
 * lets them shut it down (50-stained-glass-power.rules). A Windows program gets
 * no pipe to a native one, so the answer comes back in a file. The
 * capabilities are asked at start-up and after every power menu, on a thread,
 * so the menu never waits for them. */
static volatile LONG g_can_suspend, g_can_hibernate, g_caps_busy;

static char *power_ctl( const char *args, DWORD timeout_ms )
{
    static LONG seq;
    char *(CDECL *to_unix)( const WCHAR * ) =
        (void *)GetProcAddress( GetModuleHandleA( "kernel32.dll" ), "wine_get_unix_file_name" );
    char tool[MAX_PATH] = "/usr/bin/sg-settingsctl", dir[MAX_PATH], dos[MAX_PATH], cmd[1024], *unix_out, *p, *text = NULL;
    WCHAR wdos[MAX_PATH];
    STARTUPINFOA si = { sizeof(si) };
    PROCESS_INFORMATION pi;
    DWORD waited = 0;
    HANDLE h;

    /* (into a buffer of its own: Wine's GetEnvironmentVariableA empties the buffer when the
     * variable is not set) */
    if (GetEnvironmentVariableA( "SG_SETTINGSCTL", dir, MAX_PATH ) && dir[0]) lstrcpynA( tool, dir, MAX_PATH );
    if (!to_unix || !GetTempPathA( MAX_PATH, dir )) return NULL;
    _snprintf( dos, MAX_PATH, "%ssg-greeter-%lu-%ld.txt", dir, GetCurrentProcessId(), InterlockedIncrement( &seq ) );
    dos[MAX_PATH - 1] = 0;
    h = CreateFileA( dos, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, 0, NULL );   /* so it has a Unix name */
    if (h == INVALID_HANDLE_VALUE)
    {
        /* the lock screen is started with root's USER, so its profile's Temp (C:\users\root\...)
         * does not exist: the Windows directory's, which the lock screen's account owns */
        GetWindowsDirectoryA( dir, MAX_PATH - 64 );
        _snprintf( dos, MAX_PATH, "%s\\Temp\\sg-greeter-%lu-%ld.txt", dir, GetCurrentProcessId(), InterlockedIncrement( &seq ) );
        dos[MAX_PATH - 1] = 0;
        h = CreateFileA( dos, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, 0, NULL );
    }
    if (h == INVALID_HANDLE_VALUE) return NULL;
    CloseHandle( h );
    MultiByteToWideChar( CP_ACP, 0, dos, -1, wdos, MAX_PATH );
    unix_out = to_unix( wdos );
    DeleteFileA( dos );
    if (!unix_out) return NULL;
    _snprintf( cmd, sizeof(cmd), "\\\\?\\unix%s %s --out %s", tool, args, unix_out );
    cmd[sizeof(cmd) - 1] = 0;
    HeapFree( GetProcessHeap(), 0, unix_out );
    for (p = cmd + 8; *p && *p != ' '; p++) if (*p == '/') *p = '\\';
    if (!CreateProcessA( NULL, cmd, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi )) return NULL;
    CloseHandle( pi.hThread );
    CloseHandle( pi.hProcess );
    while (GetFileAttributesA( dos ) == INVALID_FILE_ATTRIBUTES && waited < timeout_ms) { Sleep( 50 ); waited += 50; }
    h = CreateFileA( dos, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, 0, NULL );
    if (h != INVALID_HANDLE_VALUE)
    {
        DWORD size = GetFileSize( h, NULL ), got = 0;
        if (size < 65536 && (text = malloc( size + 1 ))) { ReadFile( h, text, size, &got, NULL ); text[got] = 0; }
        CloseHandle( h );
        DeleteFileA( dos );
    }
    return text;
}

static BOOL cap_yes( const char *text, const char *line )
{
    const char *p = text ? strstr( text, line ) : NULL;
    return p && (p[strlen( line )] == '\n' || p[strlen( line )] == '\r');
}

static DWORD WINAPI caps_thread( void *arg )
{
    char *text = power_ctl( "sleep-caps", 20000 );
    (void)arg;
    InterlockedExchange( &g_can_suspend, cap_yes( text, "CAN suspend yes" ) );
    InterlockedExchange( &g_can_hibernate, cap_yes( text, "CAN hibernate yes" ) );
    free( text );
    InterlockedExchange( &g_caps_busy, 0 );
    return 0;
}

static void refresh_sleep_caps( void )
{
    HANDLE t;
    if (InterlockedCompareExchange( &g_caps_busy, 1, 0 )) return;
    if ((t = CreateThread( NULL, 0, caps_thread, NULL, 0, NULL ))) CloseHandle( t );
    else InterlockedExchange( &g_caps_busy, 0 );
}

static DWORD WINAPI sleep_thread( void *arg )
{
    free( power_ctl( arg, 60000 ) );
    return 0;
}

/* Machine policy that takes Sleep or Hibernate off the power menus: Group
 * Policy's "Show sleep in the power options menu" (Policies\Microsoft\Windows\
 * Explorer) and Power Options' "Show in Power menu" (Explorer\FlyoutMenuSettings),
 * a DWORD 0 in either. Missing means shown. */
static BOOL policy_shows( const char *value )
{
    static const char *keys[] = { "Software\\Policies\\Microsoft\\Windows\\Explorer",
        "Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\FlyoutMenuSettings" };
    int i;
    for (i = 0; i < 2; i++)
    {
        DWORD v = 1, size = sizeof(v);
        if (!RegGetValueA( HKEY_LOCAL_MACHINE, keys[i], value, RRF_RT_REG_DWORD, NULL, &v, &size ) && !v)
            return FALSE;
    }
    return TRUE;
}

/* SG_GREETER_DUMP=<file>: the power menu's items, for the gate */
static void dump_menu( HMENU menu )
{
    char path[MAX_PATH], text[64];
    FILE *f;
    int i, n = GetMenuItemCount( menu );
    if (!GetEnvironmentVariableA( "SG_GREETER_DUMP", path, MAX_PATH ) || !(f = fopen( path, "a" ))) return;
    fputs( "power:", f );
    for (i = 0; i < n; i++) { text[0] = 0; GetMenuStringA( menu, i, text, sizeof(text), MF_BYPOSITION ); fprintf( f, " [%s]", text ); }
    fputs( "\n", f );
    fclose( f );
}

/* The power button: Sleep, Shut down, Restart, as Windows' sign-in and lock
 * screens have them (GitHub #48: there was no Sleep) -- none of them needs a
 * sign-in. ExitWindowsEx hands shutting down to logind (wine-sg 0241); polkit
 * allows it for the login and lock screens' accounts. */
static void power_menu( HWND hwnd )
{
    HMENU menu = CreatePopupMenu();
    RECT r;
    int cmd;

#ifndef SG_MUTANT_GREETER_NO_SLEEP
    if (g_can_suspend && policy_shows( "ShowSleepOption" )) AppendMenuA( menu, MF_STRING, ID_SLEEP, "Sleep" );
    if (g_can_hibernate && policy_shows( "ShowHibernateOption" )) AppendMenuA( menu, MF_STRING, ID_HIBERNATE, "Hibernate" );
#endif
    AppendMenuA( menu, MF_STRING, ID_SHUTDOWN, "Shut down" );
    AppendMenuA( menu, MF_STRING, ID_RESTART, "Restart" );
    dump_menu( menu );
    GetWindowRect( g_power, &r );
    cmd = TrackPopupMenu( menu, TPM_RETURNCMD | TPM_RIGHTALIGN | TPM_BOTTOMALIGN | TPM_NONOTIFY,
                          r.right, r.top - 4, 0, hwnd, NULL );
    DestroyMenu( menu );
    refresh_sleep_caps();   /* for the next time: a lid, a dock, a policy may change them */
    if (cmd == ID_SLEEP || cmd == ID_HIBERNATE)
    {
        HANDLE t = CreateThread( NULL, 0, sleep_thread,
                                 (void *)(cmd == ID_HIBERNATE ? "sleep hibernate" : "sleep suspend"), 0, NULL );
        if (t) CloseHandle( t );
    }
    else if (cmd == ID_SHUTDOWN || cmd == ID_RESTART)
    {
        set_status( cmd == ID_RESTART ? "Restarting..." : "Shutting down...", FALSE );
        UpdateWindow( hwnd );
        ExitWindowsEx( (cmd == ID_RESTART ? EWX_REBOOT : EWX_POWEROFF) | EWX_FORCEIFHUNG,
                       SHTDN_REASON_MAJOR_OTHER | SHTDN_REASON_FLAG_PLANNED );
    }
}

static void draw_power( const DRAWITEMSTRUCT *di )
{
    HDC dc = di->hDC;
    RECT r = di->rcItem;
    BOOL down = (di->itemState & ODS_SELECTED) != 0;
    HPEN pen = CreatePen( PS_SOLID, 2, RGB(0xFF, 0xFF, 0xFF) ), oldp;
    HBRUSH br = CreateSolidBrush( down ? RGB(0x40, 0x30, 0x70) : RGB(0x1A, 0x16, 0x40) );
    int cx = (r.left + r.right) / 2, cy = (r.top + r.bottom) / 2;

    FillRect( dc, &r, br );
    DeleteObject( br );
    oldp = SelectObject( dc, pen );
    SelectObject( dc, GetStockObject( NULL_BRUSH ) );
    sg_arc( dc, cx - 9, cy - 8, cx + 9, cy + 10, cx - 5, cy - 7, cx + 5, cy - 7 );
    MoveToEx( dc, cx, cy - 11, NULL );
    LineTo( dc, cx, cy + 1 );
    SelectObject( dc, oldp );
    DeleteObject( pen );
    if (di->itemState & ODS_FOCUS)
    {
        InflateRect( &r, -3, -3 );
        DrawFocusRect( dc, &r );
    }
}

static void sas_choose( HWND hwnd, const char *choice )
{
    HWND c;
    for (c = GetWindow( hwnd, GW_CHILD ); c; c = GetWindow( c, GW_HWNDNEXT )) EnableWindow( c, FALSE );
    send_line( "SAS %s", choice );
}

/* A security-screen choice: white text on the picture, framed when focused. */
static void draw_link( HWND hwnd, const DRAWITEMSTRUCT *di )
{
    char text[64];
    RECT r = di->rcItem;
    POINT o = { 0, 0 };

    GetWindowTextA( di->hwndItem, text, sizeof(text) );
    MapWindowPoints( di->hwndItem, hwnd, &o, 1 );
    if (g_pattern)
    {
        SetBrushOrgEx( di->hDC, -o.x, -o.y, NULL );
        FillRect( di->hDC, &r, g_pattern );
    }
    else FillRect( di->hDC, &r, g_bg );
    SetBkMode( di->hDC, TRANSPARENT );
    SetTextColor( di->hDC, (di->itemState & ODS_DISABLED) ? RGB(0xA0, 0xA0, 0xA0) : COL_TEXT );
    SelectObject( di->hDC, g_font_link );
    r.left += 12;
    DrawTextA( di->hDC, text, -1, &r, DT_SINGLELINE | DT_VCENTER | DT_LEFT );
    if (di->itemState & (ODS_FOCUS | ODS_SELECTED))
    {
        HPEN pen = CreatePen( PS_SOLID, 2, COL_TEXT ), op = SelectObject( di->hDC, pen );
        HGDIOBJ ob = SelectObject( di->hDC, GetStockObject( NULL_BRUSH ) );
        Rectangle( di->hDC, di->rcItem.left + 1, di->rcItem.top + 1, di->rcItem.right - 1, di->rcItem.bottom - 1 );
        SelectObject( di->hDC, op ); SelectObject( di->hDC, ob );
        DeleteObject( pen );
    }
}

static HFONT make_font( int height, int weight );

/* The fonts that follow the screen's height. */
static void make_screen_fonts( void )
{
    if (g_font_clock) DeleteObject( g_font_clock );
    if (g_font_date) DeleteObject( g_font_date );
    if (g_font_avatar) DeleteObject( g_font_avatar );
    int mh = g_main.bottom > g_main.top ? g_main.bottom - g_main.top : g_sh;
    g_font_clock  = make_font( mh * 16 / 100, FW_LIGHT );
    g_font_date   = make_font( mh * 6 / 100, FW_LIGHT );
    g_font_avatar = make_font( mh / 13, FW_LIGHT );
}

static void place( HWND c, int x, int y, int w, int h )
{
    if (c) SetWindowPos( c, NULL, x, y, w, h, SWP_NOZORDER | SWP_NOACTIVATE );
}

/* Where every control goes on a g_sw x g_sh screen (the same places WinMain
 * creates them at). */
static void layout( HWND hwnd )
{
    /* on the main display (g_main; the whole screen when only one is known) */
    int ox = g_main.left, oy = g_main.top, i;
    int sw = ox + (g_main.right - g_main.left), sh = oy + (g_main.bottom - g_main.top);
    int cx = (g_main.left + g_main.right) / 2, cy = (g_main.top + g_main.bottom) / 2 - 60;

    if (g_sas)
    {
        for (i = 0; i < 3; i++) place( GetDlgItem( hwnd, ID_SAS_LOCK + i ), cx - 160, cy - 90 + i * 56, 320, 46 );
        place( GetDlgItem( hwnd, ID_SAS_CANCEL ), cx - 75, sh - 120, 150, 34 );
        place( g_power, sw - 72, sh - 72, 48, 48 );
        return;
    }
    place( g_title, cx - 300, cy - 130, 600, 52 );
    place( g_user_label, cx - 150, cy - 40, 300, 22 );
    place( g_user, cx - 150, cy - 16, 300, 30 );
    place( g_prompt, cx - 150, cy + 26, 300, 22 );
    place( g_secret, cx - 150, cy + 50, 300, 30 );
    place( g_submit, cx - 150, cy + 94, 300, 32 );
    place( g_status, cx - 300, cy + 140, 600, 44 );
    place( g_power, sw - 72, sh - 72, 48, 48 );
    place( GetDlgItem( hwnd, ID_EASE ), sw - 132, sh - 72, 48, 48 );
    place( g_other, ox + 24, sh - 76, 220, 52 );
    for (i = 0; i < g_nlocal; i++) place( g_local_btn[i], ox + 24, sh - 76 - 52 * (g_nlocal - i), 220, 48 );
}

/* The screen changed size: fill it again. The lock screen is often started
 * while the monitor is asleep -- a DisplayPort monitor that sleeps leaves the
 * system altogether, so the lock screen's X server comes up at a stand-in size
 * -- and the monitor comes back after. Measured once, the lock screen then sat
 * in the top-left corner of the real screen (David 2026-11-20). Windows'
 * LogonUI follows display changes the same way. */
static void fit_screen( HWND hwnd )
{
    int sx, sy, sw, sh, n;
    char sig[sizeof(g_mon_sig)];
    RECT mon[8], main;

#ifdef SG_MUTANT_GREETER_FIXED_SIZE
    return;
#endif
    sync_backdrops();
    screen_rect( &sx, &sy, &sw, &sh );
    if (sw <= 0 || sh <= 0) return;
    /* the same size and the same monitors in it: nothing to do */
    if (sw == g_sw && sh == g_sh && sx == g_sx && sy == g_sy)
    {
        read_monitors( mon, &n, &main, sig, sizeof(sig) );
        if (!strcmp( sig, g_mon_sig )) return;
    }
    g_sw = sw;
    g_sh = sh;
    g_sx = sx;
    g_sy = sy;
    take_monitors();
    make_screen_fonts();
    if (g_pattern) { DeleteObject( g_pattern ); g_pattern = NULL; }
    if (g_bmp_sharp) { DeleteObject( g_bmp_sharp ); g_bmp_sharp = NULL; }
    if (g_bmp_blur) { DeleteObject( g_bmp_blur ); g_bmp_blur = NULL; }
    prepare_picture();
    SetWindowPos( hwnd, NULL, sx, sy, sw, sh, SWP_NOZORDER | SWP_NOACTIVATE );
    layout( hwnd );
    InvalidateRect( hwnd, NULL, TRUE );
}

static LRESULT CALLBACK wndproc( HWND hwnd, UINT msg, WPARAM wp, LPARAM lp )
{
    switch (msg)
    {
    case WM_DISPLAYCHANGE:
        fit_screen( hwnd );
        break;
    case WM_DRAWITEM:
        if (wp == ID_POWER) { draw_power( (const DRAWITEMSTRUCT *)lp ); return TRUE; }
        if (wp == ID_EASE)
        {
            sg_ease_draw( (const DRAWITEMSTRUCT *)lp, RGB(0x1A, 0x16, 0x40), RGB(0x40, 0x30, 0x70), RGB(0xFF, 0xFF, 0xFF) );
            return TRUE;
        }
        if ((wp >= ID_SAS_LOCK && wp <= ID_SAS_TASKMGR) || wp == ID_OTHER || (wp >= ID_LOCAL_FIRST && wp < ID_LOCAL_FIRST + 8))
        {
            draw_link( hwnd, (const DRAWITEMSTRUCT *)lp );
            return TRUE;
        }
        break;
    case WM_CTLCOLORSTATIC:
    {
        HDC dc = (HDC)wp;
        /* the password box while it is checked (disabled edits colour as
         * statics): grey, plainly not taking typing */
        if ((HWND)lp == g_secret)
        {
            static HBRUSH grey;
            if (!grey) grey = CreateSolidBrush( RGB(0xc8, 0xc8, 0xc8) );
            SetBkColor( dc, RGB(0xc8, 0xc8, 0xc8) );
            return (LRESULT)grey;
        }
        /* A real brush, not NULL_BRUSH. A transparent static never erases what
         * it drew last time, so any change of text or font leaves the previous
         * one underneath -- two overlapping titles in different sizes, which
         * looks like a font bug and is really a painting one. Over a picture
         * the brush is the blurred picture itself, aligned to where the
         * control sits, so the erase is still real. */
        SetTextColor( dc, GetWindowLongPtrA( (HWND)lp, GWLP_USERDATA ) ? COL_ERR : COL_TEXT );
        if (g_pattern)
        {
            POINT o = { 0, 0 };
            MapWindowPoints( (HWND)lp, hwnd, &o, 1 );
            SetBrushOrgEx( dc, -o.x, -o.y, NULL );
            SetBkMode( dc, TRANSPARENT );
            return (LRESULT)g_pattern;
        }
        SetBkColor( dc, COL_BG );
        return (LRESULT)g_bg;
    }
    case WM_ERASEBKGND:
        return 1;
    case WM_PAINT:
        paint( hwnd );
        return 0;
    case WM_TIMER:
        /* and in case the change came with no WM_DISPLAYCHANGE */
        fit_screen( hwnd );
        if (g_curtain)
        {
            char t[64], d[128];
            format_clock( t, sizeof(t), d, sizeof(d) );
            if (strcmp( t, g_clock_text )) InvalidateRect( hwnd, NULL, FALSE );
        }
        return 0;
    case WM_LBUTTONDOWN:
    case WM_RBUTTONDOWN:
    case WM_MOUSEWHEEL:
        lift_curtain( hwnd );
        return 0;
    case WM_COMMAND:
        if (LOWORD(wp) == ID_SUBMIT) submit();
        else if (LOWORD(wp) == ID_POWER) power_menu( hwnd );
        else if (LOWORD(wp) == ID_EASE) sg_ease_menu( hwnd, (HWND)lp );
        else if (LOWORD(wp) == ID_OTHER) last_user_mode( FALSE );
        else if (LOWORD(wp) >= ID_LOCAL_FIRST && LOWORD(wp) < ID_LOCAL_FIRST + 8) pick_local( LOWORD(wp) - ID_LOCAL_FIRST );
        else if (LOWORD(wp) == ID_SAS_LOCK) sas_choose( hwnd, "lock" );
        else if (LOWORD(wp) == ID_SAS_SIGNOUT) sas_choose( hwnd, "signout" );
        else if (LOWORD(wp) == ID_SAS_TASKMGR) sas_choose( hwnd, "taskmgr" );
        else if (LOWORD(wp) == ID_SAS_CANCEL) sas_choose( hwnd, "cancel" );
        return 0;
    case WM_BRIDGE_LINE:
    {
        char *line = (char *)lp;
        handle_bridge_line( hwnd, line );
        SecureZeroMemory( line, strlen( line ) );
        free( line );
        return 0;
    }
    case WM_BRIDGE_EOF:
        /* The bridge is gone; there is no one to authenticate with. */
        PostMessage( hwnd, WM_CLOSE, 0, 0 );
        return 0;
    case WM_DESTROY:
        PostQuitMessage( 0 );
        return 0;
    }
    return DefWindowProcA( hwnd, msg, wp, lp );
}

static HFONT make_font( int height, int weight )
{
    return CreateFontA( height, 0, 0, 0, weight, FALSE, FALSE, FALSE,
                        DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                        CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_SWISS, "Segoe UI" );
}

int WINAPI WinMain( HINSTANCE inst, HINSTANCE prev, LPSTR cmdline, int show )
{
    WNDCLASSA wc = {0};
    HWND hwnd;
    MSG msg;
    int sw, sh, cx, cy, i;
    const char *curtain = getenv( "SG_GREETER_CURTAIN" );

    (void)prev; (void)show;
    CoInitializeEx( NULL, COINIT_APARTMENTTHREADED );
    if (cmdline && !strncmp( cmdline, "/lock ", 6 ) && cmdline[6]) g_lock_user = cmdline + 6;
    if (cmdline && !strncmp( cmdline, "/sas ", 5 ) && cmdline[5]) { g_lock_user = cmdline + 5; g_sas = TRUE; }
    g_in  = GetStdHandle( STD_INPUT_HANDLE );
    g_out = GetStdHandle( STD_OUTPUT_HANDLE );

    g_font_big   = make_font( 42, FW_LIGHT );
    g_font       = make_font( 20, FW_NORMAL );
    g_font_small = make_font( 16, FW_NORMAL );

    wc.lpfnWndProc   = wndproc;
    wc.hInstance     = inst;
    wc.hCursor       = LoadCursorA( NULL, (LPCSTR)IDC_ARROW );
    g_bg = CreateSolidBrush( COL_BG );
    wc.hbrBackground = g_bg;
    wc.lpszClassName = "SgGreeter";
    RegisterClassA( &wc );
    wc.lpfnWndProc   = back_proc;
    wc.lpszClassName = "SgGreeterBack";
    RegisterClassA( &wc );

    screen_rect( &g_sx, &g_sy, &g_sw, &g_sh );
    sw = g_sw;
    sh = g_sh;
    take_monitors();
    make_screen_fonts();
    prepare_picture();
    g_curtain = !(curtain && !strcmp( curtain, "0" )) && !g_sas;
    g_font_link = make_font( 26, FW_NORMAL );

    /* Fills the desktop: this is the login screen, not a dialog on top of
     * something. WS_POPUP so it carries no caption or border. */
    hwnd = CreateWindowExA( 0, "SgGreeter", "Sign in", WS_POPUP | WS_CLIPCHILDREN,
                            g_sx, g_sy, sw, sh, NULL, NULL, inst, NULL );
    g_main_hwnd = hwnd;
    sync_backdrops();   /* the picture on the other displays */

    cx = sw / 2;
    cy = sh / 2 - 60;

    if (g_sas)
    {
        static const struct { int id; const char *text; } links[] =
            { { ID_SAS_LOCK, "Lock" }, { ID_SAS_SIGNOUT, "Sign out" }, { ID_SAS_TASKMGR, "Task Manager" } };
        HWND c;
        for (i = 0; i < 3; i++)
            CreateWindowExA( 0, "BUTTON", links[i].text, WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_OWNERDRAW,
                             cx - 160, cy - 90 + i * 56, 320, 46, hwnd, (HMENU)(INT_PTR)links[i].id, inst, NULL );
        c = CreateWindowExA( 0, "BUTTON", "Cancel", WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_PUSHBUTTON,
                             cx - 75, sh - 120, 150, 34, hwnd, (HMENU)ID_SAS_CANCEL, inst, NULL );
        SendMessageA( c, WM_SETFONT, (WPARAM)g_font, TRUE );
        g_power = CreateWindowExA( 0, "BUTTON", "", WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_OWNERDRAW,
                                   sw - 72, sh - 72, 48, 48, hwnd, (HMENU)ID_POWER, inst, NULL );
        layout( hwnd );   /* on the main display */
        ShowWindow( hwnd, SW_SHOW );
        UpdateWindow( hwnd );
        SetTimer( hwnd, 1, 1000, NULL );   /* fit_screen */
        refresh_sleep_caps();
        SetFocus( GetDlgItem( hwnd, ID_SAS_LOCK ) );
        CloseHandle( CreateThread( NULL, 0, reader_thread, hwnd, 0, NULL ) );
        send_line( "HELLO" );
        for (i = 1; i < 256; i++)
            if (GetAsyncKeyState( i ) & 0x8000) g_held[i] = TRUE;   /* Ctrl, Alt, Del still down */
        while (GetMessageA( &msg, NULL, 0, 0 ))
        {
            if (msg.message == WM_KEYDOWN || msg.message == WM_SYSKEYDOWN)
            {
                BYTE k = (BYTE)msg.wParam;
                if (g_held[k]) continue;
                if (k == VK_ESCAPE) { sas_choose( hwnd, "cancel" ); continue; }
                if (k == VK_RETURN && GetFocus()) { SendMessageA( GetFocus(), BM_CLICK, 0, 0 ); continue; }
                if (k == VK_DOWN || k == VK_UP) { SetFocus( GetNextDlgTabItem( hwnd, GetFocus(), k == VK_UP ) ); continue; }
            }
            else if (msg.message == WM_KEYUP || msg.message == WM_SYSKEYUP)
            {
                if (g_held[(BYTE)msg.wParam]) { g_held[(BYTE)msg.wParam] = FALSE; continue; }
            }
            if (!IsDialogMessageA( hwnd, &msg ))
            {
                TranslateMessage( &msg );
                DispatchMessageA( &msg );
            }
        }
        return 0;
    }

    g_title = CreateWindowExA( 0, "STATIC", g_lock_user ? "Locked" : "Stained Glass OS",
                     WS_CHILD | WS_VISIBLE | SS_CENTER,
                     cx - 300, cy - 130, 600, 52, hwnd, NULL, inst, NULL );

    g_user_label = CreateWindowExA( 0, "STATIC", "User name", WS_CHILD | WS_VISIBLE,
                     cx - 150, cy - 40, 300, 22, hwnd, NULL, inst, NULL );
    g_user = CreateWindowExA( WS_EX_CLIENTEDGE, "EDIT", "",
                     WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_AUTOHSCROLL,
                     cx - 150, cy - 16, 300, 30, hwnd, (HMENU)ID_USER, inst, NULL );

    g_prompt = CreateWindowExA( 0, "STATIC", "", WS_CHILD | WS_VISIBLE,
                     cx - 150, cy + 26, 300, 22, hwnd, (HMENU)ID_PROMPT, inst, NULL );
    g_secret = CreateWindowExA( WS_EX_CLIENTEDGE, "EDIT", "",
                     WS_CHILD | WS_TABSTOP | ES_PASSWORD | ES_AUTOHSCROLL,
                     cx - 150, cy + 50, 300, 30, hwnd, (HMENU)ID_SECRET, inst, NULL );

    g_submit = CreateWindowExA( 0, "BUTTON", "Sign in",
                     WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_DEFPUSHBUTTON,
                     cx - 150, cy + 94, 300, 32, hwnd, (HMENU)ID_SUBMIT, inst, NULL );

    g_status = CreateWindowExA( 0, "STATIC", "", WS_CHILD | WS_VISIBLE | SS_CENTER,
                     cx - 300, cy + 140, 600, 44, hwnd, (HMENU)ID_STATUS, inst, NULL );

    g_power = CreateWindowExA( 0, "BUTTON", "", WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_OWNERDRAW,
                     sw - 72, sh - 72, 48, 48, hwnd, (HMENU)ID_POWER, inst, NULL );
    /* Ease of Access beside it, as on Windows: a keyboard for a computer
     * without one (sg-ease.h) */
    sg_ease_button( hwnd, sw - 132, sh - 72, 48, ID_EASE, inst );
    /* "Other user", bottom left as on Windows: shown with the last account */
    g_other = CreateWindowExA( 0, "BUTTON", "Other user", WS_CHILD | WS_TABSTOP | BS_OWNERDRAW,
                     24, sh - 76, 220, 52, hwnd, (HMENU)ID_OTHER, inst, NULL );

    /* Set once, at creation. Sweeping every child afterwards is how the title
     * ended up with two fonts painted on top of each other. */
    {
        HWND c;
        for (c = GetWindow( hwnd, GW_CHILD ); c; c = GetWindow( c, GW_HWNDNEXT ))
        {
            HFONT f = g_font;
            if (c == g_title)  f = g_font_big;
            if (c == g_status) f = g_font_small;
            SendMessageA( c, WM_SETFONT, (WPARAM)f, TRUE );
        }
    }

    if (g_lock_user)
    {
        SetWindowTextA( g_user, g_lock_user );
        EnableWindow( g_user, FALSE );
    }
    if (g_curtain) show_form( hwnd, FALSE );
    layout( hwnd );   /* on the main display */
    ShowWindow( hwnd, SW_SHOW );
    UpdateWindow( hwnd );
    SetTimer( hwnd, 1, 1000, NULL );
    refresh_sleep_caps();
    want_focus( g_user );
    if (g_curtain) SetFocus( hwnd );
    CloseHandle( CreateThread( NULL, 0, reader_thread, hwnd, 0, NULL ) );
    send_line( "HELLO" );
    /* the touch keyboard, to show itself for a touched text box with no
     * keyboard attached */
    sg_ease_start();

    /* Keys already down when this screen appeared -- the L of Win+L, still
     * held while the lock screen comes up -- are not typing: as on Windows,
     * they are ignored until they are released, so their auto-repeat never
     * fills the password box ("llllll..." and "The password is incorrect").
     * A key is "held" if the system says it is down now, or if its first
     * message here is already a repeat (lParam bit 30: it was down before). */
    for (i = 1; i < 256; i++)
        if (GetAsyncKeyState( i ) & 0x8000) g_held[i] = TRUE;

    while (GetMessageA( &msg, NULL, 0, 0 ))
    {
        if (msg.message == WM_KEYDOWN || msg.message == WM_SYSKEYDOWN)
        {
            BYTE k = (BYTE)msg.wParam;
            if (g_held[k] || ((msg.lParam & (1 << 30)) && !g_pressed[k]))
            {
                g_held[k] = TRUE;
                continue;
            }
            g_pressed[k] = TRUE;
        }
        else if (msg.message == WM_KEYUP || msg.message == WM_SYSKEYUP)
        {
            BYTE k = (BYTE)msg.wParam;
            g_pressed[k] = FALSE;
            if (g_held[k]) { g_held[k] = FALSE; continue; }
        }
        /* A key lifts the curtain, and -- unlike Enter or Escape, which only
         * lift it -- goes on to the box that now has the focus, so a person
         * (or remote-support tool) who just starts typing loses nothing. */
        if (g_curtain && (msg.message == WM_KEYDOWN || msg.message == WM_SYSKEYDOWN))
        {
            WPARAM k = msg.wParam;
            lift_curtain( hwnd );
            if (k == VK_RETURN || k == VK_ESCAPE || k == VK_SPACE || k == VK_SHIFT || k == VK_CONTROL
                || k == VK_MENU || k == VK_LWIN || k == VK_RWIN || !GetFocus()) continue;
            msg.hwnd = GetFocus();
        }
        if (msg.message == WM_KEYDOWN && msg.wParam == VK_RETURN) { submit(); continue; }
#ifndef SG_MUTANT_NO_SELECT_ALL
        /* Ctrl+A selects what was typed, to type over it (the classic edit
         * control has no Ctrl+A of its own; QA 2026-10-02: a wrong password
         * could only be cleared a character at a time) */
        if (msg.message == WM_KEYDOWN && msg.wParam == 'A' && (GetKeyState( VK_CONTROL ) & 0x8000) &&
            (msg.hwnd == g_user || msg.hwnd == g_secret))
        {
            SendMessageA( msg.hwnd, EM_SETSEL, 0, -1 );
            continue;
        }
#endif
        if (!IsDialogMessageA( hwnd, &msg ))
        {
            TranslateMessage( &msg );
            DispatchMessageA( &msg );
        }
    }
    return 0;
}
