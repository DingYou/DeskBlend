#include "AudioBridge.h"
#include <crt_externs.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

struct DBPublisher {
    pid_t pid;
    int socket;
    int state;
    uint64_t updated;
};

static uint64_t uptime(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

DBPublisherRef DBAudioPublisherStart(void) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(getpid(), path, sizeof(path)) <= 0) return NULL;
    DBPublisherRef publisher = calloc(1, sizeof(*publisher));
    if (!publisher) return NULL;
    int sockets[2];
    if (socketpair(AF_UNIX, SOCK_DGRAM, 0, sockets)) { free(publisher); return NULL; }
    char *argv[] = {path, "--audio-microphone", NULL};
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attrs;
    posix_spawn_file_actions_init(&actions);
    posix_spawnattr_init(&attrs);
    int error = posix_spawnattr_setflags(&attrs, POSIX_SPAWN_CLOEXEC_DEFAULT) ||
        posix_spawn_file_actions_adddup2(&actions, sockets[1], STDIN_FILENO) ||
        posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) ||
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) ||
        posix_spawn(&publisher->pid, path, &actions, &attrs, argv, *_NSGetEnviron());
    posix_spawnattr_destroy(&attrs);
    posix_spawn_file_actions_destroy(&actions);
    close(sockets[1]);
    if (error) { close(sockets[0]); free(publisher); return NULL; }
    int one = 1;
    setsockopt(sockets[0], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    fcntl(sockets[0], F_SETFD, FD_CLOEXEC);
    publisher->socket = sockets[0];
    publisher->updated = uptime();
    return publisher;
}

int32_t DBAudioPublisherPID(DBPublisherRef publisher) {
    return publisher->pid;
}

int32_t DBAudioPublisherStatus(DBPublisherRef p) {
    uint8_t state = 0;
    while (recv(p->socket, &state, 1, MSG_DONTWAIT) == 1) {
        if (state != 1 && state != 2) return -1;
        p->state = state;
        p->updated = uptime();
    }
    if (p->pid <= 0) return -1;
    int status;
    pid_t result = waitpid(p->pid, &status, WNOHANG);
    if (result == p->pid || (result < 0 && errno == ECHILD)) { p->pid = 0; return -1; }
    if (uptime() - p->updated > (p->state ? 2000000000ull : 15000000000ull)) return -1;
    return p->state;
}

bool DBAudioPublisherFeed(DBPublisherRef p, const int16_t *frame) {
    uint8_t mute = 1;
    const void *data = frame ? (const void *)frame : &mute;
    ssize_t length = frame ? 480 * sizeof(int16_t) : 1;
    return send(p->socket, data, length, MSG_DONTWAIT) == length;
}

void DBAudioPublisherClose(DBPublisherRef p) {
    uint8_t stop = 0;
    send(p->socket, &stop, 1, MSG_DONTWAIT);
    close(p->socket);
    // Closing a datagram socket is not an EOF. Reap only this child, with a
    // bound in case a HAL call or a system prompt is stuck.
    int status;
    for (int i = 0; p->pid > 0; i++) {
        pid_t result = waitpid(p->pid, &status, WNOHANG);
        if (result == p->pid || (result < 0 && errno == ECHILD)) break;
        if (i == 75) kill(p->pid, SIGTERM);
        if (i == 100) {
            kill(p->pid, SIGKILL);
            while (waitpid(p->pid, &status, 0) < 0 && errno == EINTR) {}
            break;
        }
        usleep(10000);
    }
    free(p);
}
