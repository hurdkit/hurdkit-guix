/* Helpers for ExePath.hs.  Plain POSIX; no platform conditionals. */
#define _XOPEN_SOURCE 700
#include <errno.h>
#include <fcntl.h>
#include <sys/wait.h>
#include <unistd.h>

/* An executable copy of FROM at TO, which must not exist.  0 when done. */
int exe_path_copy(const char *from, const char *to)
{
  char buf[65536];
  ssize_t n = -1;
  int in = open(from, O_RDONLY);
  int out = open(to, O_WRONLY | O_CREAT | O_EXCL, 0700);
  if (in >= 0 && out >= 0)
    while ((n = read(in, buf, sizeof buf)) > 0)
      if (write(out, buf, n) != n) {
        n = -1;
        break;
      }
  if (in >= 0)
    close(in);
  if (out >= 0 && close(out) != 0)
    n = -1;
  return n == 0 ? 0 : -1;
}

/* Starts argv[0], looked for on PATH when search, from directory, which is
   removed first when gone, and waits.  Returns the program's exit status, or
   -1. */
int exe_path_run(const char *directory, int gone, int search, char *const argv[])
{
  int status;
  pid_t child = fork();
  if (child == 0) {
    if (chdir(directory) != 0 || (gone && rmdir(directory) != 0))
      _exit(120);
    if (search)
      execvp(argv[0], argv);
    else
      execv(argv[0], argv);
    _exit(121);
  }
  if (child < 0)
    return -1;
  while (waitpid(child, &status, 0) != child)
    if (errno != EINTR)
      return -1;
  return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}
