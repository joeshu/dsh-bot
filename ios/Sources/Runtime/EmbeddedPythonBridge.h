#ifndef DS_BOT_EMBEDDED_PYTHON_BRIDGE_H
#define DS_BOT_EMBEDDED_PYTHON_BRIDGE_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    char *output;
    char *error;
    int exit_code;
} DSBotPythonResult;

/** Returns 1 when DSBot was compiled with DSBOT_PYTHON_NATIVE_ENABLED=1 and Python.xcframework linked. */
int dsbot_python_runtime_available(void);

/**
 * Executes Python source code on the embedded CPython runtime with optional
 * session-scoped persistent REPL state, workspace cwd binding, and writable
 * pure-Python site-packages support.
 * Thread-safe (serialized via an internal mutex + CPython GIL).
 *
 * @param code              UTF-8 Python source code (non-empty, <= 64 KiB)
 * @param length            Byte length of code
 * @param timeout_ms        Hard execution timeout in milliseconds (e.g. 45000)
 * @param python_home       Path to Python.framework root (PEP 730 layout)
 * @param workspace_dir     Optional sandboxed workspace files/ directory (used as cwd + WORKSPACE env)
 * @param site_packages_dir Optional writable pure-Python site-packages directory added to sys.path
 * @param session_id        Optional session identifier for stateful REPL namespace reuse
 * @param stateful          Non-zero to persist globals per session_id (LRU capped at 3 sessions)
 * @param reset_state       Non-zero to clear any existing namespace for session_id before running
 */
DSBotPythonResult dsbot_execute_python_session(
    const char *code,
    size_t length,
    int timeout_ms,
    const char *python_home,
    const char *workspace_dir,
    const char *site_packages_dir,
    const char *session_id,
    int stateful,
    int reset_state
);

/** Backward-compatible stateless execution wrapper over dsbot_execute_python_session. */
DSBotPythonResult dsbot_execute_python(
    const char *code,
    size_t length,
    int timeout_ms,
    const char *python_home,
    const char *workspace_dir
);

/** Non-blocking best-effort GC relief hook for Jetsam memory pressure. */
void dsbot_python_gc(int clear_sessions);

/** Requests asynchronous KeyboardInterrupt cancellation of any active embedded Python execution. */
void dsbot_cancel_python_execution(void);

/** Frees heap buffers owned by DSBotPythonResult. */
void dsbot_free_python_result(DSBotPythonResult result);

#ifdef __cplusplus
}
#endif

#endif
