#include "IPDSleepTimer.h"
#include <math.h>
#include <stdio.h>

int ipd_sleep_next_choice(int minutes) {
    static const int choices[] = {0, 15, 30, 60, 120};
    const int n = sizeof choices / sizeof choices[0];
    for (int i = 0; i < n; i++)
        if (choices[i] == minutes) return choices[(i + 1) % n];
    return 0;
}

IPDSleepPhase ipd_sleep_phase(int minutes, double from, double now, int *secondsLeft) {
    *secondsLeft = 0;
    if (minutes <= 0) return IPD_SLEEP_OFF;
    double warnAt = from + minutes * 60.0, endAt = warnAt + IPD_SLEEP_WARN_S;
    if (now < warnAt) {
        int s = (int)ceil(warnAt - now);
        *secondsLeft = s < 1 ? 1 : s;
        return IPD_SLEEP_WAITING;
    }
    if (now < endAt) {
        *secondsLeft = (int)ceil(endAt - now);
        return IPD_SLEEP_WARNING;
    }
    return IPD_SLEEP_EXPIRED;
}

int ipd_sleep_until_end(int minutes, double from, double now) {
    if (minutes <= 0) return -1;
    double left = from + minutes * 60.0 + IPD_SLEEP_WARN_S - now;
    return left > 0 ? (int)ceil(left) : 0;
}

void ipd_sleep_format(int seconds, char *out, size_t n) {
    if (seconds < 0) seconds = 0;
    int h = seconds / 3600, m = seconds / 60 % 60, s = seconds % 60;
    if (h) snprintf(out, n, "%d:%02d:%02d", h, m, s);
    else snprintf(out, n, "%d:%02d", m, s);
}
