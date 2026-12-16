#include "IPDSleepTimer.h"
#include <math.h>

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
