// macOS per-process deltas only. No display traffic, privileged access, or polling agent.
#include <libproc.h>
#include <sys/resource.h>
#include <mach/mach_time.h>
#include <unistd.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static void readUsage(int pid, struct rusage_info_v6 *sample) {
    if (proc_pid_rusage(pid, RUSAGE_INFO_V6, (rusage_info_t *)sample) != 0) {
        perror("proc_pid_rusage");
        exit(1);
    }
}
int main(int argc, char **argv) {
    if (argc != 4) {
        fprintf(stderr, "usage: power-sample PID SECONDS_PER_WINDOW WINDOWS\n");
        return 2;
    }
    int pid = atoi(argv[1]), seconds = atoi(argv[2]), windows = atoi(argv[3]);
    char name[256] = {0};
    if (seconds < 1 || windows < 1 || proc_name(pid, name, sizeof name) <= 0 || strcmp(name,"DisplaySwitch")) return 2;
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    const double ns = (double)tb.numer/tb.denom;
    struct rusage_info_v6 prev, next;
    readUsage(pid, &prev);
    uint64_t start = mach_absolute_time();
    printf("unix_time,seconds,cpu_ms,interrupt_wakeups,idle_wakeups,energy_nj,cycles,instructions,logical_writes,footprint_bytes\n");
    fflush(stdout);
    for (int i=0; i<windows; i++) {
        unsigned left = seconds;
        while (left) left = sleep(left);
        readUsage(pid, &next);
        uint64_t end = mach_absolute_time();
        if (next.ri_proc_start_abstime != prev.ri_proc_start_abstime) return 1;
#define DELTA(field) (next.ri_##field - prev.ri_##field)
        printf("%lld,%.4f,%.4f,%"PRIu64",%"PRIu64",%"PRIu64",%"PRIu64",%"PRIu64",%"PRIu64",%"PRIu64"\n",
            (long long)time(NULL), (end-start)*ns/1e9, (DELTA(user_time)+DELTA(system_time))*ns/1e6,
            DELTA(interrupt_wkups), DELTA(pkg_idle_wkups), DELTA(energy_nj), DELTA(cycles),
            DELTA(instructions), DELTA(logical_writes), next.ri_phys_footprint);
        fflush(stdout);
        prev = next;
        start = end;
    }
    return 0;
}
