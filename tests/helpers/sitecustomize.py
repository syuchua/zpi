"""Test-environment site hook: avoid slow reverse-DNS lookup in HTTPServer.server_bind().

Python's stdlib http.server.HTTPServer.server_bind() calls socket.getfqdn(host),
which stalls ~35 seconds per loopback server on macOS GitHub Actions runners
waiting for reverse DNS. Assigning the bound host directly preserves loopback
test semantics without DNS stalls.
"""

import http.server
import socketserver


def _fast_server_bind(self):
    socketserver.TCPServer.server_bind(self)
    host, port = self.server_address[:2]
    self.server_name = host or "127.0.0.1"
    self.server_port = port


http.server.HTTPServer.server_bind = _fast_server_bind
