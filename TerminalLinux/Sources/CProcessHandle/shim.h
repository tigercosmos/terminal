//
//  shim.h
//  CProcessHandle
//
//  `syscall` is variadic, which Swift cannot call, and glibc wraps neither
//  call before 2.36; Ubuntu 22.04 has 2.35.
//

#include <signal.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <unistd.h>

/// `pidfd_open(2)`: a descriptor that refers to the process `pid` names now,
/// and to no other process ever, however the pid is reused later; it polls
/// readable once that process has exited. -1 with errno on failure (ESRCH:
/// no such process).
static inline int held_process_pidfd_open(pid_t pid) {
    return (int)syscall(SYS_pidfd_open, pid, 0);
}

/// `pidfd_send_signal(2)`: signals the process `pidfd` refers to and nothing
/// else. `signal` 0 sends nothing and answers whether it is still there —
/// alive or a zombie, either of which keeps its pid. 0, or -1 with errno
/// (ESRCH once it has been reaped).
static inline int held_process_pidfd_send_signal(int pidfd, int signal) {
    return (int)syscall(SYS_pidfd_send_signal, pidfd, signal, NULL, 0);
}
