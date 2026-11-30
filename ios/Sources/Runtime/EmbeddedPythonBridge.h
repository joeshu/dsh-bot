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
 * Executes Python source code in an isolated namespace on the embedded CPython runtime.
 * Thread-safe (serialized via an internal mutex + CPython GIL).
 *
 * @param code           UTF-8 Python source code (non-empty, <= 64 KiB)
 * @param length         Byte length of code
 * @param timeout_ms     Hard execution timeout in milliseconds (e.g. 45000)
 * @param python_home    Path to Python.framework root (PEP 730 layout: containing lib/python3.15/ and lib/python3.15/lib-dynload/)
 * @param workspace_dir  Optional sandboxed workspace files/ directory (currently unused; no host FS write by default)
 */
DSBotPythonResult dsbot_execute_python(
    const char *code,
    size_t length,
    int timeout_ms,
    const char *python_home,
    const char *workspace_dir
);

/** Requests asynchronous KeyboardInterrupt cancellation of any active embedded Python execution. */
void dsbot_cancel_python_execution(void);

/** Frees heap buffers owned by DSBotPythonResult. */
void dsbot_free_python_result(DSBotPythonResult result);

#ifdef __cplusplus
}
#endif

#endif
