/*
 * A stand-in for fx, Claude Code, Codex, Devin, or Droid in the end-to-end
 * test. It keeps its conversation's file the way the real program does, then
 * waits:
 *
 *   agy     holds FAKE_HOME/.gemini/antigravity-cli/log/cli-<pid>.log open
 *   fx      holds FAKE_HOME/.fx/sessions/v2/<id>/lock open
 *   codex   holds FAKE_HOME/.codex/sessions/.../rollout-<time>-<id>.jsonl open
 *   claude  writes FAKE_HOME/.claude/projects/<folder>/<id>.jsonl and closes it
 *   devin   a child holds FAKE_HOME/.local/share/devin/cli/session_locks/<id>.lock
 *   droid   writes FAKE_HOME/.factory/sessions/<folder>/<id>.jsonl and closes it
 *
 * Built by test/e2e.sh with -DAPP (one of the names above) and -DFAKE_HOME.
 */
#include <ctype.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

static void make_dirs(const char *path) {
  char buf[4096];
  snprintf(buf, sizeof buf, "%s", path);
  for (char *p = buf + 1; *p; p++) {
    if (*p == '/') {
      *p = 0;
      mkdir(buf, 0755);
      *p = '/';
    }
  }
  mkdir(buf, 0755);
}

int main(int argc, char **argv) {
  const char *app = APP;
  // The `devin acp` child: it inherited its parent's open lock and just waits.
  for (int i = 1; i < argc; i++)
    if (!strcmp(argv[i], "acp")) {
      for (;;) pause();
    }

  char id[128] = "";
  for (int i = 1; i < argc; i++) {
    if (!strcmp(argv[i], "--help")) {
      printf("usage: %s [-r, --resume [last|<id>]]\n", app);
      return 0;
    }
    if ((!strcmp(argv[i], "--resume") || !strcmp(argv[i], "-r") ||
         !strcmp(argv[i], "--conversation") || !strcmp(argv[i], "resume")) &&
        i + 1 < argc)
      snprintf(id, sizeof id, "%s", argv[++i]);
    else if (!strncmp(argv[i], "--conversation=", 15))
      snprintf(id, sizeof id, "%s", argv[i] + 15);
    else if (!strncmp(argv[i], "--resume=", 9))
      snprintf(id, sizeof id, "%s", argv[i] + 9);
  }
  if (!id[0]) {
    if (!strcmp(app, "fx"))
      snprintf(id, sizeof id, "new%d", (int)getpid());
    else if (!strcmp(app, "devin"))
      snprintf(id, sizeof id, "sess-%d", (int)getpid());
    else
      snprintf(id, sizeof id, "00000000-0000-4000-8000-%012d", (int)getpid());
  }

  char cwd[2048], dir[4096], file[4608];
  if (!getcwd(cwd, sizeof cwd)) return 1;

  if (!strcmp(app, "devin")) {
    // Like the real CLI, the parent is the chat and a child holds the lock.
    // The child re-execs as `devin acp`, the way the real one does; the lock
    // file descriptor survives the exec.
    pid_t child = fork();
    if (child == 0) {
      snprintf(dir, sizeof dir, "%s/.local/share/devin/cli/session_locks", FAKE_HOME);
      snprintf(file, sizeof file, "%s/%s.lock", dir, id);
      make_dirs(dir);
      int fd = open(file, O_WRONLY | O_CREAT | O_APPEND, 0644);
      if (fd >= 0) {
        char line[64];
        int n = snprintf(line, sizeof line, "%d\n", (int)getpid());
        if (write(fd, line, (size_t)n) < 0) return 1;
        char *acp_argv[] = { "devin", "acp", "--process-model=in-process", NULL };
        execvp("devin", acp_argv);
      }
      for (;;) pause();
    }
    printf("fake devin on %s\n", id);
    fflush(stdout);
    for (;;) pause();
  }

  int keep_open = 1;
  if (!strcmp(app, "agy")) {
    snprintf(dir, sizeof dir, "%s/.gemini/antigravity-cli/log", FAKE_HOME);
    snprintf(file, sizeof file, "%s/cli-%d.log", dir, (int)getpid());
    make_dirs(dir);
    int fd = open(file, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return 1;
    char line[512];
    int n = snprintf(line, sizeof line, "I1215 08:00:00.000000 1 conversation_manager.go:1811] Streaming conversation %s\n", id);
    if (write(fd, line, (size_t)n) != n) return 1;
    printf("fake agy on %s\n", id);
    fflush(stdout);
    for (;;) pause();
  } else if (!strcmp(app, "fx")) {
    snprintf(dir, sizeof dir, "%s/.fx/sessions/v2/%s", FAKE_HOME, id);
    snprintf(file, sizeof file, "%s/lock", dir);
  } else if (!strcmp(app, "codex")) {
    snprintf(dir, sizeof dir, "%s/.codex/sessions/2026/11/13", FAKE_HOME);
    snprintf(file, sizeof file, "%s/rollout-2026-11-13T10-00-00-%s.jsonl", dir, id);
  } else if (!strcmp(app, "droid")) {
    // ~/.factory/sessions/<folder>/<id>.jsonl; the folder is the working
    // directory's path with its separators turned to "-".
    char slug[2048];
    snprintf(slug, sizeof slug, "%s", cwd);
    for (char *p = slug; *p; p++)
      if (*p == '/') *p = '-';
    snprintf(dir, sizeof dir, "%s/.factory/sessions/%s", FAKE_HOME, slug);
    snprintf(file, sizeof file, "%s/%s.jsonl", dir, id);
    keep_open = 0;
  } else {
    char slug[2048];
    snprintf(slug, sizeof slug, "%s", cwd);
    for (char *p = slug; *p; p++)
      if (!isalnum((unsigned char)*p)) *p = '-';
    snprintf(dir, sizeof dir, "%s/.claude/projects/%s", FAKE_HOME, slug);
    snprintf(file, sizeof file, "%s/%s.jsonl", dir, id);
    keep_open = 0;
  }
  make_dirs(dir);
  int fd = open(file, O_WRONLY | O_CREAT | O_APPEND, 0644);
  if (fd < 0) {
    perror(file);
    return 1;
  }
  char line[4096];
  int n = snprintf(line, sizeof line,
                   "{\"type\":\"session_meta\",\"payload\":{\"id\":\"%s\",\"cwd\":\"%s\"}}\n", id, cwd);
  if (write(fd, line, (size_t)n) != n) return 1;
  if (!keep_open) close(fd);
  printf("fake %s on %s\n", app, id);
  fflush(stdout);
  for (;;) pause();
}
