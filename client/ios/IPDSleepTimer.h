// The disconnect timer (menu): after the chosen time the iPad asks for IPD_SLEEP_WARN_S seconds whether
// to go on, then ends the session so it can lock instead of draining its battery unattended.
#pragma once

#define IPD_SLEEP_WARN_S 60

typedef enum { IPD_SLEEP_OFF, IPD_SLEEP_WAITING, IPD_SLEEP_WARNING, IPD_SLEEP_EXPIRED } IPDSleepPhase;

// The next choice in the menu, in minutes: off (0) → 15 → 30 → 60 → 120 → off.
int ipd_sleep_next_choice(int minutes);

// Where the timer stands `now` (seconds) for a period started at `from`. secondsLeft: until the warning
// while waiting (at least 1), until the end while warning (rounded up, 60..1), 0 otherwise.
IPDSleepPhase ipd_sleep_phase(int minutes, double from, double now, int *secondsLeft);
