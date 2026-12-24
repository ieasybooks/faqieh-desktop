#include <Network/Network.h>
#include <dispatch/dispatch.h>
#include <stdio.h>

int main(void) {
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    nw_path_monitor_t monitor = nw_path_monitor_create();
    __block bool metered = false;
    nw_path_monitor_set_queue(monitor, dispatch_queue_create("com.faqieh.network", DISPATCH_QUEUE_SERIAL));
    nw_path_monitor_set_update_handler(monitor, ^(nw_path_t path) {
        metered = nw_path_is_expensive(path) || nw_path_is_constrained(path);
        nw_path_monitor_cancel(monitor);
        dispatch_semaphore_signal(ready);
    });
    nw_path_monitor_start(monitor);
    if (dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC))) return 1;
    puts(metered ? "metered" : "unmetered");
    return 0;
}
