/* signout-probe.exe: sign out, as Start's Sign out does (ExitWindowsEx EWX_LOGOFF) --
 * test/signout-procs-gate.sh. Build: x86_64-w64-mingw32-gcc -o signout-probe.exe signout-probe.c */
#include <windows.h>
#include <stdio.h>

int main(void)
{
    if (!ExitWindowsEx(EWX_LOGOFF, 0))
    {
        printf("ExitWindowsEx failed: %lu\n", GetLastError());
        return 1;
    }
    printf("signing out\n");
    return 0;
}
