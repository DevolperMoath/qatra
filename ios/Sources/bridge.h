#pragma once
/// Called with progress lines for a job.
typedef void (*qt_event_cb)(const char *job, const char *line);
/// Runs JavaScript and returns what it logged (malloc'd). A result starting with "!" is an error.
typedef char *(*qt_js_cb)(const char *code);
/// Starts Python. Returns NULL on success, or a malloc'd error message.
char *qt_start(const char *home, const char *code_dir, qt_event_cb on_event, qt_js_cb run_js);
/// Calls engine.<func>(json) and returns its JSON reply (malloc'd). Safe from any thread.
char *qt_call(const char *func, const char *json);
