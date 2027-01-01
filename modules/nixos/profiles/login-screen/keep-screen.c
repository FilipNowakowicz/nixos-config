// keep-screen COMMAND...: runs the login screen's compositor and ends it without
// a black frame.
//
// The kernel takes a picture off the screen as soon as the program that drew it
// has closed the graphics device. So on SIGUSR1, whose value is the compositor's
// pid, this takes a copy of its open devices, kills it, and leaves a process
// behind that keeps the copies until the desktop has drawn its first frame.
// Only an ancestor may copy them (kernel.yama.ptrace_scope), hence the wrapper.
#define _GNU_SOURCE
#include <dirent.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

static int copy_devices(pid_t pid) {
    char dir[64], path[4096];
    int copied = 0;
    int pidfd = syscall(SYS_pidfd_open, pid, 0);
    snprintf(dir, sizeof dir, "/proc/%d/fd", pid);
    DIR *fds = pidfd < 0 ? NULL : opendir(dir);
    for (struct dirent *e; fds && (e = readdir(fds));) {
        ssize_t n = readlinkat(dirfd(fds), e->d_name, path, sizeof path - 1);
        if (n < 0)
            continue;
        path[n] = 0;
        if (!strncmp(path, "/dev/dri/card", 13) && syscall(SYS_pidfd_getfd, pidfd, atoi(e->d_name), 0) >= 0)
            copied++;
    }
    if (fds)
        closedir(fds);
    if (pidfd >= 0)
        close(pidfd);
    return copied;
}

int main(int argc, char **argv) {
    sigset_t set;
    char self[16];
    if (argc < 2)
        return 2;
    snprintf(self, sizeof self, "%d", getpid());
    setenv("KEEP_SCREEN_PID", self, 1);
    sigemptyset(&set);
    sigaddset(&set, SIGUSR1);
    sigaddset(&set, SIGCHLD);
    sigprocmask(SIG_BLOCK, &set, NULL);

    pid_t child = fork();
    if (child == 0) {
        sigprocmask(SIG_UNBLOCK, &set, NULL);
        execvp(argv[1], argv + 1);
        _exit(127);
    }
    for (;;) {
        siginfo_t info;
        int status;
        if (child < 0 || sigwaitinfo(&set, &info) < 0)
            return 1;
        if (info.si_signo == SIGCHLD) {
            if (waitpid(child, &status, WNOHANG) == child)
                return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
            continue;
        }
        pid_t compositor = info.si_value.sival_int;
        if (info.si_code != SI_QUEUE || compositor <= 1)
            continue;
        fprintf(stderr, "keeping the screen: %d devices\n", copy_devices(compositor));
        if (fork() == 0) {
            setsid();
            close(0);
            close(1);
            close(2);
            sleep(5);
            _exit(0);
        }
        // The launcher first, or it would start the compositor again.
        kill(child, SIGKILL);
        kill(compositor, SIGKILL);
        return 0;
    }
}
