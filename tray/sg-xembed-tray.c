/*
 * sg-xembed-tray -- Linux programs' old X tray icons in the taskbar.
 *
 * Programs older than StatusNotifierItem draw their notification-area icon
 * in a small X window they give to whoever owns the selection
 * _NET_SYSTEM_TRAY_S<screen> (the freedesktop system tray, XEmbed): GTK 2
 * and GTK 3's GtkStatusIcon, Java's SystemTray, Xfce's and older programs.
 * Nothing in the session owned it, and their icons were nowhere.
 *
 * This is that tray. Each icon window docked here is embedded (XEmbed) in a
 * window of ours kept off the screen, its pixels read from it (Composite)
 * and shown as a StatusNotifierItem on the session bus -- which
 * sg-sni-bridge, the session's watcher and host, puts in the taskbar's
 * notification area beside every other icon. A click there comes back as
 * Activate (left), SecondaryActivate (middle) or ContextMenu (right): our
 * window is brought under the pointer with the icon in it, and the button is
 * pressed there (XTest), so the program sees a click on its icon and opens
 * its menu or window where the person clicked -- as KDE's xembedsniproxy.
 *
 *   sg-xembed-tray        runs until the X server or the session bus goes
 *   SG_XEMBED_LOG=<file>  says what it did (gates)
 *
 * Copyright (C) 2026 Stained Glass OS contributors
 * SPDX-License-Identifier: AGPL-3.0-or-later
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <unistd.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/Xatom.h>
#include <X11/extensions/Xcomposite.h>
#include <X11/extensions/XTest.h>
#include <gio/gio.h>

#define ICON_PX 32
#define SYSTEM_TRAY_REQUEST_DOCK 0
#define XEMBED_EMBEDDED_NOTIFY 0
#define XEMBED_MAPPED 1

struct icon
{
    struct icon *next;
    Window win;          /* the program's icon window */
    Window box;          /* ours, off the screen, the icon inside */
    int n;
    char path[64];
    guint reg;
    char title[256];
    char id[128];
    GVariant *pixmap;    /* a(iiay), floating ref sunk */
    guint32 sum;
    gint64 clicked_until; /* the box is under the pointer until then (a click's) */
};

static Display *dpy;
static Window root, manager;
static Atom a_selection, a_opcode, a_manager, a_xembed, a_xembed_info, a_net_wm_name, a_utf8, a_orientation, a_visual;
static struct icon *icons;
static int next_n = 1;
static GDBusConnection *bus;
static GDBusNodeInfo *node;
static int have_xtest, have_composite;
static const char *log_path;

static void say( const char *fmt, ... )
{
    FILE *f;
    va_list ap;
    if (!log_path || !(f = fopen( log_path, "a" ))) return;
    va_start( ap, fmt );
    vfprintf( f, fmt, ap );
    va_end( ap );
    fputc( '\n', f );
    fclose( f );
}

static int x_error( Display *d, XErrorEvent *e )
{
    (void)d;
    say( "X error %d (request %d) on %lx", e->error_code, e->request_code, e->resourceid );
    return 0;
}

static const char item_xml[] =
    "<node><interface name='org.kde.StatusNotifierItem'>"
    "<property name='Category' type='s' access='read'/>"
    "<property name='Id' type='s' access='read'/>"
    "<property name='Title' type='s' access='read'/>"
    "<property name='Status' type='s' access='read'/>"
    "<property name='IconName' type='s' access='read'/>"
    "<property name='IconPixmap' type='a(iiay)' access='read'/>"
    "<property name='ToolTip' type='(sa(iiay)ss)' access='read'/>"
    "<property name='ItemIsMenu' type='b' access='read'/>"
    "<method name='Activate'><arg type='i' direction='in'/><arg type='i' direction='in'/></method>"
    "<method name='SecondaryActivate'><arg type='i' direction='in'/><arg type='i' direction='in'/></method>"
    "<method name='ContextMenu'><arg type='i' direction='in'/><arg type='i' direction='in'/></method>"
    "<method name='Scroll'><arg type='i' direction='in'/><arg type='s' direction='in'/></method>"
    "<signal name='NewIcon'/><signal name='NewTitle'/><signal name='NewToolTip'/><signal name='NewStatus'><arg type='s'/></signal>"
    "</interface></node>";

static struct icon *find_icon( Window w )
{
    struct icon *ic;
    for (ic = icons; ic; ic = ic->next) if (ic->win == w || ic->box == w) return ic;
    return NULL;
}

/* the icon's name: _NET_WM_NAME, WM_NAME, else its program's class */
static void read_names( struct icon *ic )
{
    XClassHint ch = { NULL, NULL };
    unsigned char *prop = NULL;
    Atom type;
    int format;
    unsigned long count, rest;
    char *name = NULL;

    ic->title[0] = ic->id[0] = 0;
    if (XGetClassHint( dpy, ic->win, &ch ))
    {
        snprintf( ic->id, sizeof(ic->id), "%s", ch.res_class ? ch.res_class : ch.res_name ? ch.res_name : "" );
        if (ch.res_name) XFree( ch.res_name );
        if (ch.res_class) XFree( ch.res_class );
    }
    if (XGetWindowProperty( dpy, ic->win, a_net_wm_name, 0, 256, False, a_utf8, &type, &format, &count, &rest, &prop ) == Success
        && prop && count)
        snprintf( ic->title, sizeof(ic->title), "%s", (char *)prop );
    if (prop) XFree( prop );
    if (!ic->title[0] && XFetchName( dpy, ic->win, &name ) && name)
    {
        snprintf( ic->title, sizeof(ic->title), "%s", name );
        XFree( name );
    }
    if (!ic->title[0]) snprintf( ic->title, sizeof(ic->title), "%s", ic->id );
    if (!ic->id[0]) snprintf( ic->id, sizeof(ic->id), "xembed-%d", ic->n );
}

/* the icon's pixels as ARGB32 in network order; FALSE when they could not be read */
static gboolean capture( struct icon *ic )
{
    XWindowAttributes wa;
    XImage *img = NULL;
    Pixmap pm = None;
    int x, y, w, h, opaque;
    guint8 *argb;
    guint32 sum = 2166136261u;
    GVariantBuilder b;

    if (!XGetWindowAttributes( dpy, ic->win, &wa ) || wa.map_state != IsViewable) return FALSE;
    w = wa.width; h = wa.height;
    if (w <= 0 || h <= 0 || w > 256 || h > 256) return FALSE;
    if (have_composite) pm = XCompositeNameWindowPixmap( dpy, ic->win );
    XSync( dpy, False );
    if (pm) img = XGetImage( dpy, pm, 0, 0, w, h, AllPlanes, ZPixmap );
    if (!img) img = XGetImage( dpy, ic->win, 0, 0, w, h, AllPlanes, ZPixmap );
    if (pm) XFreePixmap( dpy, pm );
    if (!img) return FALSE;
    /* a window of depth 24 has no alpha: what it drew is opaque, and where it drew nothing
     * (its background is our box's, black) is transparent */
    opaque = wa.depth != 32;
    argb = g_malloc( (gsize)w * h * 4 );
    for (y = 0; y < h; y++)
        for (x = 0; x < w; x++)
        {
            unsigned long p = XGetPixel( img, x, y );
            guint8 a = opaque ? 0xff : (p >> 24) & 0xff, r = (p >> 16) & 0xff, g = (p >> 8) & 0xff, bl = p & 0xff;
            guint8 *o = argb + ((gsize)y * w + x) * 4;
            if (opaque && !r && !g && !bl) a = 0;
            if (!opaque && a && a != 0xff)
            {
                /* premultiplied in the window: straight alpha in the item */
                r = MIN( 255, r * 255 / a ); g = MIN( 255, g * 255 / a ); bl = MIN( 255, bl * 255 / a );
            }
            o[0] = a; o[1] = r; o[2] = g; o[3] = bl;
        }
    XDestroyImage( img );
    for (x = 0; x < w * h * 4; x++) sum = (sum ^ argb[x]) * 16777619u;
    sum ^= (guint32)w << 16 | (guint32)h;
    if (ic->pixmap && sum == ic->sum) { g_free( argb ); return FALSE; }
    ic->sum = sum;
    g_variant_builder_init( &b, G_VARIANT_TYPE( "a(iiay)" ) );
    g_variant_builder_add( &b, "(ii@ay)", w, h,
                           g_variant_new_from_data( G_VARIANT_TYPE( "ay" ), argb, (gsize)w * h * 4, TRUE, g_free, argb ) );
    if (ic->pixmap) g_variant_unref( ic->pixmap );
    ic->pixmap = g_variant_ref_sink( g_variant_builder_end( &b ) );
    return TRUE;
}

static GVariant *get_prop( GDBusConnection *c, const gchar *sender, const gchar *path, const gchar *iface,
                           const gchar *prop, GError **err, gpointer data )
{
    struct icon *ic = data;
    (void)c; (void)sender; (void)path; (void)iface; (void)err;
    if (!strcmp( prop, "Category" )) return g_variant_new_string( "ApplicationStatus" );
    if (!strcmp( prop, "Id" )) return g_variant_new_string( ic->id );
    if (!strcmp( prop, "Title" )) return g_variant_new_string( ic->title );
    if (!strcmp( prop, "Status" )) return g_variant_new_string( "Active" );
    if (!strcmp( prop, "IconName" )) return g_variant_new_string( "" );
    if (!strcmp( prop, "ItemIsMenu" )) return g_variant_new_boolean( FALSE );
    if (!strcmp( prop, "IconPixmap" ))
        return ic->pixmap ? g_variant_ref( ic->pixmap ) : g_variant_new_array( G_VARIANT_TYPE( "(iiay)" ), NULL, 0 );
    if (!strcmp( prop, "ToolTip" ))
        return g_variant_new( "(s@a(iiay)ss)", "", g_variant_new_array( G_VARIANT_TYPE( "(iiay)" ), NULL, 0 ), ic->title, "" );
    return NULL;
}

/* a click on the icon, as the person would: our box under the pointer, the icon in it at the
 * point clicked, the button pressed and let go there */
static void click( struct icon *ic, int button, int x, int y )
{
    XWindowChanges ch;
    int half = ICON_PX / 2;

#ifdef SG_MUTANT_XEMBED_NO_CLICK
    return;
#endif
    ch.x = x - half; ch.y = y - half; ch.stack_mode = Above;
    XConfigureWindow( dpy, ic->box, CWX | CWY | CWStackMode, &ch );
    XSync( dpy, False );
    if (have_xtest && !getenv( "SG_XEMBED_SENDEVENT" ))
    {
        XTestFakeMotionEvent( dpy, DefaultScreen( dpy ), x, y, CurrentTime );
        XTestFakeButtonEvent( dpy, button, True, CurrentTime );
        XTestFakeButtonEvent( dpy, button, False, CurrentTime );
    }
    else
    {
        XEvent ev;
        memset( &ev, 0, sizeof(ev) );
        ev.xbutton.type = ButtonPress;
        ev.xbutton.display = dpy;
        ev.xbutton.window = ic->win;
        ev.xbutton.root = root;
        ev.xbutton.subwindow = None;
        ev.xbutton.time = CurrentTime;
        ev.xbutton.x = half; ev.xbutton.y = half;
        ev.xbutton.x_root = x; ev.xbutton.y_root = y;
        ev.xbutton.button = button;
        ev.xbutton.same_screen = True;
        XSendEvent( dpy, ic->win, False, ButtonPressMask, &ev );
        ev.xbutton.type = ButtonRelease;
        ev.xbutton.state = Button1Mask << (button - 1);
        XSendEvent( dpy, ic->win, False, ButtonReleaseMask, &ev );
    }
    XFlush( dpy );
    /* back off the screen in a while: the program reads where its icon is to put its menu */
    ic->clicked_until = g_get_monotonic_time() + 3 * G_USEC_PER_SEC;
    say( "click %d on %s at %d,%d", button, ic->id, x, y );
}

static void method( GDBusConnection *c, const gchar *sender, const gchar *path, const gchar *iface,
                    const gchar *name, GVariant *params, GDBusMethodInvocation *inv, gpointer data )
{
    struct icon *ic = data;
    gint32 x = 0, y = 0;
    (void)c; (void)sender; (void)path; (void)iface;
    if (!strcmp( name, "Scroll" )) { g_dbus_method_invocation_return_value( inv, NULL ); return; }
    g_variant_get( params, "(ii)", &x, &y );
    g_dbus_method_invocation_return_value( inv, NULL );
    if (!strcmp( name, "Activate" )) click( ic, 1, x, y );
    else if (!strcmp( name, "SecondaryActivate" )) click( ic, 2, x, y );
    else if (!strcmp( name, "ContextMenu" )) click( ic, 3, x, y );
}

static const GDBusInterfaceVTable vtable = { method, get_prop, NULL, { 0 } };

static void emit( struct icon *ic, const char *signal )
{
    if (ic->reg) g_dbus_connection_emit_signal( bus, NULL, ic->path, "org.kde.StatusNotifierItem", signal, NULL, NULL );
}

static void register_item( struct icon *ic )
{
    const char *watchers[] = { "org.kde.StatusNotifierWatcher", "org.freedesktop.StatusNotifierWatcher" };
    unsigned int i;
    GError *err = NULL;

    if (!ic->reg)
    {
        ic->reg = g_dbus_connection_register_object( bus, ic->path, node->interfaces[0], &vtable, ic, NULL, &err );
        if (!ic->reg) { say( "register %s: %s", ic->path, err ? err->message : "?" ); g_clear_error( &err ); return; }
    }
    for (i = 0; i < G_N_ELEMENTS(watchers); i++)
    {
        GVariant *r = g_dbus_connection_call_sync( bus, watchers[i], "/StatusNotifierWatcher", watchers[i],
                                                   "RegisterStatusNotifierItem", g_variant_new( "(s)", ic->path ),
                                                   NULL, G_DBUS_CALL_FLAGS_NONE, 3000, NULL, &err );
        if (r) { g_variant_unref( r ); say( "item %s (%s, %s) registered with %s", ic->path, ic->id, ic->title, watchers[i] ); return; }
        say( "watcher %s: %s", watchers[i], err ? err->message : "?" );
        g_clear_error( &err );
    }
}

static void dock( Window w )
{
    struct icon *ic;
    XSetWindowAttributes sa;
    XWindowAttributes wa;
    XEvent ev;
    unsigned char *prop = NULL;
    Atom type;
    int format, mapped = 1;
    unsigned long count, rest;

#ifdef SG_MUTANT_XEMBED_NO_DOCK
    return;
#endif
    if (find_icon( w ) || !XGetWindowAttributes( dpy, w, &wa )) return;
    ic = g_new0( struct icon, 1 );
    ic->win = w;
    ic->n = next_n++;
    snprintf( ic->path, sizeof(ic->path), "/org/stainedglass/XEmbedTray/%d", ic->n );
    /* ours: the icon's own visual (an icon of depth 32 keeps its alpha), black behind it,
     * never managed, off the screen */
    sa.override_redirect = True;
    sa.background_pixel = 0;
    sa.border_pixel = 0;
    sa.colormap = XCreateColormap( dpy, root, wa.visual, AllocNone );
    sa.event_mask = SubstructureNotifyMask;
    ic->box = XCreateWindow( dpy, root, -2 * ICON_PX - 100, -2 * ICON_PX - 100, ICON_PX, ICON_PX, 0, wa.depth,
                             InputOutput, wa.visual,
                             CWOverrideRedirect | CWBackPixel | CWBorderPixel | CWColormap | CWEventMask, &sa );
    XStoreName( dpy, ic->box, "sg-xembed-tray" );
    if (have_composite) XCompositeRedirectWindow( dpy, ic->box, CompositeRedirectAutomatic );
    XSelectInput( dpy, w, StructureNotifyMask | PropertyChangeMask );
    XReparentWindow( dpy, w, ic->box, 0, 0 );
    XResizeWindow( dpy, w, ICON_PX, ICON_PX );
    memset( &ev, 0, sizeof(ev) );
    ev.xclient.type = ClientMessage;
    ev.xclient.window = w;
    ev.xclient.message_type = a_xembed;
    ev.xclient.format = 32;
    ev.xclient.data.l[0] = CurrentTime;
    ev.xclient.data.l[1] = XEMBED_EMBEDDED_NOTIFY;
    ev.xclient.data.l[3] = (long)ic->box;
    ev.xclient.data.l[4] = 0;
    XSendEvent( dpy, w, False, NoEventMask, &ev );
    if (XGetWindowProperty( dpy, w, a_xembed_info, 0, 2, False, a_xembed_info, &type, &format, &count, &rest, &prop ) == Success
        && prop && count >= 2)
        mapped = (((unsigned long *)prop)[1] & XEMBED_MAPPED) != 0;
    if (prop) XFree( prop );
    if (mapped) XMapWindow( dpy, w );
    XMapWindow( dpy, ic->box );
    XSync( dpy, False );
    read_names( ic );
    ic->next = icons;
    icons = ic;
    say( "docked %lx (%s, %s) in %lx", w, ic->id, ic->title, ic->box );
}

static void undock( struct icon *ic )
{
    struct icon **p;
    for (p = &icons; *p; p = &(*p)->next) if (*p == ic) { *p = ic->next; break; }
    if (ic->reg) g_dbus_connection_unregister_object( bus, ic->reg );
    XDestroyWindow( dpy, ic->box );
    XFlush( dpy );
    say( "gone %s (%s)", ic->path, ic->id );
    if (ic->pixmap) g_variant_unref( ic->pixmap );
    g_free( ic );
}

static void handle( XEvent *ev )
{
    struct icon *ic;
    switch (ev->type)
    {
    case ClientMessage:
        if (ev->xclient.message_type == a_opcode && ev->xclient.data.l[1] == SYSTEM_TRAY_REQUEST_DOCK)
            dock( (Window)ev->xclient.data.l[2] );
        break;
    case DestroyNotify:
        if ((ic = find_icon( ev->xdestroywindow.window )) && ic->win == ev->xdestroywindow.window) undock( ic );
        break;
    case ReparentNotify:
        /* the program took its icon back (hidden: gtk_status_icon_set_visible) */
        if ((ic = find_icon( ev->xreparent.window )) && ic->win == ev->xreparent.window && ev->xreparent.parent != ic->box)
            undock( ic );
        break;
    case PropertyNotify:
        if ((ic = find_icon( ev->xproperty.window )) && ic->win == ev->xproperty.window)
        {
            if (ev->xproperty.atom == a_xembed_info)
            {
                unsigned char *prop = NULL;
                Atom type;
                int format;
                unsigned long count, rest;
                if (XGetWindowProperty( dpy, ic->win, a_xembed_info, 0, 2, False, a_xembed_info, &type, &format,
                                        &count, &rest, &prop ) == Success && prop && count >= 2)
                {
                    if (((unsigned long *)prop)[1] & XEMBED_MAPPED) XMapWindow( dpy, ic->win );
                    else XUnmapWindow( dpy, ic->win );
                }
                if (prop) XFree( prop );
            }
            else if (ev->xproperty.atom == a_net_wm_name || ev->xproperty.atom == XA_WM_NAME)
            {
                read_names( ic );
                emit( ic, "NewTitle" );
                emit( ic, "NewToolTip" );
            }
        }
        break;
    case SelectionClear:
        if (ev->xselectionclear.selection == a_selection)
        {
            say( "another tray took the selection" );
            exit( 0 );
        }
        break;
    }
}

static gboolean x_ready( GIOChannel *ch, GIOCondition cond, gpointer data )
{
    (void)ch; (void)data;
    if (cond & (G_IO_HUP | G_IO_ERR)) exit( 0 );
    while (XPending( dpy ))
    {
        XEvent ev;
        XNextEvent( dpy, &ev );
        handle( &ev );
    }
    return TRUE;
}

/* every half second: icons whose pixels changed (or first came) go to the taskbar; a box
 * brought under the pointer for a click goes back off the screen */
static gboolean tick( gpointer data )
{
    struct icon *ic;
    gint64 now = g_get_monotonic_time();
    (void)data;
    for (ic = icons; ic; ic = ic->next)
    {
        if (ic->clicked_until && now > ic->clicked_until)
        {
            XMoveWindow( dpy, ic->box, -2 * ICON_PX - 100, -2 * ICON_PX - 100 );
            ic->clicked_until = 0;
        }
        if (capture( ic ))
        {
            if (!ic->reg) register_item( ic );
            else emit( ic, "NewIcon" );
            say( "icon %s: %08x", ic->id, ic->sum );
        }
    }
    XFlush( dpy );
    return TRUE;
}

int main( void )
{
    char name[64];
    int ev_base, err_base, major, minor, screen;
    long orientation = 0;
    XVisualInfo vi;
    XEvent ev;
    GError *err = NULL;
    GIOChannel *ch;

    log_path = getenv( "SG_XEMBED_LOG" );
    if (!(dpy = XOpenDisplay( NULL ))) { fprintf( stderr, "sg-xembed-tray: no X display\n" ); return 1; }
    XSetErrorHandler( x_error );
    if (!(bus = g_bus_get_sync( G_BUS_TYPE_SESSION, NULL, &err )))
    {
        fprintf( stderr, "sg-xembed-tray: no session bus: %s\n", err->message );
        return 1;
    }
    node = g_dbus_node_info_new_for_xml( item_xml, NULL );
    screen = DefaultScreen( dpy );
    root = RootWindow( dpy, screen );
    have_composite = XCompositeQueryExtension( dpy, &ev_base, &err_base ) && XCompositeQueryVersion( dpy, &major, &minor )
                     && (major > 0 || minor >= 2);
    have_xtest = XTestQueryExtension( dpy, &ev_base, &err_base, &major, &minor );
    snprintf( name, sizeof(name), "_NET_SYSTEM_TRAY_S%d", screen );
    a_selection = XInternAtom( dpy, name, False );
    a_opcode = XInternAtom( dpy, "_NET_SYSTEM_TRAY_OPCODE", False );
    a_manager = XInternAtom( dpy, "MANAGER", False );
    a_xembed = XInternAtom( dpy, "_XEMBED", False );
    a_xembed_info = XInternAtom( dpy, "_XEMBED_INFO", False );
    a_net_wm_name = XInternAtom( dpy, "_NET_WM_NAME", False );
    a_utf8 = XInternAtom( dpy, "UTF8_STRING", False );
    a_orientation = XInternAtom( dpy, "_NET_SYSTEM_TRAY_ORIENTATION", False );
    a_visual = XInternAtom( dpy, "_NET_SYSTEM_TRAY_VISUAL", False );
    if (XGetSelectionOwner( dpy, a_selection ) != None)
    {
        fprintf( stderr, "sg-xembed-tray: %s has an owner already\n", name );
        return 0;
    }
    manager = XCreateSimpleWindow( dpy, root, -1, -1, 1, 1, 0, 0, 0 );
    XChangeProperty( dpy, manager, a_orientation, XA_CARDINAL, 32, PropModeReplace, (unsigned char *)&orientation, 1 );
    /* an icon with alpha, where a program can: a visual of depth 32 */
    if (XMatchVisualInfo( dpy, screen, 32, TrueColor, &vi ))
    {
        long id = (long)XVisualIDFromVisual( vi.visual );
        XChangeProperty( dpy, manager, a_visual, XA_VISUALID, 32, PropModeReplace, (unsigned char *)&id, 1 );
    }
    XSetSelectionOwner( dpy, a_selection, manager, CurrentTime );
    if (XGetSelectionOwner( dpy, a_selection ) != manager) { fprintf( stderr, "sg-xembed-tray: could not own %s\n", name ); return 1; }
    memset( &ev, 0, sizeof(ev) );
    ev.xclient.type = ClientMessage;
    ev.xclient.window = root;
    ev.xclient.message_type = a_manager;
    ev.xclient.format = 32;
    ev.xclient.data.l[0] = CurrentTime;
    ev.xclient.data.l[1] = (long)a_selection;
    ev.xclient.data.l[2] = (long)manager;
    XSendEvent( dpy, root, False, StructureNotifyMask, &ev );
    XFlush( dpy );
    say( "tray %s owned (composite %d, xtest %d)", name, have_composite, have_xtest );

    ch = g_io_channel_unix_new( ConnectionNumber( dpy ) );
    g_io_add_watch( ch, G_IO_IN | G_IO_HUP | G_IO_ERR, x_ready, NULL );
    g_timeout_add( 500, tick, NULL );
    x_ready( NULL, 0, NULL );
    g_main_loop_run( g_main_loop_new( NULL, FALSE ) );
    return 0;
}
