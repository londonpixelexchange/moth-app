// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Licensed under GNU GPL version 3 or later. See LICENSE.

#ifndef MOTH_SESSION_H
#define MOTH_SESSION_H
#include <stdint.h>
// Framed, local-only PTY transport. No shell command strings cross this boundary.
int moth_session_broker(const char *socket_path, int rows, int cols, uint16_t width, uint16_t height, const char *shell, char *const argv[]);
int moth_session_connect(const char *socket_path);
int moth_session_end(const char *socket_path);
int moth_session_send(int fd, uint8_t type, const void *bytes, uint32_t count);
// Returns a written wire-prefix length, zero for queued fallback, or -1 on
// error. Only attempts sockets already configured with O_NONBLOCK.
int moth_session_try_send(int fd, uint8_t type, const void *bytes, uint32_t count);
// Read one wire header, accepting at most one close-on-exec descriptor.
int moth_session_receive_header(int fd, uint8_t header[5], int *passed_fd, int wait_for_bytes);
int moth_session_send_input_handoff(int fd, int master, uint64_t wire_nonce);
// wire_offset includes the five-byte header; complete only the unsent suffix.
int moth_session_send_from(int fd, uint8_t type, const void *bytes, uint32_t count, uint32_t wire_offset);
// One-request JSON control transport, authenticated to the current uid.
int moth_control_listen(const char *socket_path);
int moth_control_accept(int listener);
int moth_control_connect(const char *socket_path);
int moth_control_receive(int fd, void **bytes, uint32_t *count);
#endif
