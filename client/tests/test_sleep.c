#include "IPDSleepTimer.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures;
#define CHECK(c) do { if (!(c)) { printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #c); failures++; } } while (0)

static void choices_cycle_and_wrap(void) {
    CHECK(ipd_sleep_next_choice(0) == 15);
    CHECK(ipd_sleep_next_choice(15) == 30);
    CHECK(ipd_sleep_next_choice(30) == 60);
    CHECK(ipd_sleep_next_choice(60) == 120);
    CHECK(ipd_sleep_next_choice(120) == 0);
    CHECK(ipd_sleep_next_choice(7) == 0); // an unknown saved value turns the timer off
}

static void off_never_warns(void) {
    int left = -1;
    CHECK(ipd_sleep_phase(0, 0, 1e6, &left) == IPD_SLEEP_OFF);
}

static void waits_until_the_time_is_up(void) {
    int left = 0;
    // 30 min from t=100: the warning comes at 100 + 1800
    CHECK(ipd_sleep_phase(30, 100, 100, &left) == IPD_SLEEP_WAITING);
    CHECK(left == 1800);
    CHECK(ipd_sleep_phase(30, 100, 1899.2, &left) == IPD_SLEEP_WAITING);
    CHECK(left == 1); // never 0 while waiting: a timer for 0 s would spin
}

static void counts_down_sixty_seconds(void) {
    int left = 0;
    CHECK(ipd_sleep_phase(30, 100, 1900, &left) == IPD_SLEEP_WARNING);
    CHECK(left == IPD_SLEEP_WARN_S);
    CHECK(ipd_sleep_phase(30, 100, 1900.5, &left) == IPD_SLEEP_WARNING);
    CHECK(left == 60); // rounded up: the alert never shows 0 before the end
    CHECK(ipd_sleep_phase(30, 100, 1959.1, &left) == IPD_SLEEP_WARNING);
    CHECK(left == 1);
}

static void then_ends(void) {
    int left = 7;
    CHECK(ipd_sleep_phase(30, 100, 1960, &left) == IPD_SLEEP_EXPIRED);
    CHECK(left == 0);
    CHECK(ipd_sleep_phase(15, 0, 1e6, &left) == IPD_SLEEP_EXPIRED);
}

static void formats_the_time_left(void) {
    char b[16];
    ipd_sleep_format(0, b, sizeof b);      CHECK(!strcmp(b, "0:00"));
    ipd_sleep_format(59, b, sizeof b);     CHECK(!strcmp(b, "0:59"));
    ipd_sleep_format(14 * 60 + 32, b, sizeof b); CHECK(!strcmp(b, "14:32"));
    ipd_sleep_format(3600, b, sizeof b);   CHECK(!strcmp(b, "1:00:00"));
    ipd_sleep_format(2 * 3600 + 61, b, sizeof b); CHECK(!strcmp(b, "2:01:01"));
    ipd_sleep_format(-5, b, sizeof b);     CHECK(!strcmp(b, "0:00"));
    char small[3];
    ipd_sleep_format(14 * 60, small, sizeof small); CHECK(strlen(small) == 2); // cut, never overrun
}

static void time_left_counts_to_the_disconnect(void) {
    // the corner shows when the session ends: the wait plus the 60 s alert, then the countdown
    CHECK(ipd_sleep_until_end(30, 100, 100) == 1860);
    CHECK(ipd_sleep_until_end(30, 100, 1900.5) == 60);
    CHECK(ipd_sleep_until_end(30, 100, 2000) == 0);
    CHECK(ipd_sleep_until_end(0, 100, 100) == -1); // off
}

int main(void) {
    formats_the_time_left();
    time_left_counts_to_the_disconnect();
    choices_cycle_and_wrap();
    off_never_warns();
    waits_until_the_time_is_up();
    counts_down_sixty_seconds();
    then_ends();
    if (failures) { printf("test_sleep: %d failed\n", failures); return 1; }
    printf("test_sleep: all passed\n");
    return 0;
}
