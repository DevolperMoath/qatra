#ifdef __APPLE__
#include <Python/Python.h>
#else
#include <Python.h>
#endif
#include <stdlib.h>
#include <string.h>
#include "bridge.h"

static qt_event_cb g_event;
static qt_js_cb g_js;

static PyObject *m_emit(PyObject *self, PyObject *args) {
    const char *job, *line;
    if (!PyArg_ParseTuple(args, "ss", &job, &line)) return NULL;
    Py_BEGIN_ALLOW_THREADS
    g_event(job, line);
    Py_END_ALLOW_THREADS
    Py_RETURN_NONE;
}

static PyObject *m_js(PyObject *self, PyObject *args) {
    const char *code; char *out;
    if (!PyArg_ParseTuple(args, "s", &code)) return NULL;
    Py_BEGIN_ALLOW_THREADS
    out = g_js(code);
    Py_END_ALLOW_THREADS
    if (!out) { PyErr_SetString(PyExc_RuntimeError, "JavaScript returned nothing"); return NULL; }
    PyObject *r = NULL;
    if (out[0] == '!') PyErr_SetString(PyExc_RuntimeError, out + 1);
    else r = PyUnicode_DecodeUTF8(out, (Py_ssize_t)strlen(out), "replace");
    free(out);
    return r;
}

static PyMethodDef methods[] = {
    {"emit", m_emit, METH_VARARGS, NULL}, {"js", m_js, METH_VARARGS, NULL}, {NULL, NULL, 0, NULL}};
static struct PyModuleDef module = {PyModuleDef_HEAD_INIT, "_qatra", NULL, -1, methods, NULL, NULL, NULL, NULL};
static PyObject *init_module(void) { return PyModule_Create(&module); }

char *qt_start(const char *home, const char *code_dir, qt_event_cb on_event, qt_js_cb run_js) {
    g_event = on_event; g_js = run_js;
    PyImport_AppendInittab("_qatra", init_module);

    PyPreConfig pre;
    PyPreConfig_InitIsolatedConfig(&pre);
    pre.utf8_mode = 1;
    PyStatus st = Py_PreInitialize(&pre);
    PyConfig cfg;
    PyConfig_InitIsolatedConfig(&cfg);
    cfg.write_bytecode = 0;
    cfg.install_signal_handlers = 0;
    if (!PyStatus_Exception(st) && home) st = PyConfig_SetBytesString(&cfg, &cfg.home, home);
    if (!PyStatus_Exception(st)) st = Py_InitializeFromConfig(&cfg);
    PyConfig_Clear(&cfg);
    if (PyStatus_Exception(st)) return strdup(st.err_msg ? st.err_msg : "Python did not start");

    PyObject *path = PySys_GetObject("path"), *dir = PyUnicode_DecodeFSDefault(code_dir);
    if (path && dir) PyList_Insert(path, 0, dir);
    Py_XDECREF(dir);
    PyEval_SaveThread();   // from here on every call takes the GIL itself
    return NULL;
}

char *qt_call(const char *func, const char *json) {
    PyGILState_STATE g = PyGILState_Ensure();
    char *out = NULL;
    PyObject *mod = PyImport_ImportModule("engine");
    PyObject *r = mod ? PyObject_CallMethod(mod, "dispatch", "ss", func, json) : NULL;
    if (r) { const char *s = PyUnicode_AsUTF8(r); if (s) out = strdup(s); }
    if (!out) {
        PyErr_Print();
        out = strdup("{\"error\":\"ERROR: engine failed\"}");
    }
    Py_XDECREF(r); Py_XDECREF(mod);
    PyGILState_Release(g);
    return out;
}
