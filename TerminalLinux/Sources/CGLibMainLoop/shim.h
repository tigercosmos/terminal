//
//  shim.h
//  GLib's main loop, and the libdispatch entry points that let a GLib main
//  loop drain the dispatch main queue.
//
//  The two `_4CF` functions are what CoreFoundation's run loop uses for the
//  same job on Linux. libdispatch exports them but ships no header for them.
//  On Linux the queue's handle is an eventfd that libdispatch writes whenever
//  work is enqueued on the main queue.
//

#include <glib.h>
#include <glib-unix.h>

int _dispatch_get_main_queue_handle_4CF(void);
void _dispatch_main_queue_callback_4CF(void *message);
