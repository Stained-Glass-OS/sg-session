/* The Wine display set of a separate Remote Desktop session (ledger i1883; win32u 8920).
 *
 * Wine records the displays once for the machine, and every program reads what was written last: the programs of the
 * person at the computer were told the size of somebody else's Remote Desktop session. Such a session -- a compositor
 * and an X server of its own beside the console's -- therefore has a record of its own, by name: "r" and the person's
 * uid number in base 36, at most eight letters and digits for any 32-bit uid, and no two alike. The name is always made
 * from the uid here and in lib/sg-common.sh (sg_display_set_name), never taken from anybody: what says otherwise is
 * not used.
 *
 * SPDX-License-Identifier: AGPL-3.0-or-later */
#ifndef SG_DISPLAY_SET_H
#define SG_DISPLAY_SET_H

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>

#define SG_DISPLAY_SET_LEN 9

static inline void sg_display_set_name(uid_t uid, char name[SG_DISPLAY_SET_LEN])
{
    char digits[8];
    unsigned long n = (unsigned long)uid & 0xffffffffUL;
    int i = 0, k = 0;

    do { digits[i++] = "0123456789abcdefghijklmnopqrstuvwxyz"[n % 36]; n /= 36; } while (n);
    name[k++] = 'r';
    while (i) name[k++] = digits[--i];
    name[k] = 0;
}

/* The program about to be run belongs to such a session, or to none: whatever the environment said. Every program of
 * the session names the same X server for the record (SG_DISPLAY_SERVER, 8923), else each took it for another's. */
static inline void sg_display_set_env(uid_t uid, int separate)
{
    char name[SG_DISPLAY_SET_LEN];

    unsetenv("SG_DISPLAY_SET");
    unsetenv("SG_DISPLAY_SERVER");
    if (!separate) return;
    sg_display_set_name(uid, name);
    setenv("SG_DISPLAY_SET", name, 1);
    setenv("SG_DISPLAY_SERVER", name, 1);
}

/* Whether CONTROL, the compositor's socket the broker found for uid (find_surface), is that of their separate session:
 * its seat is their own, <seats>/rdp-<uid>/<uid> (sg-rdp-authd). */
static inline int sg_control_is_separate(const char *control, uid_t uid)
{
    char tail[64];
    size_t len = strlen(control), n;

    snprintf(tail, sizeof(tail), "/rdp-%u/%u/control.sock", (unsigned)uid, (unsigned)uid);
    n = strlen(tail);
    return len > n && !strcmp(control + len - n, tail);
}

#endif
