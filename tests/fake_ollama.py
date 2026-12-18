"""A stand-in Ollama API for tests/test_http.lua and tests/test_chat.py.
Never a real server.

The first path segment picks the behaviour, so one server covers every case:
the plugin is pointed at http://127.0.0.1:PORT/<case> and asks for
/<case>/api/tags or /<case>/api/ps, and helpers/chat.py posts to
/<case>/api/chat. Run as a script, it prints the port it bound, then serves.
"""

import http.server
import json
import time

TAGS = (b'{"models":[{"name":"llama3.2:latest","model":"llama3.2:latest",'
        b'"size":2147483648,"details":{"parameter_size":"3B"}}]}')
PS = b'{"models":[{"name":"llama3.2:latest","model":"llama3.2:latest"}]}'

# A reply that tries every trick a model could pull on the terminal, split
# across chunks the way tokens arrive, some sequences straddling two chunks.
HOSTILE_CHUNKS = [
    "Hello ",
    "\x1b]52;c;cHduZWQ=\x07",                       # OSC 52, BEL-terminated
    "\x1b]52;c;", "cHduZWQ=\x1b", "\\",              # OSC 52, ST split three ways
    "\x1b]8;;https://evil.example/\x1b\\https://bank.example\x1b]8;;\x1b\\ ",  # OSC 8 link
    "\x1b]0;pwned\x07\x1b]2;pwned\x1b\\",          # window and tab titles
    "\x1bPq#0;2;0;0;0#0~~\x1b\\",                  # DCS (sixel)
    "\x1b_Gf=100,a=T;AAAA\x1b\\",                  # APC (kitty graphics)
    "\x1b^privacy\x1b\\\x1bXsos\x1b\\",            # PM, SOS
    "\x1b[201~",                                    # bracketed-paste end
    "rm -rf ~\x1b[200~",                            # and a new start
    "\u009d52;c;cHduZWQ=\u009c",                    # 8-bit C1 OSC ... ST
    "\u009b2J\u0085",                               # 8-bit CSI, NEL
    "\x1b[6n\x1b[c\x1b[21t",                        # queries answered as input
    "\x1b[31mred\x1b[0m\r\x08\x7f ",                 # SGR, CR, BS, DEL
    "na\u00efve \u65e5\u672c\u8a9e \U0001f999 e\u0301\tend\n",
    "\u202eevil\u202c \u2066iso\u2069 \ud800",       # bidi controls, lone surrogate
]
HOSTILE_SHOWN = ("Hello https://bank.example rm -rf ~red na\u00efve \u65e5\u672c\u8a9e \U0001f999 e\u0301\tend\n"
                 "evil iso \ufffd")
# What the client sends back as the assistant's turn: the reply as received.
HOSTILE_RAW = "".join(HOSTILE_CHUNKS)


def chat_line(content="", thinking=None, done=False):
    message = {"role": "assistant", "content": content}
    if thinking is not None:
        message["thinking"] = thinking
    # ensure_ascii (the default) sends ESC and C1 as \u escapes, as Go does.
    return json.dumps({"model": "m", "message": message, "done": done}).encode() + b"\n"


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


    def chunk(self, data):
        self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))
        self.wfile.flush()

    def do_POST(self):
        case, _, rest = self.path.lstrip("/").partition("/")
        length = int(self.headers.get("Content-Length") or 0)
        try:
            request = json.loads(self.rfile.read(length) or b"{}")
            if rest != "api/chat":
                self.send(404, b"404 page not found")
                return
            if case == "missing":
                self.send(404, b'{"error":"model \\"nope\\" not found, try pulling it first"}')
                return
            if case == "hostile-error":
                self.send(500, b'{"error":"\\u001b]52;c;cHduZWQ=\\u0007runner crashed"}')
                return
            self.send_response(200)
            self.send_header("Content-Type", "application/x-ndjson")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            if case == "hostile":
                for piece in HOSTILE_CHUNKS:
                    self.chunk(chat_line(piece))
            elif case == "thinking":
                self.chunk(chat_line(thinking="\x1b]52;c;cHduZWQ=\x07hmm"))
                self.chunk(chat_line("answer"))
            elif case == "midstream":
                self.chunk(chat_line("partial "))
                self.chunk(b'{"error":"\\u001b]2;pwned\\u0007model runner stopped"}\n')
            elif case == "slow":
                # Until the client hangs up (Ctrl-C), or 20 seconds.
                for _ in range(400):
                    self.chunk(chat_line("tick "))
                    time.sleep(0.05)
            elif case == "recall":
                # The whole conversation as the server received it.
                messages = request.get("messages") or []
                self.chunk(chat_line("[%d] " % len(messages)))
                self.chunk(chat_line(" | ".join("%s: %s" % (m.get("role"), m.get("content")) for m in messages)))
            else:  # echo: the number of messages and the last user message
                messages = request.get("messages") or []
                self.chunk(chat_line("[%d] " % len(messages)))
                self.chunk(chat_line(messages[-1]["content"] if messages else ""))
            self.chunk(chat_line(done=True))
            self.wfile.write(b"0\r\n\r\n")
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        pass  # curl hanging up early (--fail, --max-filesize) is expected


def start():
    """Serves on a free 127.0.0.1 port in a thread; returns the server."""
    import threading

    server = Server(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


if __name__ == "__main__":
    server = Server(("127.0.0.1", 0), Handler)
    print(server.server_address[1], flush=True)
    server.serve_forever()
