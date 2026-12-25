/*
 * The decoy for LAKE_REMOTE_EXEC_LAUNCHER in the phase-2 arms. Images set that variable to the old Python launcher; a
 * Lake that reads only LAKE_REMOTE_EXEC_STATIC_LAUNCHER (or its toolchain's bin/lake-launch) must never start it.
 * If anything starts it, it leaves a mark (MARK_PATH on the machine that ran it, and MARK_TEXT on stderr) and fails.
 *
 * Build: gcc -static -O2 -o decoy-launcher decoy_launcher.c
 */
#include <fcntl.h>
#include <string.h>
#include <unistd.h>

#define MARK_PATH "/tmp/s4rc-decoy-launcher-ran"
#define MARK_TEXT "S4RC-DECOY-LAUNCHER-RAN\n"

int main(void) {
  int fd = open(MARK_PATH, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
  if (fd >= 0) {
    (void)!write(fd, MARK_TEXT, strlen(MARK_TEXT));
    close(fd);
  }
  (void)!write(2, MARK_TEXT, strlen(MARK_TEXT));
  return 97;
}
