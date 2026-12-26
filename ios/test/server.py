"""Serves the small sample video the build tests download."""
import functools
import http.server
import os
import socketserver


class Server(http.server.ThreadingHTTPServer):
    def server_bind(self):
        # HTTPServer looks up the machine's full name here, which can hang for a minute on a Mac
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


H = functools.partial(http.server.SimpleHTTPRequestHandler, directory=os.path.dirname(os.path.abspath(__file__)))
Server(('127.0.0.1', 8123), H).serve_forever()
