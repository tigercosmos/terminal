//
//  shim-pane.h
//  Helpers only the terminal pane needs. Included by shim.h.
//

/// `pidfd_send_signal(2)`: signals the process `pidfd` refers to, and only
/// that one — a pid the kernel has since handed to another process is never
/// hit. `signal` 0 sends nothing and answers whether the process is still
/// there to signal. `syscall` is variadic, which Swift cannot call. 0, or -1
/// with errno (ESRCH once the process has exited and been reaped).
static inline int terminal_pidfd_send_signal(int pidfd, int signal) {
    return (int)syscall(SYS_pidfd_send_signal, pidfd, signal, NULL, 0);
}
