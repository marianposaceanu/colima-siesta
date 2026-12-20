// Research only. libproc.h labels these interfaces private. Never linked into Colima Siesta.
// Count visible Unix endpoints and missed descriptors without reading command lines.
#include <libproc.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

int main(void) {
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair)) return 1;
    pid_t pids[8192];
    struct proc_fdinfo *fds = calloc(65536, sizeof(*fds));
    if (!fds) return 1;
    for (int run = 0; run < 21; run++) {
        int unixCount = 0, unavailable = 0, missed = 0;
        uint64_t client = 0, server = 0;
        uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
        int n = proc_listallpids(pids, sizeof(pids));
        if (n <= 0 || n >= 8192) return 1;
        for (int i = 0; i < n; i++) {
            int bytes = proc_pidinfo(pids[i], PROC_PIDLISTFDS, 0, fds, 65536 * sizeof(*fds));
            if (bytes <= 0) { unavailable++; continue; }
            for (int j = 0; j < bytes / (int)sizeof(*fds); j++) {
                if (fds[j].proc_fdtype != PROX_FDTYPE_SOCKET) continue;
                struct socket_fdinfo info;
                int fd = fds[j].proc_fd;
                if (proc_pidfdinfo(pids[i], fd, PROC_PIDFDSOCKETINFO, &info, sizeof(info)) != sizeof(info)) {
                    missed++;
                    continue;
                }
                if (info.psi.soi_family != AF_UNIX) continue;
                unixCount++;
                if (pids[i] == getpid()) {
                    if (fd == pair[0]) client = info.psi.soi_proto.pri_un.unsi_conn_so;
                    if (fd == pair[1]) server = info.psi.soi_so;
                }
            }
        }
        double ms = (clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start) / 1e6;
        if (run) printf("%.3f %d %d %d %d %d\n", ms, n, unavailable, missed, unixCount, client && client == server);
    }
    free(fds);
    return 0;
}
