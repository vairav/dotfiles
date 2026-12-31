// tmux-host: owns the tmux server, so that no terminal app does.
//
// launchd starts this at login. It runs "tmux -D" (the server in the foreground) as its child.
// macOS counts every program inside tmux as part of this app, so quitting or force quitting
// Alacritty, kitty or Terminal ends only their window. Permissions (local network, full disk
// access) belong to this signed app and stay when Homebrew replaces the tmux program.
//
// Rules:
// - A server that already answers on the socket is never touched. We wait until it is gone.
// - When the server ends (tmux kill-server, a crash), a new one starts after a second.
// - tmux 3.8 reads its config when the first client comes. We send that client at once, because
//   tmux-continuum restores the windows only within ten seconds after the start.
// - SIGTERM (logout, launchctl bootout) ends the server too. When only this program is killed,
//   the server lives on (AbandonProcessGroup), and the next tmux-host waits beside it.
//
// Usage: tmux-host TMUX_PROGRAM [-L SOCKET_NAME] [-f CONFIG]
#include <errno.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;
static volatile sig_atomic_t stopping = 0;

static void on_term(int sig) {
  (void)sig;
  stopping = 1;
}

static void say(const char *text, long number) {
  char when[32];
  time_t now = time(NULL);
  strftime(when, sizeof when, "%Y-%m-%d %H:%M:%S", localtime(&now));
  printf("%s %s %ld\n", when, text, number);
  fflush(stdout);
}

static int server_answers(const char *path) {
  struct sockaddr_un addr = {.sun_family = AF_UNIX};
  if (strlcpy(addr.sun_path, path, sizeof addr.sun_path) >= sizeof addr.sun_path) return 0;
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return 1;  // cannot tell, so do not start a second server
  int ok = connect(fd, (struct sockaddr *)&addr, sizeof addr) == 0;
  int err = errno;
  close(fd);
  return ok || (err != ENOENT && err != ECONNREFUSED);
}

// Starts a program in its own process group, so that the end of this program does not reach it.
static pid_t start(char **args) {
  pid_t pid;
  posix_spawnattr_t attr;
  posix_spawnattr_init(&attr);
  posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
  posix_spawnattr_setpgroup(&attr, 0);
  int err = posix_spawn(&pid, args[0], NULL, &attr, args, environ);
  posix_spawnattr_destroy(&attr);
  if (err == 0) return pid;
  say("could not start tmux, error", err);
  return -1;
}

int main(int argc, char **argv) {
  if (argc < 2 || argc > 8) {
    fprintf(stderr, "usage: tmux-host TMUX_PROGRAM [-L SOCKET_NAME] [-f CONFIG]\n");
    return 64;
  }
  const char *name = "default";
  char *args[12] = {argv[1], "-D"};
  int n = 2;
  for (int i = 2; i < argc; i++) {
    if (!strcmp(argv[i], "-L") && i + 1 < argc) name = argv[i + 1];
    args[n++] = argv[i];
  }
  const char *dir = getenv("TMUX_TMPDIR");
  char path[104];
  if (snprintf(path, sizeof path, "%s/tmux-%u/%s", dir && *dir ? dir : "/private/tmp", getuid(), name) >= (int)sizeof path) {
    fprintf(stderr, "tmux-host: the socket path is too long\n");
    return 64;
  }
  unsetenv("TMUX");
  char *hello[] = {argv[1], "-N", "-L", (char *)name, "start-server", NULL};

  struct sigaction act = {.sa_handler = on_term};
  sigemptyset(&act.sa_mask);
  sigaction(SIGTERM, &act, NULL);
  sigaction(SIGINT, &act, NULL);

  // launchd gives 256 open files, too few for a server with 60 panes.
  struct rlimit files;
  if (getrlimit(RLIMIT_NOFILE, &files) == 0) {
    files.rlim_cur = files.rlim_max < 65536 ? files.rlim_max : 65536;
    setrlimit(RLIMIT_NOFILE, &files);
  }

  int waiting = 0, vacant = 0;
  while (!stopping) {
    if (server_answers(path)) {
      if (!waiting) say("another server answers on the socket, waiting beside it, pid of host", getpid());
      waiting = 1;
      vacant = 0;
      sleep(1);
      continue;
    }
    // A live server with a full queue refuses for a moment too, so ask three times.
    if (++vacant < 3) {
      usleep(200000);
      continue;
    }
    waiting = vacant = 0;
    pid_t server = start(args);
    if (server < 0) {
      sleep(10);
      continue;
    }
    say("server started, pid", server);
    pid_t client = 0;
    int greeted = 0, status = 0, stop_ticks = 0;
    // The server is only signalled while it is not reaped yet, so its pid cannot be another program.
    while (waitpid(server, &status, WNOHANG) == 0) {
      if (stopping) {
        if (stop_ticks % 10 == 0) kill(server, stop_ticks < 50 ? SIGTERM : SIGKILL);
        stop_ticks++;
      } else if (client > 0) {
        int result;
        if (waitpid(client, &result, WNOHANG) != 0) {
          client = 0;
          greeted = WIFEXITED(result) && WEXITSTATUS(result) == 0;
          if (greeted) say("config loaded, pid", server);
        }
      } else if (!greeted && server_answers(path)) {
        client = start(hello);
      }
      usleep(greeted && !stopping ? 500000 : 100000);
    }
    if (client > 0) {
      kill(client, SIGKILL);  // it can hang on a server that is gone
      waitpid(client, NULL, 0);
    }
    say(WIFSIGNALED(status) ? "server ended by signal" : "server ended, exit code",
        WIFSIGNALED(status) ? WTERMSIG(status) : WEXITSTATUS(status));
    if (!stopping) sleep(1);
  }
  return 0;
}
