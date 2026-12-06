#include <errno.h>
#include <inttypes.h>
#include <libproc.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>

int main(int argc, char **argv) {
    if (argc != 2) return 64;
    char *end = NULL;
    errno = 0;
    long pid = strtol(argv[1], &end, 10);
    if (errno || *end || pid < 1 || pid > INT_MAX) return 64;
    struct rusage_info_v4 info = {0};
    if (proc_pid_rusage((int)pid, RUSAGE_INFO_V4, (rusage_info_t *)&info)) {
        perror("proc_pid_rusage");
        return 1;
    }
    printf("%" PRIu64 ",%" PRIu64 ",%" PRIu64 "\n", info.ri_phys_footprint,
           info.ri_lifetime_max_phys_footprint, info.ri_resident_size);
    return 0;
}
