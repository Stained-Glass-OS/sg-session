/* xembed-tray-test.sh's Linux program: a tray icon as GTK's GtkStatusIcon makes one -- a window
 * ("Gate Tray", class GateTrayApp) it asks the freedesktop system tray to dock
 * (SYSTEM_TRAY_REQUEST_DOCK to the owner of _NET_SYSTEM_TRAY_S0), green, mapped once embedded
 * (_XEMBED_INFO). Each button pressed on it is written to argv[1] ("press N"); "gone" when told to
 * quit by a byte on its standard input, after destroying its window.
 * SPDX-License-Identifier: AGPL-3.0-or-later */
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <sys/select.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/Xatom.h>
int main( int argc, char **argv )
{
    Display *d = XOpenDisplay( NULL );
    Window win, tray = None;
    XClassHint hint = { (char *)"gatetray", (char *)"GateTrayApp" };
    Atom sel, info;
    unsigned long xinfo[2] = { 0, 1 };
    XEvent ev;
    FILE *out;
    int i;
    if (!d || argc < 2 || !(out = fopen( argv[1], "a" ))) return 2;
    setvbuf( out, NULL, _IOLBF, 0 );
    win = XCreateSimpleWindow( d, DefaultRootWindow( d ), 0, 0, 24, 24, 0, 0, 0x20c040 );
    XStoreName( d, win, "Gate Tray" );
    XSetClassHint( d, win, &hint );
    info = XInternAtom( d, "_XEMBED_INFO", False );
    XChangeProperty( d, win, info, info, 32, PropModeReplace, (unsigned char *)xinfo, 2 );
    XSelectInput( d, win, ButtonPressMask | ExposureMask | StructureNotifyMask );
    sel = XInternAtom( d, "_NET_SYSTEM_TRAY_S0", False );
    for (i = 0; i < 100 && (tray = XGetSelectionOwner( d, sel )) == None; i++) usleep( 100000 );
    if (tray == None) { fprintf( out, "no tray\n" ); return 1; }
    memset( &ev, 0, sizeof(ev) );
    ev.xclient.type = ClientMessage;
    ev.xclient.window = tray;
    ev.xclient.message_type = XInternAtom( d, "_NET_SYSTEM_TRAY_OPCODE", False );
    ev.xclient.format = 32;
    ev.xclient.data.l[0] = CurrentTime;
    ev.xclient.data.l[1] = 0;   /* SYSTEM_TRAY_REQUEST_DOCK */
    ev.xclient.data.l[2] = (long)win;
    XSendEvent( d, tray, False, NoEventMask, &ev );
    XFlush( d );
    fprintf( out, "asked to dock %lx\n", win );
    for (;;)
    {
        fd_set fds;
        int xfd = ConnectionNumber( d );
        while (XPending( d ))
        {
            XNextEvent( d, &ev );
            if (ev.type == ButtonPress) fprintf( out, "press %u\n", ev.xbutton.button );
            else if (ev.type == ReparentNotify) fprintf( out, "embedded in %lx\n", ev.xreparent.parent );
        }
        FD_ZERO( &fds ); FD_SET( xfd, &fds ); FD_SET( 0, &fds );
        if (select( xfd + 1, &fds, NULL, NULL, NULL ) > 0 && FD_ISSET( 0, &fds ))
        {
            XDestroyWindow( d, win );
            XSync( d, False );
            fprintf( out, "gone\n" );
            return 0;
        }
    }
}
