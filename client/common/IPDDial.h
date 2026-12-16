// Outgoing TCP connection with a time limit (the plain connect() waits for the system's SYN retries).
#pragma once
#include <stdint.h>

// Resolves host and connects to the first address that answers within timeoutMs (per address).
// Returns a blocking socket, or -1 with *err set (ETIMEDOUT, ECONNREFUSED, ...).
int ipd_dial(const char *host, uint16_t port, int timeoutMs, int *err);
