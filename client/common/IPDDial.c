#include "IPDDial.h"
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

// One address: a non-blocking connect, then poll() for at most timeoutMs.
static int dialOne(const struct addrinfo *ai, int timeoutMs, int *err) {
    int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
    if (fd < 0) { *err = errno; return -1; }
    int flags = fcntl(fd, F_GETFL);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    if (connect(fd, ai->ai_addr, ai->ai_addrlen) != 0) {
        if (errno != EINPROGRESS) { *err = errno; close(fd); return -1; }
        struct pollfd p = {fd, POLLOUT, 0};
        int r;
        do { r = poll(&p, 1, timeoutMs); } while (r < 0 && errno == EINTR);
        if (r == 0) { *err = ETIMEDOUT; close(fd); return -1; }
        int soErr = 0;
        socklen_t l = sizeof soErr;
        if (r < 0) soErr = errno;
        else if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &l) != 0) soErr = errno;
        if (soErr) { *err = soErr; close(fd); return -1; }
    }
    fcntl(fd, F_SETFL, flags); // blocking again: the session reads and writes with plain calls
    return fd;
}

int ipd_dial(const char *host, uint16_t port, int timeoutMs, int *err) {
    int e = 0;
    struct addrinfo hints = {0}, *res = NULL;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_family = AF_UNSPEC;
    char portStr[8];
    snprintf(portStr, sizeof portStr, "%u", port);
    int fd = -1;
    if (getaddrinfo(host, portStr, &hints, &res) != 0) {
        e = EHOSTUNREACH;
    } else {
        for (struct addrinfo *ai = res; ai && fd < 0; ai = ai->ai_next) fd = dialOne(ai, timeoutMs, &e);
        freeaddrinfo(res);
    }
    if (err) *err = fd < 0 ? e : 0;
    return fd;
}
