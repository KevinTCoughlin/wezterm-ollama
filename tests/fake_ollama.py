"""A stand-in Ollama API for tests/test_http.lua. Never a real server.

The first path segment picks the behaviour, so one server covers every case:
the plugin is pointed at http://127.0.0.1:PORT/<case> and asks for
/<case>/api/tags or /<case>/api/ps. Prints the port it bound, then serves.
"""

import http.server
import sys
import time

TAGS = (b'{"models":[{"name":"llama3.2:latest","model":"llama3.2:latest",'
        b'"size":2147483648,"details":{"parameter_size":"3B"}}]}')
PS = b'{"models":[{"name":"llama3.2:latest","model":"llama3.2:latest"}]}'


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def send(self, status, body):
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        case, _, rest = self.path.lstrip("/").partition("/")
        try:
            if case == "ok":
                self.send(200, TAGS if rest == "api/tags" else PS)
            elif case in ("brace{x}", "brace%7Bx%7D"):
                # Reached only when curl takes the URL literally (--globoff);
                # globbing would turn "{x}" into "x" and ask for /bracex.
                self.send(200, TAGS if rest == "api/tags" else PS)
            elif case == "error":
                self.send(500, b'{"error":"llama runner process has terminated"}')
            elif case == "error200":
                self.send(200, b'{"error":"unexpected server status"}')
            elif case == "ndjson":
                self.send(200, b'{"models":[]}\n{"done":true}\n')
            elif case == "truncated":
                self.send(200, b'{"models":[{"name":"llama3.2:lat')
            elif case == "notutf8":
                self.send(200, b'{"models":[{"name":"llama\xff\xfe:latest"}]}')
            elif case == "hang":
                time.sleep(5)
            elif case == "huge":
                # No Content-Length: the size is only known while reading.
                self.send_response(200)
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(b'{"models":[')
                for _ in range(64):
                    self.wfile.write(b" " * (1 << 20))
                self.close_connection = True
            else:
                self.send(404, b"404 page not found")
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        pass  # curl hanging up early (--fail, --max-filesize) is expected


server = Server(("127.0.0.1", 0), Handler)
print(server.server_address[1], flush=True)
server.serve_forever()
