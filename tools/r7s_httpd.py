#!/usr/bin/env python3
"""A tiny static file server for the R7s to fetch files from.

Why not `python3 -m http.server`
--------------------------------
Its listen backlog is **5** (``socketserver.TCPServer.request_queue_size``)
and it cannot be changed from the command line.  The device fetches a
**burst** of files at once (the installer asks for 12 in parallel), and when
the backlog overflows the kernel completes the connection but the application
never accepts it -- the device's wget then prints::

    wget: no response from server

and the file never lands.  Measured on the real device (2026-12-07): **10 of
24** files were silently lost this way; the installer then reported "the
device did not finish the downloads" even though most of the batch was
already on the device.

So: the same server with a backlog that matches the burst, and a request log
on stderr so a failure can be read instead of guessed.

Usage
-----
    python3 tools/r7s_httpd.py <port> <directory>
"""

import sys
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

# The device asks for at most a dozen files at once; 64 leaves room for
# retries and for the kernel's own queue.
BACKLOG = 64


class Server(ThreadingHTTPServer):
    request_queue_size = BACKLOG
    allow_reuse_address = True


class Handler(SimpleHTTPRequestHandler):
    def log_message(self, fmt, *args):
        # One line per request, on stderr: the installer redirects stdout
        # away, and a failed download has to be readable.
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))
        sys.stderr.flush()


def main():
    if len(sys.argv) < 3:
        sys.exit("usage: r7s_httpd.py <port> <directory>")
    port = int(sys.argv[1])
    directory = sys.argv[2]

    def handler(*a, **kw):
        return Handler(*a, directory=directory, **kw)

    Server(("0.0.0.0", port), handler).serve_forever()


if __name__ == "__main__":
    main()
