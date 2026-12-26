"""Serves the small sample video the simulator test downloads."""
import functools
import http.server
import os
H = functools.partial(http.server.SimpleHTTPRequestHandler, directory=os.path.dirname(os.path.abspath(__file__)))
http.server.ThreadingHTTPServer(('127.0.0.1', 8123), H).serve_forever()
