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

/* The argument of a request that names a document the program opens, as
 * Windows elevation commonly gets them (i1099 b): the package of msiexec
 * (/i /a /x /f... /p /update /package, then the file), the .reg file regedit
 * imports (not an export: /e /a write), the script cmd runs (/c or /k, then
 * a .bat or .cmd) and the one powershell or pwsh runs (-File). ARGV[0] is the
 * program (a Windows path or name), ARGC counted from it. Its index, or 0.
 * Only a drive path counts; sg-elevate and the broker each work it out. */
static inline int sg_doc_arg(char *const *argv, int argc)
{
    const char *prog = argv[0], *s, *a;
    char base[16];
    size_t n;
    int i;

    for (s = prog; *s; s++) if (*s == '\\' || *s == '/') prog = s + 1;
    n = strlen(prog);
    if (n > 4 && !strcasecmp(prog + n - 4, ".exe")) n -= 4;
    if (!n || n >= sizeof(base)) return 0;
    memcpy(base, prog, n); base[n] = 0;
#define SG_DOC_DRIVE(x) ((((x)[0] | 0x20) >= 'a' && ((x)[0] | 0x20) <= 'z') && (x)[1] == ':' && ((x)[2] == '\\' || (x)[2] == '/'))
    for (i = 1; i < argc; i++) {
        a = argv[i];
        if (!strcasecmp(base, "msiexec")) {
            if ((a[0] == '/' || a[0] == '-') && (!strcasecmp(a + 1, "i") || !strcasecmp(a + 1, "a") ||
                 !strcasecmp(a + 1, "x") || !strcasecmp(a + 1, "uninstall") || !strcasecmp(a + 1, "p") ||
                 !strcasecmp(a + 1, "update") || !strcasecmp(a + 1, "package") || (a[1] | 0x20) == 'f'))
                return i + 1 < argc && SG_DOC_DRIVE(argv[i + 1]) ? i + 1 : 0;
        } else if (!strcasecmp(base, "regedit")) {
            if ((a[0] == '/' || a[0] == '-') && ((a[1] | 0x20) == 'e' || (a[1] | 0x20) == 'a')) return 0;
            if (a[0] != '/' && a[0] != '-') {
                n = strlen(a);
                return SG_DOC_DRIVE(a) && n > 4 && !strcasecmp(a + n - 4, ".reg") ? i : 0;
            }
        } else if (!strcasecmp(base, "cmd")) {
            if ((a[0] == '/' || a[0] == '-') && ((a[1] | 0x20) == 'c' || (a[1] | 0x20) == 'k') && !a[2]) {
                if (i + 1 >= argc) return 0;
                a = argv[i + 1]; n = strlen(a);
                return SG_DOC_DRIVE(a) && n > 4 && (!strcasecmp(a + n - 4, ".bat") || !strcasecmp(a + n - 4, ".cmd"))
                       ? i + 1 : 0;
            }
        } else if (!strcasecmp(base, "powershell") || !strcasecmp(base, "pwsh")) {
            if ((a[0] == '-' || a[0] == '/') && (!strcasecmp(a + 1, "file") || !strcasecmp(a + 1, "f")))
                return i + 1 < argc && SG_DOC_DRIVE(argv[i + 1]) ? i + 1 : 0;
        } else return 0;
    }
#undef SG_DOC_DRIVE
    return 0;
}

#endif
