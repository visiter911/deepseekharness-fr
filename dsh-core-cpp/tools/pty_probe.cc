#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int main() {
  const int fd = posix_openpt(O_RDWR | O_NOCTTY);
  if (fd < 0) { printf("posix_openpt FAILED\n"); return 1; }
  if (grantpt(fd) != 0) { printf("grantpt FAILED\n"); return 1; }
  if (unlockpt(fd) != 0) { printf("unlockpt FAILED\n"); return 1; }
  const char* name = ptsname(fd);
  printf("PTY OK: %s\n", name ? name : "(null)");
  return 0;
}
