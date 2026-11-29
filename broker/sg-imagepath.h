/* sg-imagepath.h -- the file an elevation request names, for sg-elevate and
 * sg-brokerd (Stained Glass OS, i1099).
 *
 * An elevated program runs as the SYSTEM account on disk (ADR 0012), with the
 * person's own identity in Windows (wine-sg 7601). On Windows it is the same
 * user, so it reads what that user reads; here a file the person can read
 * may be closed to the SYSTEM account -- a file whose ACL mask is empty
 * (chmod 600, moved in from elsewhere, unpacked with its modes) or a folder
 * of a converted Debian home. An installer saved there and run as
 * administrator asked for consent and then did nothing at all.
 *
 * sg-elevate, which runs as the person, opens the program the request names
 * and sends the open file with the request. The broker reads the program by
 * its name if it can; if it cannot, it uses the person's open file only when
 * the kernel's own name for that file is the program the request names (and
 * the consent prompt shows), copies it into a folder of the SYSTEM account's
 * own and runs the copy. Nothing about the person's files changes: no
 * permission is widened, and only the one file the person consented to is
 * read, through their own open handle.
 *
 * Copyright (C) 2026 Stained Glass OS contributors
 * SPDX-License-Identifier: AGPL-3.0-or-later
 */
#ifndef SG_IMAGEPATH_H
#define SG_IMAGEPATH_H

#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

/* The prefix's Unix file for a Windows path "X:\dir\file.exe" (or with '/'),
 * each part looked up regardless of case, as Wine does. A folder this
 * account may not open ends the lookup: the rest is taken as written and
 * *denied is set. 0: not a drive path, or a part not there. */
static inline int sg_image_unix_path(const char *prefix, const char *win, char *out, size_t n, int *denied)
{
    char rest[4096], *part, *save = NULL;
    size_t len;

    *denied = 0;
    if (!strncmp(win, "\\\\?\\", 4)) win += 4;
    if (strlen(win) >= sizeof(rest)) return 0;
    if (!(((win[0] | 0x20) >= 'a' && (win[0] | 0x20) <= 'z') && win[1] == ':' && (win[2] == '\\' || win[2] == '/')))
        return 0;
    if ((size_t)snprintf(out, n, "%s/dosdevices/%c:", prefix, win[0] | 0x20) >= n) return 0;
    strcpy(rest, win + 2);
    for (part = strtok_r(rest, "\\/", &save); part; part = strtok_r(NULL, "\\/", &save)) {
        DIR *d;
        struct dirent *e;
        const char *found = NULL;

        if (!strcmp(part, ".") || !strcmp(part, "..")) return 0;
        len = strlen(out);
        if (!*denied) {
            if (!(d = opendir(out))) {
                if (errno != EACCES) return 0;
                *denied = 1;
            } else {
                /* the name as written first, as Wine looks it up */
                while ((e = readdir(d))) if (!strcmp(e->d_name, part)) { found = e->d_name; break; }
                if (!found) {
                    rewinddir(d);
                    while ((e = readdir(d))) if (!strcasecmp(e->d_name, part)) { found = e->d_name; break; }
                }
                if (found && (size_t)snprintf(out + len, n - len, "/%s", found) >= n - len) found = NULL;
                closedir(d);
                if (!found) return 0;
                continue;
            }
        }
        if ((size_t)snprintf(out + len, n - len, "/%s", part) >= n - len) return 0;
    }
    return 1;
}

/* PATH with every link this account can follow resolved (realpath of the
 * longest part it can reach) and the rest as written. 0 on failure. */
static inline int sg_image_canonical(const char *path, char *out, size_t n)
{
    char head[PATH_MAX], real[PATH_MAX], *slash;
    const char *tail;

    if (strlen(path) >= sizeof(head)) return 0;
    strcpy(head, path);
    for (;;) {
        if (realpath(head, real)) break;
        if (!(slash = strrchr(head, '/')) || slash == head) return 0;
        *slash = 0;
    }
    tail = path + strlen(head);
    if ((size_t)snprintf(out, n, "%s%s", strcmp(real, "/") ? real : "", tail) >= n) return 0;
    return 1;
}

#endif
