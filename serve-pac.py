#!/usr/bin/env python3
"""Serve proxy-custom.pac on LAN with the MIME type clients require.

Usage:  python serve-pac.py [port]     (default port 8080)
Then set the PAC URL to:  http://<this-pc-ip>:8080/proxy-custom.pac
"""
import functools
import http.server
import socketserver
import sys

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8080
DIRECTORY = "."


class PacHandler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=DIRECTORY, **kwargs)

    def guess_type(self, path):
        # PAC must be served as application/x-ns-proxy-autoconfig, otherwise
        # iOS/Safari and Chrome treat the file as a download.
        if path.endswith(".pac"):
            return "application/x-ns-proxy-autoconfig"
        return super().guess_type(path)

    def end_headers(self):
        # Pick up PAC edits immediately without waiting for cache expiry.
        self.send_header("Cache-Control", "no-store, no-cache, must-revalidate")
        self.send_header("Pragma", "no-cache")
        super().end_headers()

    def log_message(self, fmt, *args):
        sys.stderr.write("PAC %s - %s\n" % (self.address_string(), fmt % args))


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


if __name__ == "__main__":
    with Server(("0.0.0.0", PORT), PacHandler) as httpd:
        print("PAC server on 0.0.0.0:%d" % PORT)
        print("PAC URL: http://<LAN-IP>:%d/proxy-custom.pac" % PORT)
        httpd.serve_forever()
