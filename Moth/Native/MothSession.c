// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Licensed under GNU GPL version 3 or later. See LICENSE.

#include "MothSession.h"
#include <sys/socket.h>
#include <sys/select.h>
#include <sys/un.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/file.h>
#include <sys/wait.h>
#include <util.h>
#include <termios.h>
#include <poll.h>
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <arpa/inet.h>
#include <libkern/OSByteOrder.h>
#include <compression.h>
#include <sys/mman.h>

// The helper owns the shell and PTY output. A GUI disconnect never signals the shell.
// One authenticated local client at a time. All sockets and PTYs are close-on-exec.
// The bounded journal stores complete output and resize packets, in order.
#define JOURNAL_LIMIT (64u * 1024u * 1024u)
#define PACKET_LIMIT (1024u * 1024u)
#define OUTPUT_LIMIT (256u * 1024u)
#define JOURNAL_HOT (1024u * 1024u)
// Charge the original size, including the same two-word header, even after
// compression. Reconnect sees exactly the same history and truncation point.
typedef struct Packet {
    struct Packet *next;
    uint32_t size;
    uint32_t encoded_size:31; // Zero for plain packets.
    uint32_t mapped:1;
    unsigned char bytes[];
} Packet;
typedef struct {
    Packet *head, *tail, *scanned;
    size_t size, unscanned;
    int truncated;
} Journal;
static void packet_header(unsigned char *bytes, uint8_t type, uint32_t size) {
    bytes[0] = type;
    uint32_t network_size = htonl(size);
    memcpy(bytes + 1, &network_size, sizeof(network_size));
}
// Return large payloads to the kernel as soon as they become cold. The
// general allocator can keep freed blocks resident for the life of the tab.
static Packet *journal_alloc(size_t size) {
    if (size >= 16384) {
        Packet *p = mmap(NULL, sizeof(*p) + size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (p != MAP_FAILED) {
            p->mapped = 1;
            return p;
        }
    }
    Packet *p = malloc(sizeof(*p) + size);
    if (p) p->mapped = 0;
    return p;
}
static void journal_free(Packet *p) {
    if (p->mapped) munmap(p, sizeof(*p) + p->size);
    else free(p);
}
static Packet *journal_pop(Journal *j) {
    Packet *p = j->head;
    size_t cost = sizeof(*p) + p->size;
    j->head = p->next;
    j->size -= cost;
    if (!j->scanned) j->unscanned -= cost;
    else if (j->scanned == p) j->scanned = NULL;
    j->truncated = 1;
    return p;
}
static Packet *journal_packet(Journal *j, const unsigned char *bytes, size_t size) {
    // Reuse an exact-size packet only when appending would evict it anyway.
    // A sustained stream can cycle through the journal without allocating.
    Packet *p = j->head;
    if (p && !p->encoded_size && p != j->tail && p->size == size && j->size + sizeof(*p) + size > JOURNAL_LIMIT) {
        p = journal_pop(j);
    } else {
        p = journal_alloc(size);
    }
    if (!p) return NULL;
    p->next = NULL;
    p->size = (uint32_t)size;
    p->encoded_size = 0;
    memcpy(p->bytes, bytes, size);
    return p;
}
static Packet *packet(uint8_t type, const void *data, uint32_t size) {
    Packet *p = malloc(sizeof(*p) + size + 5);
    if (!p) return NULL;
    p->next = NULL;
    p->mapped = 0;
    p->size = size + 5;
    p->encoded_size = 0;
    packet_header(p->bytes, type, size);
    if (size) memcpy(p->bytes + 5, data, size);
    return p;
}
static void journal_add(Journal *j, Packet *p) {
    if (!p) { j->truncated=1; return; }
    if (j->tail) j->tail->next = p; else j->head = p;
    j->tail = p; j->size += sizeof(*p)+p->size;
    j->unscanned += sizeof(*p) + p->size;
    while (j->size > JOURNAL_LIMIT && j->head != j->tail) journal_free(journal_pop(j));
}
// On Darwin a zero-timeout poll can arm a timer for every packet. Use
// select for the common read-only check. The main poll still handles all
// events, including hangups, pending writes and large descriptors.
static int journal_idle(struct pollfd *fds, nfds_t count) {
    fd_set readers;
    FD_ZERO(&readers);
    int highest = -1;
    for (nfds_t i = 0; i < count; i++) {
        int fd = fds[i].fd;
        if (fd < 0) continue;
        if (fd >= FD_SETSIZE || fds[i].events != POLLIN) return poll(fds, count, 0) == 0;
        FD_SET(fd, &readers);
        if (fd > highest) highest = fd;
    }
    struct timeval now = {0,0};
    return select(highest+1, &readers, NULL, NULL, &now) == 0;
}
// Only run after a quiet interval. Check for pending I/O between large
// packets or batches of small ones. Leave the newest MiB in its live form.
static int journal_compact_step(Journal *j, unsigned char *frame) {
    for (int i = 0; i < 64; i++) {
        Packet **link = j->scanned ? &j->scanned->next : &j->head;
        Packet *p = *link;
        if (!p || j->unscanned < JOURNAL_HOT + sizeof(*p) + p->size) return 0;
        j->unscanned -= sizeof(*p) + p->size;
        j->scanned = p;
        if (p->size < 1024 || p->size > 13 + OUTPUT_LIMIT) continue;
        // Sample the prefix to avoid a full pass over high-entropy data.
        if (p->size >= 16384 && !compression_encode_buffer(frame, 1536, p->bytes, 2048,
                                                           NULL, COMPRESSION_LZ4_RAW)) break;
        size_t n = compression_encode_buffer(frame, p->size * 3 / 4, p->bytes, p->size,
                                             NULL, COMPRESSION_LZ4_RAW);
        if (n) {
            Packet *smaller = malloc(sizeof(*smaller) + n);
            if (smaller) {
                smaller->mapped = 0;
                smaller->next = p->next;
                smaller->size = p->size;
                smaller->encoded_size = (uint32_t)n;
                memcpy(smaller->bytes, frame, n);
                *link = j->scanned = smaller;
                journal_free(p);
            }
        }
        break;
    }
    return 1;
}
// Terminal queries can stop their producer until the frontend replies.
// A query-shaped suffix is therefore a useful packet boundary. False matches
// only end gathering: every byte still reaches the parser and recovery journal.
static int query_suffix(const unsigned char *bytes,size_t count) {
    if (count>=2 && bytes[count-2]==0x1b && bytes[count-1]=='Z') return 1;
    if (count>=2 && bytes[count-1]==7 && bytes[count-2]=='?') return 1;
    if (count>=3 && bytes[count-3]=='?' && bytes[count-2]==0x1b && bytes[count-1]=='\\') return 1;
    if (count<3) return 0;
    unsigned char final=bytes[count-1];
    if (final!='n' && final!='c' && final!='t' && final!='p') return 0;
    size_t start=count>64 ? count-64:0;
    for(size_t index=count-1;index>start;) {
        unsigned char byte=bytes[--index];
        if (byte==0x9b || (byte=='[' && index>0 && bytes[index-1]==0x1b)) return 1;
        if (!((byte>='0' && byte<='9') || byte==';' || byte==':' || byte=='?' || byte=='>' || byte=='<' || byte=='$' || byte==' ' || byte=='!')) break;
    }
    return 0;
}
// Input handoffs are ordered barriers: the broker sends a PTY duplicate only
// after all preceding framed input has reached the master. Output continues
// through the broker and its recovery journal.
static int write_all(int fd,const void *data,size_t count);
int moth_session_send_input_handoff(int client,int master,uint64_t nonce) {
    unsigned char bytes[13]={'F',0,0,0,8};memcpy(bytes+5,&nonce,8);
    struct iovec data={.iov_base=bytes,.iov_len=sizeof(bytes)};
    union {struct cmsghdr alignment;unsigned char bytes[CMSG_SPACE(sizeof(int))];} control;
    memset(&control,0,sizeof(control));
    struct msghdr message={0};message.msg_iov=&data;message.msg_iovlen=1;
    message.msg_control=control.bytes;message.msg_controllen=sizeof(control.bytes);
    struct cmsghdr *header=CMSG_FIRSTHDR(&message);
    header->cmsg_level=SOL_SOCKET;header->cmsg_type=SCM_RIGHTS;header->cmsg_len=CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(header),&master,sizeof(master));
    ssize_t sent;do {sent=sendmsg(client,&message,0);} while(sent<0 && errno==EINTR);
    if(sent<=0)return -1;
    return (size_t)sent==sizeof(bytes) ? 0:write_all(client,bytes+sent,sizeof(bytes)-(size_t)sent);
}

int moth_session_receive_header(int fd,uint8_t header[5],int *passed_fd,int wait_for_bytes) {
    *passed_fd=-1;size_t offset=0;
    while(offset<5) {
        struct iovec data={.iov_base=header+offset,.iov_len=5-offset};
        union {struct cmsghdr alignment;unsigned char bytes[CMSG_SPACE(8*sizeof(int))];} control;
        memset(&control,0,sizeof(control));
        struct msghdr message={0};message.msg_iov=&data;message.msg_iovlen=1;
        message.msg_control=control.bytes;message.msg_controllen=sizeof(control.bytes);
        ssize_t count=recvmsg(fd,&message,0);int invalid=0;
        if(count>0) {
            for(struct cmsghdr *item=CMSG_FIRSTHDR(&message);item;item=CMSG_NXTHDR(&message,item)) {
                if(item->cmsg_level!=SOL_SOCKET || item->cmsg_type!=SCM_RIGHTS)continue;
                size_t length=item->cmsg_len>=CMSG_LEN(0) ? item->cmsg_len-CMSG_LEN(0):0;
                for(size_t index=0;index+sizeof(int)<=length;index+=sizeof(int)) {
                    int received;memcpy(&received,(unsigned char *)CMSG_DATA(item)+index,sizeof(received));
                    if(*passed_fd>=0 || invalid) {close(received);invalid=1;continue;}
                    if(fcntl(received,F_SETFD,FD_CLOEXEC)<0) {close(received);invalid=1;continue;}
                    *passed_fd=received;
                }
            }
            if(message.msg_flags&MSG_CTRUNC)invalid=1;
            if(invalid) {errno=EPROTO;break;}
            offset+=(size_t)count;continue;
        }
        if(count<0 && errno==EINTR)continue;
        if(count<0 && (errno==EAGAIN || errno==EWOULDBLOCK) && wait_for_bytes) {
            struct pollfd event={fd,POLLIN,0};int ready;
            do {ready=poll(&event,1,-1);} while(ready<0 && errno==EINTR);
            if(ready>0)continue;
        }
        break;
    }
    if(offset==5)return 0;
    if(*passed_fd>=0) {close(*passed_fd);*passed_fd=-1;}
    return -1;
}
static void private_socket(int fd) {
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    int one = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    // A maximum output frame includes thirteen bytes of sequence/framing.
    // Fit whole frames and overlap delivery; protocol limits and the GUI's
    // delivery slots still provide backpressure.
    int capacity = 512 * 1024;
    setsockopt(fd,SOL_SOCKET,SO_SNDBUF,&capacity,sizeof(capacity));
    setsockopt(fd,SOL_SOCKET,SO_RCVBUF,&capacity,sizeof(capacity));
    struct timeval timeout = {2,0}; setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&timeout,sizeof(timeout));
}
static int address(struct sockaddr_un *addr, const char *path) {
    if (strlen(path) >= sizeof(addr->sun_path)) { errno = ENAMETOOLONG; return -1; }
    memset(addr,0,sizeof(*addr)); addr->sun_family = AF_UNIX; strlcpy(addr->sun_path,path,sizeof(addr->sun_path)); return 0;
}
static int connect_raw(const char *path) {
    struct sockaddr_un addr; if (address(&addr,path)) return -1;
    int fd = socket(AF_UNIX,SOCK_STREAM,0); if (fd < 0) return -1;
    private_socket(fd);
    if (connect(fd,(struct sockaddr *)&addr,sizeof(addr))) { close(fd); return -1; }
    uid_t uid; gid_t gid;
    if (getpeereid(fd,&uid,&gid) || uid != getuid()) { close(fd); errno = EACCES; return -1; }
    return fd;
}
int moth_session_connect(const char *path) {
    int fd=connect_raw(path); if (fd<0) return -1;
    if (moth_session_send(fd,'B',NULL,0)) { close(fd); return -1; }
    return fd;
}
int moth_session_end(const char *path) {
    int fd=connect_raw(path); if (fd<0) return -1;
    int result=moth_session_send(fd,'T',NULL,0); shutdown(fd,SHUT_WR); close(fd); return result;
}
static int write_all(int fd, const void *data, size_t count) {
    const unsigned char *bytes = data;
    while (count) {
        ssize_t n = write(fd,bytes,count);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno==EAGAIN || errno==EWOULDBLOCK) && (fcntl(fd,F_GETFL)&O_NONBLOCK)) {
            struct pollfd event={.fd=fd,.events=POLLOUT}; int ready;
            do { ready=poll(&event,1,2000); } while (ready<0 && errno==EINTR);
            if (ready>0 && !(event.revents&(POLLERR|POLLHUP|POLLNVAL))) continue;
        }
        if (n <= 0) return -1;
        bytes += n; count -= n;
    }
    return 0;
}
int moth_session_send(int fd, uint8_t type, const void *data, uint32_t count) {
    return moth_session_send_from(fd,type,data,count,0);
}
int moth_session_send_from(int fd, uint8_t type, const void *data, uint32_t count, uint32_t offset) {
    if (count > PACKET_LIMIT) { errno = EMSGSIZE; return -1; }
    if (offset > count + 5) { errno = EINVAL; return -1; }
    // ACKs, resizes and small input packets need no heap allocation.
    unsigned char small[5 + 64];
    if (count <= sizeof(small) - 5) {
        packet_header(small, type, count);
        if (count) memcpy(small + 5, data, count);
        return write_all(fd, small + offset, count + 5 - offset);
    }
    Packet *p = packet(type,data,count); if (!p) return -1;
    int result = write_all(fd,p->bytes+offset,p->size-offset); free(p); return result;
}
// One nonblocking send. The caller owns ordering and queues any suffix.
int moth_session_try_send(int fd, uint8_t type, const void *data, uint32_t count) {
    if (count > 4096) { errno=EMSGSIZE; return -1; }
    // Darwin's MSG_DONTWAIT alone does not prevent waiting for send-buffer
    // space. Only attempt this fast path on an explicitly nonblocking fd.
    int flags=fcntl(fd,F_GETFL);
    if (flags<0) return -1;
    if (!(flags&O_NONBLOCK)) return 0;
    unsigned char bytes[4096+5]; bytes[0]=type;
    uint32_t size=htonl(count); memcpy(bytes+1,&size,4);
    if (count) memcpy(bytes+5,data,count);
    ssize_t sent=send(fd,bytes,count+5,MSG_DONTWAIT);
    if (sent<0 && (errno==EAGAIN || errno==EWOULDBLOCK || errno==EINTR)) return 0;
    return (int)sent;
}
static int send_status(int fd, uint8_t type, pid_t pid, pid_t foreground, int rows, int cols, int truncated) {
    uint32_t values[] = {htonl((uint32_t)pid),htonl((uint32_t)foreground),htonl(rows),htonl(cols),htonl(truncated)};
    return moth_session_send(fd,type,values,sizeof(values));
}
static int child_wake_fd = -1;
static void child_changed(int unused) {
    (void)unused; int saved=errno; unsigned char byte=1;
    if (child_wake_fd>=0) { ssize_t ignored=write(child_wake_fd,&byte,1); (void)ignored; }
    errno=saved;
}
static void end_shell(int master, pid_t child) {
    pid_t foreground = tcgetpgrp(master);
    if (foreground > 0 && foreground != child && foreground != getpgrp()) kill(-foreground,SIGHUP);
    if (child > 0 && kill(-child,SIGHUP) < 0) kill(child,SIGHUP);
}
// ACKs may wait for the next bounded output batch; input, resize and close
// packets interrupt gathering. Peek only a bounded prefix without consuming
// any bytes from the ordinary framed input parser.
static int control_waiting(int fd, size_t partial) {
    unsigned char bytes[13*8+1];
    ssize_t count=recv(fd,bytes,sizeof(bytes),MSG_PEEK|MSG_DONTWAIT);
    if (count==0) return 1;
    if (count<0) return errno!=EAGAIN && errno!=EWOULDBLOCK && errno!=EINTR;
    if (partial) return 1;
    size_t offset=0;
    while (offset<(size_t)count) {
        if (bytes[offset]!='A') return 1;
        if ((size_t)count-offset<5) return 0;
        uint32_t size; memcpy(&size,bytes+offset+1,4);
        if (ntohl(size)!=8) return 1;
        if ((size_t)count-offset<13) return 0;
        offset+=13;
    }
    return 0;
}
int moth_session_broker(const char *path, int rows, int cols, uint16_t width, uint16_t height, const char *shell, char *const argv[]) {
    umask(0077); signal(SIGPIPE,SIG_IGN); signal(SIGHUP,SIG_IGN);
    if (setsid() < 0 && errno != EPERM) return 1;
    struct sockaddr_un addr; if (address(&addr,path)) return 2;
    int listener = socket(AF_UNIX,SOCK_STREAM,0); if (listener < 0) return 3;
    private_socket(listener);
    // Never unlink someone else's listening endpoint. Session paths are fresh UUIDs.
    if (bind(listener,(struct sockaddr *)&addr,sizeof(addr)) || chmod(path,0600) || listen(listener,2)) { close(listener); return 4; }
    int wake[2];
    if (pipe(wake)) { close(listener); unlink(path); return 5; }
    for (int i=0;i<2;i++) { fcntl(wake[i],F_SETFD,FD_CLOEXEC); fcntl(wake[i],F_SETFL,O_NONBLOCK); }
    child_wake_fd=wake[1]; signal(SIGCHLD,child_changed);
    int master = -1; struct winsize size = {.ws_row=rows,.ws_col=cols,.ws_xpixel=width,.ws_ypixel=height};
    pid_t child = forkpty(&master,NULL,NULL,&size);
    if (child < 0) { close(wake[0]); close(wake[1]); close(listener); unlink(path); return 5; }
    if (child == 0) {
        signal(SIGHUP,SIG_DFL); signal(SIGPIPE,SIG_DFL); signal(SIGCHLD,SIG_DFL); close(wake[0]); close(wake[1]);
        struct termios settings;
        if (tcgetattr(STDIN_FILENO,&settings)==0) {
            settings.c_iflag |= IUTF8;
            tcsetattr(STDIN_FILENO,TCSANOW,&settings);
        }
        execv(shell,argv); _exit(127);
    }
    fcntl(master,F_SETFD,FD_CLOEXEC); fcntl(master,F_SETFL,O_NONBLOCK);
    int client = -1, reaped = 0, status = 0, eof = 0, explicit_close = 0, exit_sent = 0;
    time_t ended_at = 0;
    // Overlap short bursts with GUI parsing before using the larger sustained
    // frame budget. A blocked poll starts a fresh, bounded burst window.
    size_t output_limit = 64u * 1024u;
    size_t output_burst_bytes = 0;
    int resumed_after_idle = 0;
    Journal journal = {0}; uint64_t sequence = 0, acknowledged = 0,input_nonce=0;
    unsigned char frame[13 + OUTPUT_LIMIT];
    int input_handoff=0;
    unsigned char *input = malloc(PACKET_LIMIT + 5); size_t input_count = 0;
    unsigned char *pending = malloc(PACKET_LIMIT); size_t pending_count = 0, pending_offset = 0;
    if (!input || !pending) { end_shell(master,child); close(master); close(listener); close(wake[0]); close(wake[1]); unlink(path); free(input); free(pending); return 6; }
    while (1) {
        struct pollfd fds[] = {{listener,POLLIN,0},{eof ? -1 : master,POLLIN,0},{client,pending_count > pending_offset ? 0 : POLLIN,0},{wake[0],POLLIN,0}};
        if (pending_count > pending_offset) fds[1].events |= POLLOUT;
        int timeout=-1;
        if (reaped) { long remaining=86400-(time(NULL)-ended_at); timeout=remaining>0 ? (int)(remaining*1000) : 0; }
        int can_compact = timeout != 0 && journal.unscanned >= 2 * JOURNAL_HOT;
        if (can_compact) timeout = 200;
        uint64_t poll_started = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        int ready = poll(fds,4,timeout);
        uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - poll_started;
        if (ready >= 0 && elapsed >= 2000000u) {
            // After a quiet display interval, let more of the initial redraw
            // reach the frontend together. Never wait for a packet to fill.
            resumed_after_idle = elapsed >= 16000000u;
            output_limit = (resumed_after_idle ? 128u : 64u) * 1024u;
            output_burst_bytes = 0;
        }
        if (ready == 0 && can_compact) {
            while (journal_compact_step(&journal, frame) && journal_idle(fds, 4)) {}
            continue;
        }
        if (fds[3].revents & POLLIN) { unsigned char bytes[64]; while (read(wake[0],bytes,sizeof(bytes))>0) {} }
        if (ready < 0 && errno != EINTR) break;
        if (fds[0].revents & POLLIN) {
            int next = accept(listener,NULL,NULL); uid_t uid; gid_t gid;
            if (next >= 0) {
                private_socket(next);
                if (client >= 0) {
                    unsigned char byte; ssize_t peek=recv(client,&byte,1,MSG_PEEK|MSG_DONTWAIT);
                    if (peek == 0 || (fds[2].revents & POLLHUP)) { close(client); client=-1; fds[2].revents=0; }
                }
                if (getpeereid(next,&uid,&gid) || uid != getuid()) close(next);
                else {
                    // A separate authenticated stop handshake avoids replaying megabytes just
                    // to close a disconnected session or discard an old recovery arrangement.
                    unsigned char hello[5]; struct timeval timeout={2,0};
                    setsockopt(next,SOL_SOCKET,SO_RCVTIMEO,&timeout,sizeof(timeout));
                    ssize_t count=recv(next,hello,sizeof(hello),MSG_WAITALL);
                    if (count==5 && hello[0]=='T' && !hello[1] && !hello[2] && !hello[3] && !hello[4]) { close(next); explicit_close=1; break; }
                    if (count!=5 || hello[0]!='B' || hello[1] || hello[2] || hello[3] || hello[4] || client>=0) { close(next); continue; }
                    timeout.tv_sec=0; setsockopt(next,SOL_SOCKET,SO_RCVTIMEO,&timeout,sizeof(timeout));
                    client = next; input_count = 0;input_handoff=0;
                    struct timeval replay_timeout={30,0}; setsockopt(client,SOL_SOCKET,SO_SNDTIMEO,&replay_timeout,sizeof(replay_timeout));
                    int ok = send_status(client,'H',child,tcgetpgrp(master),rows,cols,journal.truncated);
                    // Replay uses the original grid, then every recorded resize. Never reply to
                    // historical terminal queries or replay bells/clipboard writes in the GUI.
                    for (Packet *p=journal.head; !ok && p; p=p->next) {
                        unsigned char *bytes = p->bytes;
                        if (p->encoded_size) {
                            if (p->size > sizeof(frame) ||
                                compression_decode_buffer(frame, p->size, bytes, p->encoded_size,
                                                          NULL, COMPRESSION_LZ4_RAW) != p->size) {
                                ok = -1;
                                break;
                            }
                            bytes = frame;
                        }
                        uint8_t saved_type = bytes[0];
                        if (saved_type == 'O' && p->size >= 13) { uint64_t value; memcpy(&value,bytes+5,8); if (OSSwapBigToHostInt64(value) <= acknowledged) bytes[0]='P'; }
                        ok=write_all(client,bytes,p->size); bytes[0]=saved_type;
                    }
                    if (!ok) ok=moth_session_send(client,'E',NULL,0);
                    replay_timeout.tv_sec=2; setsockopt(client,SOL_SOCKET,SO_SNDTIMEO,&replay_timeout,sizeof(replay_timeout));
                    if (ok) { close(client); client=-1; }
                }
            }
        }
        if (client >= 0 && (fds[2].revents & (POLLIN|POLLHUP|POLLERR))) {
            ssize_t n = read(client,input+input_count,PACKET_LIMIT+5-input_count);
            if (n <= 0) { close(client); client=-1; input_count=0; }
            else {
                input_count += n;
                while (input_count >= 5) {
                    uint32_t count; memcpy(&count,input+1,4); count=ntohl(count);
                    if (count > PACKET_LIMIT) { close(client); client=-1; input_count=0; break; }
                    if (input_count < count+5) break;
                    if (input[0]=='I' && !eof && count <= PACKET_LIMIT-pending_count) { memcpy(pending+pending_count,input+5,count); pending_count+=count; }
                    else if (input[0]=='R' && (count==8 || count==16)) {
                        uint32_t values[4]={0}; memcpy(values,input+5,count);
                        int r=ntohl(values[0]),c=ntohl(values[1]);
                        if (r>=2 && r<=4096 && c>=2 && c<=4096) { size.ws_row=r; size.ws_col=c;
                            if (count==16) { size.ws_xpixel=(unsigned short)ntohl(values[2]); size.ws_ypixel=(unsigned short)ntohl(values[3]); }
                            ioctl(master,TIOCSWINSZ,&size); journal_add(&journal,packet('R',input+5,count)); }
                    } else if (input[0]=='A' && count==8) { uint64_t value; memcpy(&value,input+5,8); value=OSSwapBigToHostInt64(value); if (value<=sequence && value>acknowledged) acknowledged=value;
                    } else if (input[0]=='F' && count==8) {memcpy(&input_nonce,input+5,8);input_handoff=1;
                    } else if (input[0]=='T' && count==0) { explicit_close=1; break; }
                    memmove(input,input+count+5,input_count-count-5); input_count-=count+5;
                }
            }
        }
        if (explicit_close) break;
        if (pending_count > pending_offset) {
            ssize_t n=write(master,pending+pending_offset,pending_count-pending_offset);
            if (n>0) pending_offset+=n;
            if (pending_offset==pending_count) pending_offset=pending_count=0;
        }
        if(client>=0 && input_handoff && pending_count==0 && !eof) {
            input_handoff=0;
            if(moth_session_send_input_handoff(client,master,input_nonce)) {close(client);client=-1;input_count=0;}
        }
        if (!eof && (fds[1].revents & (POLLIN|POLLHUP|POLLERR))) {
            unsigned char *output = frame + 13;
            size_t count=0; unsigned int calls=0; int empty_reads=0, query=0;
            // Gather only bytes available now. The byte cap returns control to
            // input/resize/ACK handling even if the shell continuously writes.
            // Darwin commonly delivers 1 KiB PTY chunks. Keep those intact
            // while fitting the journal header and framing in the page budget.
            const size_t frame_limit = (output_limit - sizeof(Packet) - 13) & ~(size_t)1023;
            // A slow producer can take several milliseconds to fill the first
            // packet after idle. Start parsing promptly, then gather normally.
            const int first = resumed_after_idle && output_burst_bytes == 0;
            const uint64_t started = first ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
            while (count < frame_limit && calls++ < 2048) {
                if (count && (calls & 15) == 0) {
                    if (first && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - started >= 250000u) break;
                    if (client >= 0 && control_waiting(client,input_count)) break;
                }
                ssize_t n=read(master,output+count,frame_limit-count);
                if (n>0) {
                    count+=(size_t)n; empty_reads=0;
                    if (query_suffix(output,count)) { query=1; break; }
                    continue;
                }
                // Retry a bounded number of immediately nonblocking reads
                // while a burst producer refills the queue. Tiny replies get
                // a smaller retry budget; control probes and total call/byte
                // caps keep input responsive without a scheduler hand-off.
                if (n<0 && (errno==EAGAIN || errno==EWOULDBLOCK) && empty_reads < (count < 1024 ? 3 : count >= 4096 ? 64 : 16)) { empty_reads+=1; continue; }
                if (n<0 && errno==EINTR) continue;
                if (n==0 || (n<0 && errno!=EAGAIN && errno!=EWOULDBLOCK)) eof=1;
                break;
            }
            if (count>0) {
                // Shorter follow-ups overlap parsing with the rest of a redraw.
                // A query ends the burst even if poll never sleeps for a reply.
                if (query) {
                    output_burst_bytes = 0;
                    resumed_after_idle = 0;
                } else if (output_burst_bytes < 512u * 1024u) {
                    output_burst_bytes += count;
                }
                output_limit = output_burst_bytes >= 512u * 1024u ? OUTPUT_LIMIT
                              : (resumed_after_idle ? 64u : 128u) * 1024u;
                uint64_t value=OSSwapHostToBigInt64(++sequence);
                packet_header(frame, 'O', (uint32_t)count + 8);
                memcpy(frame + 5, &value, sizeof(value));
                size_t frame_size = 13 + count;
                int sent = client < 0 ? 0 : write_all(client, frame, frame_size);
                // Journal even a failed send before processing any reconnect.
                journal_add(&journal, journal_packet(&journal, frame, frame_size));
                if (sent) { close(client); client=-1; }
            }
        }
        if (!reaped && waitpid(child,&status,WNOHANG)==child) { reaped=1; ended_at=time(NULL); }
        if (reaped && eof && client>=0 && !exit_sent) { uint32_t value=htonl(WIFEXITED(status) ? WEXITSTATUS(status) : 128+WTERMSIG(status)); moth_session_send(client,'X',&value,4); exit_sent=1; }
        // Keep the read half open until the GUI consumes the final output/status.
        // Closing immediately races its output ACKs and can discard the buffered exit packet.
        if (exit_sent && client<0) break;
        // A crashed GUI may be reopened later. Completed sessions remain recoverable for
        // a day; live detached sessions have no artificial time limit.
        if (reaped && time(NULL)-ended_at>86400) break;
    }
    // Send one hangup per live group. Closing the PTY immediately can
    // interrupt the shell while it forwards that signal to background jobs.
    if (explicit_close || !reaped) end_shell(master,reaped ? 0 : child);
    if (client>=0) close(client);
    close(listener); child_wake_fd=-1; close(wake[0]); close(wake[1]); unlink(path);
    if (!reaped) { for (int i=0;i<20;i++) { if (waitpid(child,&status,WNOHANG)==child) { reaped=1; break; } usleep(10000); } if (!reaped) { kill(-child,SIGKILL); kill(child,SIGKILL); waitpid(child,&status,0); } }
    close(master);
    while (journal.head) { Packet *p=journal.head; journal.head=p->next; journal_free(p); }
    free(input); free(pending); return 0;
}

// UI pane control uses the same bounded framing, independently of PTY brokers.
int moth_control_connect(const char *path) {
    int fd = connect_raw(path);
    if (fd >= 0) { struct timeval timeout = {5,0}; setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,sizeof(timeout)); }
    return fd;
}
int moth_control_listen(const char *path) {
    struct sockaddr_un addr; if (address(&addr,path)) return -1;
    char parent[sizeof(addr.sun_path)]; strlcpy(parent,path,sizeof(parent));
    char *separator=strrchr(parent,'/');
    if (!separator || separator==parent || !separator[1]) { errno=EINVAL; return -1; }
    const char *name=strrchr(path,'/')+1; *separator=0;
    // Anchor stale-entry cleanup to the owner's private directory. Holding its
    // lock serialises competing app startups; another account cannot replace
    // entries, and ancestor renames cannot redirect unlinkat to a different folder.
    int directory=open(parent,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
    if (directory<0) return -1;
    struct stat info;
    int result=-1, failure=0;
    if (fstat(directory,&info)) goto finish;
    if (!S_ISDIR(info.st_mode) || info.st_uid!=getuid() || (info.st_mode & 0777)!=0700) { errno=EACCES; goto finish; }
    if (flock(directory,LOCK_EX|LOCK_NB)) goto finish;
    if (!fstatat(directory,name,&info,AT_SYMLINK_NOFOLLOW)) {
        if (!S_ISSOCK(info.st_mode) || info.st_uid != getuid()) { errno=EACCES; goto finish; }
        int probe=connect_raw(path);
        if (probe>=0) { close(probe); errno=EADDRINUSE; goto finish; }
        if (errno!=ECONNREFUSED && errno!=ENOENT) goto finish;
        if (unlinkat(directory,name,0) && errno!=ENOENT) goto finish;
    } else if (errno!=ENOENT) goto finish;
    int fd=socket(AF_UNIX,SOCK_STREAM,0); if (fd<0) goto finish;
    private_socket(fd);
    // Apply permissions during creation rather than chmod a replaceable pathname.
    // The temporary mask can only make concurrent file creation more restrictive.
    mode_t previous_mask=umask(0177);
    int bound=bind(fd,(struct sockaddr *)&addr,sizeof(addr));
    int bind_error=errno;
    umask(previous_mask);
    if (bound) { close(fd); errno=bind_error; goto finish; }
    if (listen(fd,8) || fcntl(fd,F_SETFL,O_NONBLOCK)) { failure=errno; close(fd); unlinkat(directory,name,0); errno=failure; goto finish; }
    result=fd;
finish:
    failure=errno; close(directory); errno=failure;
    return result;
}
int moth_control_accept(int listener) {
    int fd=accept(listener,NULL,NULL); if (fd<0) return -1;
    private_socket(fd);
    int flags=fcntl(fd,F_GETFL); if (flags<0 || fcntl(fd,F_SETFL,flags & ~O_NONBLOCK)) { close(fd); return -1; }
    struct timeval timeout={2,0}; setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,sizeof(timeout));
    uid_t uid; gid_t gid;
    if (getpeereid(fd,&uid,&gid) || uid!=getuid()) { close(fd); errno=EACCES; return -1; }
    return fd;
}
static int control_read_all(int fd, void *buffer, size_t count) {
    unsigned char *bytes=buffer;
    while (count) { ssize_t n=read(fd,bytes,count); if (n<0 && errno==EINTR) continue; if (n<=0) return -1; bytes+=n; count-=n; }
    return 0;
}
int moth_control_receive(int fd, void **bytes, uint32_t *count) {
    unsigned char header[5]; *bytes=NULL; *count=0;
    if (control_read_all(fd,header,5) || (header[0]!='Q' && header[0]!='R')) return -1;
    uint32_t size; memcpy(&size,header+1,4); size=ntohl(size);
    if (!size || size>PACKET_LIMIT) { errno=EMSGSIZE; return -1; }
    void *body=malloc(size); if (!body) return -1;
    if (control_read_all(fd,body,size)) { free(body); return -1; }
    *bytes=body; *count=size; return 0;
}
