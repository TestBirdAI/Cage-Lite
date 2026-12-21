// Obtain a real kernel audit token for an installed executable without
// running any of its startup code. Only children created here are touched.
#include <mach/mach.h>
#include <spawn.h>
#include <signal.h>
#include <sys/wait.h>
#include <stdio.h>
#include <errno.h>
#include <unistd.h>
#include <poll.h>

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    posix_spawnattr_t attr;
    if (posix_spawnattr_init(&attr)) return 2;
    if (posix_spawnattr_setflags(&attr, POSIX_SPAWN_START_SUSPENDED)) return 2;
    char *args[] = {argv[1], NULL};
    char *env[] = {NULL};
    pid_t child = 0;
    int rc = posix_spawn(&child, argv[1], NULL, &attr, args, env);
    posix_spawnattr_destroy(&attr);
    if (rc || child <= 0) return 3;
    mach_port_t name = MACH_PORT_NULL;
    audit_token_t token = {0};
    mach_msg_type_number_t length = TASK_AUDIT_TOKEN_COUNT;
    kern_return_t k = task_name_for_pid(mach_task_self(), child, &name);
    if (k == KERN_SUCCESS) {
        k = task_info(name, TASK_AUDIT_TOKEN, (task_info_t)&token, &length);
        mach_port_deallocate(mach_task_self(), name);
    }
    int result = 4;
    if (k == KERN_SUCCESS && length == TASK_AUDIT_TOKEN_COUNT &&
        fwrite(&token, sizeof(token), 1, stdout) == 1 && fflush(stdout) == 0) {
        // The parent verifies the token while the signed child is alive.
        char done;
        struct pollfd f = {.fd=0,.events=POLLIN};
        if (poll(&f, 1, 10000)>0 && read(0, &done, 1) == 1) result = 0;
    }
    kill(child, SIGKILL);
    while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
    return result;
}
