// Dialing with a timeout: a dead radio must not leave a connect hanging for tens of seconds
// (seen 2026-12-16 07:00: three automatic returns hung in connect() and all fired at once when
// the Wi-Fi came back, replacing each other's sessions).
#include "IPDDial.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static int failures;
#define CHECK(c, ...) do { if (!(c)) { printf("FAIL  %s:%d  ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); failures++; } } while (0)

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static int listener(uint16_t *port) {
    int s = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = {0};
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    bind(s, (struct sockaddr *)&a, sizeof a);
    listen(s, 4);
    socklen_t l = sizeof a;
    getsockname(s, (struct sockaddr *)&a, &l);
    *port = ntohs(a.sin_port);
    return s;
}

static void connects_to_a_listener(void) {
    uint16_t port;
    int ls = listener(&port);
    int err = 0;
    double t0 = now();
    int fd = ipd_dial("127.0.0.1", port, 2000, &err);
    CHECK(fd >= 0, "fd %d err %d", fd, err);
    CHECK(now() - t0 < 0.5, "took %.2f s", now() - t0);
    if (fd >= 0) {
        CHECK((fcntl(fd, F_GETFL) & O_NONBLOCK) == 0, "the socket is handed back blocking");
        close(fd);
    }
    close(ls);
    printf("ok    connects_to_a_listener\n");
}

static void a_closed_port_fails_at_once(void) {
    uint16_t port;
    int ls = listener(&port);
    close(ls); // nobody listens there now
    int err = 0;
    double t0 = now();
    int fd = ipd_dial("127.0.0.1", port, 2000, &err);
    CHECK(fd < 0, "fd %d", fd);
    CHECK(err == ECONNREFUSED, "err %d (%s)", err, strerror(err));
    CHECK(now() - t0 < 0.5, "took %.2f s", now() - t0);
    printf("ok    a_closed_port_fails_at_once\n");
}

static void a_silent_address_gives_up_after_the_timeout(void) {
    int err = 0;
    double t0 = now();
    const int timeout_ms = 300;
    int fd = ipd_dial("192.0.2.1", 47801, timeout_ms, &err); // TEST-NET-1: nothing answers
    double took = now() - t0;
    CHECK(fd < 0, "fd %d", fd);
    CHECK(err != 0, "an error is reported");
    if (fd >= 0 || !err) return;
    if (err != ETIMEDOUT) {
        printf("a_silent_address_gives_up_after_the_timeout skipped: no route (%s)\n", strerror(err));
        return;
    }
    double timeout = timeout_ms / 1000.0;
    if (took < 0.8 * timeout || took > timeout + 0.7) {
        CHECK(0, "took %.2f s, timeout %.2f s", took, timeout);
        return;
    }
    printf("ok    a_silent_address_gives_up_after_the_timeout (%.2f s, %s)\n", took, strerror(err));
}

static void an_unknown_name_fails(void) {
    int err = 0;
    int fd = ipd_dial("no-such-host.invalid", 47801, 300, &err);
    CHECK(fd < 0, "fd %d", fd);
    printf("ok    an_unknown_name_fails\n");
}

int main(void) {
    connects_to_a_listener();
    a_closed_port_fails_at_once();
    a_silent_address_gives_up_after_the_timeout();
    an_unknown_name_fails();
    if (failures) { printf("dial: %d failed\n", failures); return 1; }
    printf("dial: all passed\n");
    return 0;
}
