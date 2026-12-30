#include <dlfcn.h>
#include <lean/lean.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

lean_obj_res lean_uv_timer_mk(uint64_t timeout, uint8_t repeating) {
    typedef lean_obj_res (*mk_timer)(uint64_t, uint8_t);
    const char *dir = getenv("RECLIENT_TEST_DIR");
    if (dir != NULL && timeout == 20 && !repeating) {
        char path[PATH_MAX];
        snprintf(path, sizeof(path), "%s/child-ready", dir);
        if (access(path, F_OK) == 0) {
            snprintf(path, sizeof(path), "%s/timer-failed", dir);
            FILE *marker = fopen(path, "w");
            if (marker == NULL) abort();
            fputs("injected reclient exit timer error\n", marker);
            fclose(marker);
            return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string("injected reclient exit timer error")));
        }
    }
    return ((mk_timer)dlsym(RTLD_NEXT, "lean_uv_timer_mk"))(timeout, repeating);
}
