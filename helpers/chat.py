#!/usr/bin/env python3
"""Chat with an Ollama model in a terminal, showing only plain text.

wezterm-ollama opens chats with this instead of `ollama run`, which writes
model output straight to the terminal. Model output is untrusted: a model (or
anything between a remote OLLAMA_HOST and you) can emit OSC 52 to set the
clipboard, OSC 8 links with a misleading target, OSC 0/2 title changes, a
bracketed-paste end marker, cursor movement or device queries whose answers
the terminal types back in. WezTerm has no setting to refuse these per pane,
so every byte from the server goes through Sanitizer, which removes all
escape sequences and control characters and keeps the text.

Standard library only (Python 3.8+). Streams from /api/chat; Ctrl-C stops a
reply, Ctrl-D or /bye exits, and \"\"\" starts and ends a multi-line message,
as in `ollama run`.
"""

import argparse
import json
import os
import sys
import urllib.error
import urllib.request

try:
    import readline  # noqa: F401  (line editing and history for input())
except ImportError:  # Windows, or a Python built without it
    pass

DEFAULT_HOST = "http://127.0.0.1:11434"
MAX_LINE_BYTES = 1 << 20  # one streamed JSON object; Ollama sends a few hundred bytes
MAX_ERROR_BYTES = 64 * 1024

# Bidi embeddings, overrides and isolates: unterminated, they reorder the
# rest of the line, which can make shown text read differently from what it is.
BIDI_CONTROLS = frozenset(range(0x202A, 0x202F)) | frozenset(range(0x2066, 0x206A))

_GROUND, _ESCAPE, _CSI, _STRING, _STRING_ESCAPE = range(5)


class Sanitizer:
    """Strips terminal control sequences from text that arrives in pieces.

    Keeps printable characters, newlines and tabs. Drops every escape
    sequence (CSI, OSC, DCS, APC, PM, SOS, and two-character ones), the 8-bit
    C1 forms of them, all other C0/C1 controls and DEL, bidi controls, and
    lone surrogates (JSON can encode them; they are not text). The state
    carries across feed() calls, so a sequence split between two streamed
    chunks is still removed whole, and its payload is never shown.

    The output never contains ESC or any other control character except
    newline and tab, whatever the input, so nothing that reaches the terminal
    can start a sequence. A sequence that never ends is cut at the next
    newline: the text after it is shown as plain text, which is safe because
    its introducer was already dropped.
    """

    def __init__(self):
        self.state = _GROUND

    def feed(self, text):
        out = []
        append = out.append
        state = self.state
        for ch in text:
            code = ord(ch)
            if state == _STRING_ESCAPE:
                if ch == "\\":  # ESC \ is ST, the end of the string
                    state = _GROUND
                    continue
                state = _ESCAPE  # any other ESC starts a new sequence
            if state == _ESCAPE:
                if ch == "[":
                    state = _CSI
                    continue
                if ch in "]P^_X":  # OSC, DCS, PM, APC, SOS
                    state = _STRING
                    continue
                if 0x20 <= code <= 0x2F or code == 0x1B:
                    continue  # intermediate bytes, or ESC ESC
                state = _GROUND
                if 0x30 <= code <= 0x7E:
                    continue  # final byte of a two-character sequence
                # Anything else ends the sequence and is read as text below.
            elif state == _CSI:
                if 0x20 <= code <= 0x3F:
                    continue  # parameters and intermediates
                state = _GROUND
                if 0x40 <= code <= 0x7E:
                    continue  # final byte
            elif state == _STRING:
                if code in (0x07, 0x9C, 0x18, 0x1A):  # BEL, ST, CAN, SUB
                    state = _GROUND
                    continue
                if code == 0x1B:
                    state = _STRING_ESCAPE
                    continue
                if ch != "\n":
                    continue  # the payload
                state = _GROUND

            # Ground state.
            if code == 0x1B:
                state = _ESCAPE
            elif code == 0x9B:
                state = _CSI
            elif code in (0x90, 0x98, 0x9D, 0x9E, 0x9F):  # DCS, SOS, OSC, PM, APC
                state = _STRING
            elif ch == "\n" or ch == "\t":
                append(ch)
            elif code < 0x20 or 0x7F <= code <= 0x9F or code in BIDI_CONTROLS:
                pass
            elif 0xD800 <= code <= 0xDFFF:
                append("\ufffd")
            else:
                append(ch)
        self.state = state
        return "".join(out)


def sanitize(text):
    """Sanitizes one complete string (an error message, a model name)."""
    return Sanitizer().feed(text)


class ChatError(Exception):
    pass


class Style:
    """SGR styling for the client's own text, never for model text."""

    def __init__(self, enabled):
        self.enabled = enabled

    def dim(self, text):
        return "\x1b[2m" + text + "\x1b[0m" if self.enabled and text else text


def error_message(raw):
    """The "error" field of an Ollama error body, else the body itself."""
    text = raw.decode("utf-8", "replace")
    try:
        body = json.loads(text)
    except ValueError:
        return text.strip()
    if isinstance(body, dict) and isinstance(body.get("error"), str):
        return body["error"]
    return text.strip()


def read_lines(response):
    """Yields the streamed NDJSON lines, refusing absurdly long ones."""
    while True:
        line = response.readline(MAX_LINE_BYTES + 1)
        if not line:
            return
        if len(line) > MAX_LINE_BYTES:
            raise ChatError("the server sent an oversized response line")
        if line.strip():
            yield line


def stream_reply(host, model, messages, out, style, timeout):
    """Sends the conversation, streams the reply to `out`, returns its text."""
    body = json.dumps({"model": model, "messages": messages, "stream": True}).encode("utf-8")
    request = urllib.request.Request(
        host + "/api/chat",
        data=body,
        headers={"Content-Type": "application/json", "Accept": "application/x-ndjson"},
        method="POST",
    )
    try:
        response = urllib.request.urlopen(request, timeout=timeout)
    except urllib.error.HTTPError as err:
        with err:
            detail = error_message(err.read(MAX_ERROR_BYTES))
        if err.code == 404 and "not found" in detail:
            detail += " (pull it with: ollama pull " + model + ")"
        raise ChatError(detail or "HTTP %d" % err.code)
    except (urllib.error.URLError, OSError, ValueError) as err:
        reason = getattr(err, "reason", err)
        raise ChatError("cannot reach Ollama at %s: %s" % (host, reason))

    content_filter = Sanitizer()
    thinking_filter = Sanitizer()
    parts = []
    thinking = False
    with response:
        for line in read_lines(response):
            try:
                chunk = json.loads(line.decode("utf-8", "replace"))
            except ValueError:
                raise ChatError("the server sent something that is not JSON")
            if not isinstance(chunk, dict):
                continue
            if isinstance(chunk.get("error"), str):
                raise ChatError(chunk["error"])
            message = chunk.get("message")
            message = message if isinstance(message, dict) else {}
            thought = message.get("thinking")
            if isinstance(thought, str) and thought:
                if not thinking:
                    thinking = True
                    out.write(style.dim("Thinking...") + "\n")
                out.write(style.dim(thinking_filter.feed(thought)))
                out.flush()
            content = message.get("content")
            if isinstance(content, str) and content:
                if thinking:
                    thinking = False
                    out.write(style.dim("\n...done thinking.") + "\n\n")
                parts.append(content)
                out.write(content_filter.feed(content))
                out.flush()
            if chunk.get("done") is True:
                break
    out.write("\n\n")
    out.flush()
    return "".join(parts)


def read_message(prompt_in):
    """One message: a line, or the lines between triple quotes."""
    line = prompt_in(">>> ")
    stripped = line.lstrip()
    if not stripped.startswith('"""'):
        return line
    rest = stripped[3:]
    lines = []
    while not rest.rstrip().endswith('"""'):
        lines.append(rest)
        rest = prompt_in("... ")
    lines.append(rest.rstrip()[:-3])
    return "\n".join(lines).strip("\n")


HELP = """Available commands:
  /clear    Forget the conversation so far
  /bye      Exit (or press Ctrl-D)
  /?        Show this help

Start and end a message with \"\"\" to write several lines.
Ctrl-C stops a reply; the model's output is shown as plain text only."""


def chat(host, model, out=None, prompt_in=input, style=None, timeout=300.0):
    out = out or sys.stdout
    style = style or Style(False)
    messages = []
    out.write(style.dim("%s on %s. /? for help, Ctrl-D or /bye to exit." % (sanitize(model), sanitize(host))) + "\n")
    out.flush()
    while True:
        try:
            text = read_message(prompt_in)
        except KeyboardInterrupt:
            out.write("\nUse Ctrl-D or /bye to exit.\n")
            continue
        except EOFError:
            out.write("\n")
            return 0
        command = text.strip()
        if not command:
            continue
        if command.startswith("/") and "\n" not in command:
            name = command.split()[0]
            if name in ("/bye", "/exit"):
                return 0
            if name == "/clear":
                messages = []
                out.write("Cleared session context.\n")
            elif name in ("/?", "/help"):
                out.write(HELP + "\n")
            else:
                out.write("Unknown command '%s'. Type /? for help.\n" % sanitize(name))
            continue
        messages.append({"role": "user", "content": text})
        try:
            reply = stream_reply(host, model, messages, out, style, timeout)
        except KeyboardInterrupt:
            messages.pop()
            out.write("\n^C\n\n")
            out.flush()
            continue
        except ChatError as err:
            messages.pop()
            out.write("\nError: " + sanitize(str(err)) + "\n\n")
            out.flush()
            continue
        messages.append({"role": "assistant", "content": reply})


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--host", default=None,
                        help="Ollama base URL (default: OLLAMA_HOST, else " + DEFAULT_HOST + ")")
    parser.add_argument("--timeout", type=float, default=300.0,
                        help="seconds to wait for the server to connect or send more (default 300)")
    parser.add_argument("model")
    args = parser.parse_args(argv)

    host = (args.host or os.environ.get("OLLAMA_HOST") or DEFAULT_HOST).rstrip("/")
    if not host.startswith(("http://", "https://")):
        host = "http://" + host
    # Text the terminal cannot take as UTF-8 becomes U+FFFD, not an exception.
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="replace")
    style = Style(sys.stdout.isatty() and not os.environ.get("NO_COLOR"))
    return chat(host, args.model, sys.stdout, input, style, args.timeout)


if __name__ == "__main__":
    sys.exit(main())
