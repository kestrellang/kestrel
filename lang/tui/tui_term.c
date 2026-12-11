// Terminal control for tui: raw mode, size, reading input with a timeout,
// resize notification, and putting the terminal back however the process
// ends.
//
// Restoring lives here, in C, because a trap (overflow, bounds check,
// fatalError) or a crash skips every Kestrel `deinit`. Handlers for the
// fatal signals restore the terminal and then hand the signal on to
// whatever handled it before (std's stdout flush, then the default
// action), so the process still dies by the same signal.

#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>

// std.streams' shared stdout buffer: flushed before restoring, so a frame
// still in the buffer lands before the restore sequence, not after it.
extern int64_t kestrel_stdout_flush(void);

static struct termios saved_termios;
static int raw_enabled = 0;
// Escape sequence that undoes what the session turned on (leave the
// alternate screen, show the cursor, reset attributes, …). Set by Kestrel.
static char restore_sequence[256];
static size_t restore_length = 0;
static volatile sig_atomic_t resized = 0;
static int handlers_installed = 0;

static const int fatal_signals[] = { SIGILL, SIGTRAP, SIGABRT, SIGFPE, SIGSEGV, SIGBUS, SIGINT, SIGTERM, SIGHUP };
#define FATAL_COUNT (sizeof fatal_signals / sizeof fatal_signals[0])
static struct sigaction previous_actions[FATAL_COUNT];

// Puts the terminal back. Async-signal-safe: tcsetattr and write only.
static void restore_terminal(void) {
    kestrel_stdout_flush();
    if (restore_length > 0) {
        ssize_t ignored = write(1, restore_sequence, restore_length);
        (void)ignored;
    }
    if (raw_enabled) {
        tcsetattr(0, TCSAFLUSH, &saved_termios);
        raw_enabled = 0;
    }
}

static void on_fatal_signal(int sig) {
    int saved = errno;
    restore_terminal();
    restore_length = 0;
    // Hand the signal to the previous handler (or the default action).
    for (size_t i = 0; i < FATAL_COUNT; i++) {
        if (fatal_signals[i] == sig) sigaction(sig, &previous_actions[i], NULL);
    }
    errno = saved;
    // A trap or fault re-runs and hits the restored handler. Signals sent
    // from outside (INT, TERM, HUP) won't recur on their own.
    if (sig == SIGINT || sig == SIGTERM || sig == SIGHUP) raise(sig);
}

static void on_resize(int sig) {
    (void)sig;
    resized = 1;
}

static void at_exit_restore(void) { restore_terminal(); }

static void install_handlers(void) {
    if (handlers_installed) return;
    handlers_installed = 1;
    struct sigaction action;
    memset(&action, 0, sizeof action);
    action.sa_handler = on_fatal_signal;
    sigemptyset(&action.sa_mask);
    for (size_t i = 0; i < FATAL_COUNT; i++) {
        sigaction(fatal_signals[i], &action, &previous_actions[i]);
    }
    struct sigaction winch;
    memset(&winch, 0, sizeof winch);
    winch.sa_handler = on_resize;
    sigemptyset(&winch.sa_mask);
    winch.sa_flags = SA_RESTART;
    sigaction(SIGWINCH, &winch, NULL);
    atexit(at_exit_restore);
}

// Sets the bytes written to stdout when the terminal is restored.
void tui_set_restore_sequence(const unsigned char *bytes, int64_t count) {
    install_handlers();
    if (count < 0) count = 0;
    if ((size_t)count > sizeof restore_sequence) count = sizeof restore_sequence;
    memcpy(restore_sequence, bytes, (size_t)count);
    restore_length = (size_t)count;
}

// Raw mode: no echo, no line buffering, no signals from Ctrl-C/Ctrl-Z, no
// flow control or CR translation on input. Output processing stays on, so
// "\n" still moves to the start of the next line. 0, or -1 with errno.
int32_t tui_enable_raw(void) {
    install_handlers();
    if (raw_enabled) return 0;
    if (tcgetattr(0, &saved_termios) < 0) return -1;
    struct termios raw = saved_termios;
    raw.c_iflag &= ~(tcflag_t)(BRKINT | ICRNL | INPCK | ISTRIP | IXON);
    raw.c_cflag |= CS8;
    raw.c_lflag &= ~(tcflag_t)(ECHO | ICANON | IEXTEN | ISIG);
    raw.c_cc[VMIN] = 1;
    raw.c_cc[VTIME] = 0;
    if (tcsetattr(0, TCSAFLUSH, &raw) < 0) return -1;
    raw_enabled = 1;
    return 0;
}

// Leaves raw mode. 0, or -1 with errno.
int32_t tui_disable_raw(void) {
    if (!raw_enabled) return 0;
    raw_enabled = 0;
    return tcsetattr(0, TCSAFLUSH, &saved_termios);
}

// Restores the terminal now (raw mode and the restore sequence).
void tui_restore(void) {
    restore_terminal();
    restore_length = 0;
}

// The terminal's size as (columns << 32) | rows; 0 if unknown.
int64_t tui_size(void) {
    struct winsize ws;
    if (ioctl(1, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) {
        return ((int64_t)ws.ws_col << 32) | (int64_t)ws.ws_row;
    }
    return 0;
}

// Reads up to `count` bytes of stdin, waiting at most `timeout_ms`
// (negative waits forever). Returns the bytes read, 0 on timeout or a
// signal, -1 with errno set, or -2 at end of input.
int64_t tui_read(unsigned char *bytes, int64_t count, int64_t timeout_ms) {
    struct pollfd fd = { .fd = 0, .events = POLLIN, .revents = 0 };
    int ready = poll(&fd, 1, (int)timeout_ms);
    if (ready < 0) return errno == EINTR ? 0 : -1;
    if (ready == 0) return 0;
    ssize_t n = read(0, bytes, (size_t)count);
    if (n < 0) return errno == EINTR || errno == EAGAIN ? 0 : -1;
    if (n == 0) return -2;
    return n;
}

// 1 if the terminal was resized since the last call, else 0.
int32_t tui_take_resized(void) {
    if (!resized) return 0;
    resized = 0;
    return 1;
}
