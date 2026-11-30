#include "EmbeddedPythonBridge.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#if defined(DSBOT_PYTHON_NATIVE_ENABLED) && DSBOT_PYTHON_NATIVE_ENABLED == 1
#define PY_SSIZE_T_CLEAN
#include <Python/Python.h>
#endif

static pthread_mutex_t g_py_mutex = PTHREAD_MUTEX_INITIALIZER;
static atomic_int g_py_cancel_requested = 0;

int dsbot_python_runtime_available(void) {
#if defined(DSBOT_PYTHON_NATIVE_ENABLED) && DSBOT_PYTHON_NATIVE_ENABLED == 1
    return 1;
#else
    return 0;
#endif
}

void dsbot_free_python_result(DSBotPythonResult result) {
    free(result.output);
    free(result.error);
}

#if defined(DSBOT_PYTHON_NATIVE_ENABLED) && DSBOT_PYTHON_NATIVE_ENABLED == 1

static int g_py_initialized = 0;
static PyThreadState *g_py_main_tstate = NULL;
static atomic_ulong g_active_worker_tid = 0;

static const char *SANDBOX_RUNNER_PY =
    "import io, sys, traceback\n"
    "def __dsbot_run(code_str, max_chars=32000):\n"
    "    buf = io.StringIO()\n"
    "    old_out, old_err = sys.stdout, sys.stderr\n"
    "    sys.stdout = buf\n"
    "    sys.stderr = buf\n"
    "    # Isolated fresh namespace per invocation (matches python_exec contract)\n"
    "    ns = {'__name__': '__main__', '__builtins__': __builtins__}\n"
    "    err_text = ''\n"
    "    try:\n"
    "        compiled = compile(code_str, '<dsbot-python>', 'exec')\n"
    "        exec(compiled, ns, ns)\n"
    "    except KeyboardInterrupt:\n"
    "        err_text = 'Local Python execution was cancelled or timed out.'\n"
    "    except BaseException:\n"
    "        err_text = traceback.format_exc()\n"
    "    finally:\n"
    "        sys.stdout = old_out\n"
    "        sys.stderr = old_err\n"
    "    out = buf.getvalue()\n"
    "    if len(out) > max_chars:\n"
    "        out = out[:max_chars - 32] + '\\n[输出已截断至 32,000 字符]'\n"
    "    return (out, err_text)\n";

static int ensure_python_initialized_locked(const char *python_home, char **err_out) {
    if (g_py_initialized) return 0;
    if (!python_home || python_home[0] == '\0') {
        *err_out = strdup("Python.framework path is missing from app bundle.");
        return -1;
    }

    PyStatus status;
    PyConfig config;
    PyConfig_InitIsolatedConfig(&config);
    config.isolated = 1;
    config.use_environment = 0;
    // CRITICAL on iOS: never overwrite iSH SIGUSR2 or NodeMobile signal handlers.
    config.install_signal_handlers = 0;
    config.write_bytecode = 0;

    status = PyConfig_SetBytesString(&config, &config.home, python_home);
    if (PyStatus_Exception(status)) {
        *err_out = strdup(status.err_msg ? status.err_msg : "PyConfig_SetBytesString(home) failed");
        PyConfig_Clear(&config);
        return -1;
    }

    // Explicitly configure PEP 730 module_search_paths rather than relying on implicit getpath discovery:
    //   1) <python_home>/lib/python3.15
    //   2) <python_home>/lib/python3.15/lib-dynload
    size_t home_len = strlen(python_home);
    const char *stdlib_suffix = "/lib/python3.15";
    const char *dynload_suffix = "/lib/python3.15/lib-dynload";
    char *stdlib_path = (char *)malloc(home_len + strlen(stdlib_suffix) + 1);
    char *dynload_path = (char *)malloc(home_len + strlen(dynload_suffix) + 1);
    if (!stdlib_path || !dynload_path) {
        free(stdlib_path);
        free(dynload_path);
        PyConfig_Clear(&config);
        *err_out = strdup("Out of memory allocating Python module search paths.");
        return -1;
    }
    memcpy(stdlib_path, python_home, home_len);
    strcpy(stdlib_path + home_len, stdlib_suffix);
    memcpy(dynload_path, python_home, home_len);
    strcpy(dynload_path + home_len, dynload_suffix);

    config.module_search_paths_set = 1;
    wchar_t *w_stdlib = Py_DecodeLocale(stdlib_path, NULL);
    wchar_t *w_dynload = Py_DecodeLocale(dynload_path, NULL);
    free(stdlib_path);
    free(dynload_path);
    if (!w_stdlib || !w_dynload) {
        if (w_stdlib) PyMem_RawFree(w_stdlib);
        if (w_dynload) PyMem_RawFree(w_dynload);
        PyConfig_Clear(&config);
        *err_out = strdup("Failed to decode Python PEP 730 stdlib paths.");
        return -1;
    }
    status = PyWideStringList_Append(&config.module_search_paths, w_stdlib);
    if (!PyStatus_Exception(status)) {
        status = PyWideStringList_Append(&config.module_search_paths, w_dynload);
    }
    PyMem_RawFree(w_stdlib);
    PyMem_RawFree(w_dynload);
    if (PyStatus_Exception(status)) {
        *err_out = strdup(status.err_msg ? status.err_msg : "PyWideStringList_Append(module_search_paths) failed");
        PyConfig_Clear(&config);
        return -1;
    }

    status = Py_InitializeFromConfig(&config);
    PyConfig_Clear(&config);
    if (PyStatus_Exception(status)) {
        *err_out = strdup(status.err_msg ? status.err_msg : "Py_InitializeFromConfig failed");
        return -1;
    }

    // Install helper runner once into __main__
    if (PyRun_SimpleString(SANDBOX_RUNNER_PY) != 0) {
        *err_out = strdup("Failed to install embedded Python sandbox runner.");
        return -1;
    }

    // Release GIL from the initializing thread so worker threads can acquire cleanly
    g_py_main_tstate = PyEval_SaveThread();
    g_py_initialized = 1;
    return 0;
}

typedef struct {
    int timeout_ms;
    atomic_int done;
} WatchdogCtx;

static void *timeout_watchdog_thread(void *arg) {
    WatchdogCtx *w = (WatchdogCtx *)arg;
    int elapsed = 0;
    const int step_ms = 50;
    while (elapsed < w->timeout_ms) {
        if (atomic_load(&w->done)) return NULL;
        if (atomic_load(&g_py_cancel_requested)) break;
        struct timespec ts = { .tv_sec = 0, .tv_nsec = step_ms * 1000000L };
        nanosleep(&ts, NULL);
        elapsed += step_ms;
    }
    if (!atomic_load(&w->done)) {
        unsigned long tid = atomic_load(&g_active_worker_tid);
        if (tid != 0) {
            PyGILState_STATE gstate = PyGILState_Ensure();
            PyThreadState_SetAsyncExc(tid, PyExc_KeyboardInterrupt);
            PyGILState_Release(gstate);
        }
    }
    return NULL;
}

void dsbot_cancel_python_execution(void) {
    atomic_store(&g_py_cancel_requested, 1);
    unsigned long tid = atomic_load(&g_active_worker_tid);
    if (tid != 0 && g_py_initialized) {
        PyGILState_STATE gstate = PyGILState_Ensure();
        PyThreadState_SetAsyncExc(tid, PyExc_KeyboardInterrupt);
        PyGILState_Release(gstate);
    }
}

DSBotPythonResult dsbot_execute_python(
    const char *code,
    size_t length,
    int timeout_ms,
    const char *python_home,
    const char *workspace_dir
) {
    (void)workspace_dir;
    DSBotPythonResult result = {0};
    if (!code || length == 0 || length > 65536 || timeout_ms <= 0) {
        result.error = strdup("Python source must be non-empty and within 64 KiB.");
        result.exit_code = 2;
        return result;
    }

    pthread_mutex_lock(&g_py_mutex);
    atomic_store(&g_py_cancel_requested, 0);

    char *init_err = NULL;
    if (ensure_python_initialized_locked(python_home, &init_err) != 0) {
        pthread_mutex_unlock(&g_py_mutex);
        result.error = init_err ? init_err : strdup("Failed to initialize embedded Python.");
        result.exit_code = 1;
        return result;
    }

    WatchdogCtx watchdog = { .timeout_ms = timeout_ms, .done = 0 };
    pthread_t watchdog_tid;
    int watchdog_started = 0;

    PyGILState_STATE gstate = PyGILState_Ensure();
    PyThreadState *tstate = PyThreadState_Get();
    atomic_store(&g_active_worker_tid, tstate ? tstate->thread_id : 0);

    if (pthread_create(&watchdog_tid, NULL, timeout_watchdog_thread, &watchdog) == 0) {
        watchdog_started = 1;
    }

    PyObject *main_mod = PyImport_AddModule("__main__");
    PyObject *main_dict = main_mod ? PyModule_GetDict(main_mod) : NULL;
    PyObject *runner = main_dict ? PyDict_GetItemString(main_dict, "__dsbot_run") : NULL;
    if (!runner || !PyCallable_Check(runner)) {
        result.error = strdup("Embedded Python runner function unavailable.");
        result.exit_code = 1;
    } else {
        PyObject *py_code = PyUnicode_FromStringAndSize(code, (Py_ssize_t)length);
        if (!py_code) {
            PyErr_Clear();
            result.error = strdup("Invalid UTF-8 in Python source code.");
            result.exit_code = 2;
        } else {
            PyObject *ret = PyObject_CallFunctionObjArgs(runner, py_code, NULL);
            Py_DECREF(py_code);
            if (!ret) {
                PyErr_Clear();
                result.error = strdup("Embedded Python execution aborted unexpectedly.");
                result.exit_code = 1;
            } else if (PyTuple_Check(ret) && PyTuple_Size(ret) == 2) {
                const char *out_s = PyUnicode_AsUTF8(PyTuple_GetItem(ret, 0));
                const char *err_s = PyUnicode_AsUTF8(PyTuple_GetItem(ret, 1));
                if (out_s && out_s[0] != '\0') result.output = strdup(out_s);
                if (err_s && err_s[0] != '\0') {
                    result.error = strdup(err_s);
                    result.exit_code = 1;
                }
                Py_DECREF(ret);
            } else {
                Py_DECREF(ret);
                result.error = strdup("Unexpected return type from embedded Python runner.");
                result.exit_code = 1;
            }
        }
    }

    atomic_store(&g_active_worker_tid, 0);
    atomic_store(&watchdog.done, 1);
    PyGILState_Release(gstate);

    if (watchdog_started) {
        pthread_join(watchdog_tid, NULL);
    }

    pthread_mutex_unlock(&g_py_mutex);
    return result;
}

#else

void dsbot_cancel_python_execution(void) {
    atomic_store(&g_py_cancel_requested, 1);
}

DSBotPythonResult dsbot_execute_python(
    const char *code,
    size_t length,
    int timeout_ms,
    const char *python_home,
    const char *workspace_dir
) {
    (void)code; (void)length; (void)timeout_ms; (void)python_home; (void)workspace_dir;
    DSBotPythonResult result = {0};
    result.error = strdup(
        "Native Python.xcframework is not linked in this build (DSBOT_PYTHON_NATIVE_ENABLED=0). "
        "Run scripts/prepare-python-xcframework.py and build with DSBOT_PYTHON_NATIVE_ENABLED=1."
    );
    result.exit_code = 127;
    return result;
}

#endif
