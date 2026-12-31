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

With --sessions-dir, the conversation is saved after every message as one
JSON file per chat, private to the user, and --resume ID opens one again with
its history. What is saved is the sanitized text. A session file is read as
untrusted input all the same: anyone can edit one or drop one in, so loading
checks its size, type and shape and sanitizes every string before it is shown
or listed. --list-sessions and --delete-session serve the plugin's picker.
"""

import argparse
import binascii
import json
import os
import re
import signal
import stat
import sys
import time
import urllib.error
import urllib.request

try:
    import readline  # noqa: F401  (line editing and history for input())
except ImportError:  # Windows, or a Python built without it
    pass

DEFAULT_HOST = "http://127.0.0.1:11434"
MAX_LINE_BYTES = 1 << 20  # one streamed JSON object; Ollama sends a few hundred bytes
MAX_ERROR_BYTES = 64 * 1024

SESSION_FORMAT = "wezterm-ollama-session"
SESSION_VERSION = 1
# The whole file name, less ".json": UTC start time and eight random hex
# digits. Nothing else is ever opened, listed or deleted, so an id cannot
# name a file outside the sessions directory or one this client did not write.
SESSION_ID = re.compile(r"\A[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}\Z")
SESSION_TMP = re.compile(r"\A\.[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}\.json\.[0-9a-f]{8}\.tmp\Z")
MAX_SESSION_BYTES = 2 * 1024 * 1024  # one saved chat; far more text than a local model's context
MAX_JSON_DEPTH = 32  # a session file has depth 3 (root -> messages -> entry)
DEFAULT_MAX_SESSIONS = 50  # the newest are kept, so at most about 100 MiB
MAX_SESSIONS_LIMIT = 1000
MAX_DIR_ENTRIES = 10000  # directory entries looked at when listing
LIST_SPARE_FILES = 64  # unusable files a listing reads past before it stops
MAX_MODEL_CHARS = 255
TITLE_CHARS = 60
TITLE_SCAN_CHARS = 4096
STALE_TMP_SECONDS = 3600

# Bidi embeddings, overrides and isolates: unterminated, they reorder the
# rest of the line, which can make shown text read differently from what it is.
BIDI_CONTROLS = frozenset(range(0x202A, 0x202F)) | frozenset(range(0x2066, 0x206A))

_GROUND, _ESCAPE, _CSI, _STRING, _STRING_ESCAPE = range(5)

# Every character the ground state does not pass through unchanged. Text with
# none of them (nearly all text) is returned as it is, without the loop.
_SPECIAL = re.compile("[\x00-\x08\x0b-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069\ud800-\udfff]")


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
        if self.state == _GROUND and not _SPECIAL.search(text):
            return text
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


class SessionError(Exception):
    pass


def valid_model(name):
    """A model name that can be shown and passed along as it is."""
    return (isinstance(name, str) and 0 < len(name) <= MAX_MODEL_CHARS and not name.startswith("-")
            and name == name.strip() and "\n" not in name and "\t" not in name and sanitize(name) == name)


def utc_stamp(pattern="%Y-%m-%dT%H:%M:%SZ"):
    return time.strftime(pattern, time.gmtime())


def local_time(seconds):
    try:
        return time.strftime("%Y-%m-%d %H:%M", time.localtime(seconds))
    except (OverflowError, ValueError, OSError):
        return ""


def session_title(text):
    """The first line with anything on it, on one line and short. `text` is sanitized."""
    for line in text.splitlines():
        words = " ".join(line.split())
        if words:
            return words if len(words) <= TITLE_CHARS else words[:TITLE_CHARS - 1].rstrip() + "…"
    return ""


def _small_int(digits):
    # A session holds one number, its version. A long run of digits would
    # only cost time to convert.
    return int(digits) if len(digits) <= 9 else -1


def read_session_file(path):
    """The bytes of a regular file no larger than a session may be."""
    if os.path.islink(path):
        raise SessionError("it is a link, not a file")
    # O_NOFOLLOW: not through a link swapped in after the check. O_NONBLOCK:
    # opening a FIFO someone left there returns instead of waiting for a writer.
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_BINARY", 0)
    try:
        fd = os.open(path, flags)
    except OSError as err:
        raise SessionError(err.strerror or "it cannot be opened")
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise SessionError("it is not a regular file")
        if info.st_size > MAX_SESSION_BYTES:
            raise SessionError("it is larger than a saved session can be")
        pieces = []
        left = MAX_SESSION_BYTES + 1
        while left > 0:
            piece = os.read(fd, min(left, 1 << 16))
            if not piece:
                break
            pieces.append(piece)
            left -= len(piece)
        if left <= 0:
            raise SessionError("it is larger than a saved session can be")
        return b"".join(pieces), info.st_mtime
    except OSError as err:
        raise SessionError(err.strerror or "it cannot be read")
    finally:
        os.close(fd)


# Matches JSON strings (to skip brackets inside them) and structural brackets.
_JSON_STRUCT = re.compile(r'"[^"\\]*(?:\\.[^"\\]*)*"|[\[\]{}]', re.DOTALL)


def _exceeds_json_depth(text, limit=MAX_JSON_DEPTH):
    depth = 0
    for match in _JSON_STRUCT.finditer(text):
        token = match.group(0)
        if token == "[" or token == "{":
            depth += 1
            if depth > limit:
                return True
        elif token == "]" or token == "}":
            depth -= 1
            if depth < 0:
                return False
    return False


def decode_session(data):
    """Checks the shape of a session file.

    Returns (model, created, messages, skipped): `messages` are the entries
    that are a user or assistant turn with text, their content NOT yet
    sanitized; `skipped` counts the entries that were anything else.
    """
    text = data.decode("utf-8", "replace")
    if _exceeds_json_depth(text):
        raise SessionError("it is not valid JSON")
    try:
        document = json.loads(text, parse_int=_small_int,
                              parse_float=lambda digits: 0.0)
    except (ValueError, RecursionError, MemoryError):
        raise SessionError("it is not valid JSON")
    if not isinstance(document, dict) or document.get("format") != SESSION_FORMAT:
        raise SessionError("it is not a wezterm-ollama session")
    version = document.get("version")
    if type(version) is not int or version != SESSION_VERSION:
        raise SessionError("it is in a format this version cannot read")
    model = document.get("model")
    if not valid_model(model):
        raise SessionError("its model name is not usable")
    entries = document.get("messages")
    if not isinstance(entries, list):
        raise SessionError("it has no list of messages")
    created = document.get("created")
    if not isinstance(created, str) or not re.match(r"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\Z", created):
        created = ""
    messages = []
    for entry in entries:
        if (isinstance(entry, dict) and entry.get("role") in ("user", "assistant")
                and isinstance(entry.get("content"), str)):
            messages.append({"role": entry["role"], "content": entry["content"]})
    return model, created, messages, len(entries) - len(messages)


def encode_session(model, created, messages):
    """The file for a session, and whether its oldest turns had to be left out."""
    if not valid_model(model):
        raise SessionError("the model name cannot be saved")
    kept = list(messages)
    while True:
        document = {
            "format": SESSION_FORMAT,
            "version": SESSION_VERSION,
            "model": model,
            "created": created,
            "updated": utc_stamp(),
            "messages": kept,
        }
        # ensure_ascii: the file is plain ASCII whatever the text.
        data = json.dumps(document, ensure_ascii=True, indent=1).encode("ascii") + b"\n"
        if len(data) <= MAX_SESSION_BYTES:
            return data, len(kept) < len(messages)
        if len(kept) <= 2:
            raise SessionError("the last exchange is larger than a saved session can be")
        del kept[:max(2, len(kept) // 8 * 2)]  # whole exchanges, oldest first


class SessionStore:
    """The sessions directory: one <id>.json per chat, newest first."""

    def __init__(self, directory, max_sessions=DEFAULT_MAX_SESSIONS):
        self.directory = directory
        self.max_sessions = max(1, min(int(max_sessions), MAX_SESSIONS_LIMIT))

    def new_id(self):
        return utc_stamp("%Y%m%dT%H%M%SZ") + "-" + binascii.hexlify(os.urandom(4)).decode("ascii")

    def path(self, session_id):
        if not isinstance(session_id, str) or not SESSION_ID.match(session_id):
            raise SessionError("that is not a session id")
        return os.path.join(self.directory, session_id + ".json")

    def scan(self):
        """(mtime, id) of the session files, newest first, and stale temporary files."""
        found, stale = [], []
        try:
            entries = os.scandir(self.directory)
        except OSError:
            return found, stale
        now = time.time()
        with entries:
            for count, entry in enumerate(entries):
                if count >= MAX_DIR_ENTRIES:
                    break
                name = entry.name
                is_session = name.endswith(".json") and SESSION_ID.match(name[:-5])
                if not is_session and not SESSION_TMP.match(name):
                    continue
                try:
                    info = entry.stat(follow_symlinks=False)
                except OSError:
                    continue
                if not stat.S_ISREG(info.st_mode):
                    continue
                if is_session:
                    found.append((info.st_mtime, name[:-5]))
                elif now - info.st_mtime > STALE_TMP_SECONDS:
                    stale.append(entry.path)
        found.sort(reverse=True)
        return found, stale

    def list(self):
        """What the picker shows: the newest max_sessions sessions that load.

        Files that do not load are passed over, up to LIST_SPARE_FILES of
        them, so junk dropped in cannot make this read without end.
        """
        sessions = []
        for mtime, session_id in self.scan()[0][:self.max_sessions + LIST_SPARE_FILES]:
            if len(sessions) >= self.max_sessions:
                break
            try:
                data, _ = read_session_file(self.path(session_id))
                model, _, messages, _ = decode_session(data)
            except SessionError:
                continue
            title = ""
            for message in messages:
                if message["role"] == "user":
                    title = session_title(sanitize(message["content"][:TITLE_SCAN_CHARS]))
                    if title:
                        break
            if not messages:
                continue  # nothing to resume
            sessions.append({
                "id": session_id,
                "model": model,
                "title": title or "(no title)",
                "updated": local_time(mtime),
                "messages": len(messages),
            })
        return sessions

    def load(self, session_id):
        data, mtime = read_session_file(self.path(session_id))
        model, created, raw, skipped = decode_session(data)
        messages = []
        for message in raw:
            content = sanitize(message["content"])
            if content.strip():
                messages.append({"role": message["role"], "content": content})
            else:
                skipped += 1
        session = Session(self, model, session_id, created, messages)
        session.skipped = skipped
        session.when = local_time(mtime)
        # A chat that ended while a reply was on its way: the question is
        # shown, but not kept as context, like a reply stopped with Ctrl-C.
        while session.messages and session.messages[-1]["role"] == "user":
            if session.unanswered is None:
                session.unanswered = session.messages.pop()["content"]
            else:
                session.messages.pop()  # an earlier one in a row: left out
                session.skipped += 1
        return session

    def write(self, session_id, model, created, messages):
        """Replaces the session file in one step; returns True if it was trimmed."""
        path = self.path(session_id)
        data, trimmed = encode_session(model, created, messages)
        os.makedirs(self.directory, mode=0o700, exist_ok=True)
        temporary = os.path.join(self.directory, ".%s.json.%s.tmp" % (
            session_id, binascii.hexlify(os.urandom(4)).decode("ascii")))
        # 0600 from the start, and O_EXCL so it is a new file, not someone's link.
        fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
                     | getattr(os, "O_BINARY", 0), 0o600)
        try:
            with os.fdopen(fd, "wb") as handle:
                handle.write(data)
                handle.flush()
                try:
                    os.fsync(handle.fileno())
                except OSError:
                    pass
            os.replace(temporary, path)
        except BaseException:
            try:
                os.unlink(temporary)
            except OSError:
                pass
            raise
        return trimmed

    def delete(self, session_id):
        path = self.path(session_id)
        try:
            if not stat.S_ISREG(os.lstat(path).st_mode):
                raise SessionError("it is not a regular file")
            os.unlink(path)
        except FileNotFoundError:
            raise SessionError("there is no such session")
        except OSError as err:
            raise SessionError(err.strerror or "it cannot be deleted")

    def prune(self, keep=None):
        """Deletes all but the newest max_sessions sessions, and stale temporary files."""
        found, stale = self.scan()
        doomed = [self.path(session_id) for _, session_id in found[self.max_sessions:] if session_id != keep]
        for path in doomed + stale:
            try:
                os.unlink(path)
            except OSError:
                pass


class Session:
    """One chat being saved. Holds the sanitized copy of its messages."""

    def __init__(self, store, model, session_id=None, created=None, messages=None):
        self.store = store
        self.model = model
        self.id = session_id or store.new_id()
        self.on_disk = session_id is not None
        self.created = created or utc_stamp()
        self.messages = list(messages or [])
        self.skipped = 0
        self.unanswered = None
        self.when = ""
        self.problem = None

    def add(self, role, content):
        self.messages.append({"role": role, "content": sanitize(content)})

    def pop(self):
        if self.messages:
            self.messages.pop()

    def fresh(self):
        """A new, empty session for the same model; this one stays saved."""
        return Session(self.store, self.model)

    def save(self):
        """Writes the file. Returns a notice to show, when there is a new one."""
        notice = None
        try:
            if not self.messages:
                if self.on_disk:
                    self.on_disk = False
                    try:
                        self.store.delete(self.id)
                    except SessionError:
                        pass  # already gone
            else:
                if self.store.write(self.id, self.model, self.created, self.messages):
                    notice = "This chat is larger than a saved session can be; its oldest turns are no longer saved."
                if not self.on_disk:
                    self.on_disk = True
                    self.store.prune(keep=self.id)
        except SessionError as err:
            notice = "This chat is not being saved: %s." % err
        except OSError as err:
            notice = "This chat is not being saved: %s." % (err.strerror or err)
        if notice == self.problem:
            return None
        self.problem = notice
        return notice


def replay(session, out, style):
    """Shows a resumed session the way it looked, sanitized again on the way out."""
    out.write(style.dim("Resumed the chat%s, %d message%s." % (
        " from " + session.when if session.when else "", len(session.messages),
        "" if len(session.messages) == 1 else "s")) + "\n")
    if session.skipped:
        out.write(style.dim("%d entr%s in the saved file could not be used and %s left out." % (
            session.skipped, "y" if session.skipped == 1 else "ies",
            "was" if session.skipped == 1 else "were")) + "\n")
    out.write("\n")
    for message in session.messages:
        text = sanitize(message["content"])
        out.write((">>> " + text + "\n") if message["role"] == "user" else (text + "\n\n"))
    if session.unanswered:
        out.write(">>> " + sanitize(session.unanswered) + "\n")
        out.write(style.dim("No reply to this was saved. Send it again to ask.") + "\n\n")
    out.flush()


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
  /clear    Forget the conversation so far (a saved chat stays saved)
  /bye      Exit (or press Ctrl-D)
  /?        Show this help

Start and end a message with \"\"\" to write several lines.
Ctrl-C stops a reply; the model's output is shown as plain text only."""


def chat(host, model, out=None, prompt_in=input, style=None, timeout=300.0, session=None):
    """The chat loop. `session`, when given, is saved after every message."""
    out = out or sys.stdout
    style = style or Style(False)
    messages = []
    out.write(style.dim("%s on %s. /? for help, Ctrl-D or /bye to exit." % (sanitize(model), sanitize(host))) + "\n")
    if session is not None:
        out.write(style.dim("This chat is saved in %s." % sanitize(session.store.directory)) + "\n")
    if session is not None and (session.messages or session.unanswered):
        # The model gets what the file held, sanitized; the user sees the same.
        messages = [dict(message) for message in session.messages]
        replay(session, out, style)
    out.flush()

    def save():
        notice = session.save() if session is not None else None
        if notice:
            out.write(style.dim(sanitize(notice)) + "\n")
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
                if session is not None:
                    session = session.fresh()
                out.write("Cleared session context.\n")
            elif name in ("/?", "/help"):
                out.write(HELP + "\n")
            else:
                out.write("Unknown command '%s'. Type /? for help.\n" % sanitize(name))
            continue
        messages.append({"role": "user", "content": text})
        if session is not None:
            # Saved before the reply, so a tab closed mid-answer keeps the question.
            session.add("user", text)
            save()
        try:
            reply = stream_reply(host, model, messages, out, style, timeout)
        except (KeyboardInterrupt, ChatError) as err:
            messages.pop()
            if isinstance(err, ChatError):
                out.write("\nError: " + sanitize(str(err)) + "\n\n")
            else:
                out.write("\n^C\n\n")
            out.flush()
            if session is not None:
                session.pop()
                save()
            continue
        messages.append({"role": "assistant", "content": reply})
        if session is not None:
            session.add("assistant", reply)
            save()


def normalize_host(raw):
    """Normalize OLLAMA_HOST / --host matching Ollama CLI (envconfig.Host)."""
    value = (raw or "").strip().strip("'\"").strip()
    if not value:
        return DEFAULT_HOST

    match = re.match(r"^([A-Za-z][A-Za-z0-9+.-]*)://(.*)$", value)
    if match:
        scheme, rest = match.group(1).lower(), match.group(2)
        default_port = {"http": "80", "https": "443"}.get(scheme)
        if default_port is None:
            return value.rstrip("/")
        explicit_scheme = True
    else:
        scheme, rest = "http", value
        default_port = "11434"
        explicit_scheme = False

    delim = re.search(r"[/?#]", rest)
    if delim:
        hostport, path = rest[:delim.start()], rest[delim.start():]
    else:
        hostport, path = rest, ""

    userinfo = ""
    if "@" in hostport:
        userinfo, hostport = hostport.rsplit("@", 1)
        userinfo += "@"

    host = port = None
    if hostport.startswith("["):
        m = re.match(r"^\[+([^\[\]]*)\]+:([^\[\]]*\]*)$", hostport)
        if m:
            host, port = m.group(1), m.group(2)
        else:
            m = re.match(r"^\[+([^\[\]]*)\]+$", hostport)
            if m:
                host, port = m.group(1), ""
    else:
        m = re.match(r"^([^:\[\]]*):([^:\[\]]*)$", hostport)
        if m:
            host, port = m.group(1), m.group(2)

    if host is None:
        trimmed = hostport.strip("[]")
        if trimmed and (
            (trimmed.count(":") >= 2 and re.match(r"^[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*(?:%[A-Za-z0-9._~%-]+)?$", trimmed))
            or re.match(r"^\d+\.\d+\.\d+\.\d+$", trimmed)
        ):
            host = trimmed
        else:
            host = hostport
        port = ""

    if not host:
        host = "127.0.0.1"
    if host.count(":") >= 2:
        host = "[" + host + "]"

    if port:
        trimmed = port.lstrip("0") if re.match(r"\A[0-9]+\Z", port) else ""
        port_num = int(trimmed) if 0 < len(trimmed) <= 5 else 0
        port = str(port_num) if 1 <= port_num <= 65535 else default_port
    elif not explicit_scheme and host.count(":") != 1:
        port = default_port

    suffix = (":" + port) if port else ""
    return ("%s://%s%s%s%s" % (scheme, userinfo, host, suffix, path)).rstrip("/")


def main(argv=None):
    if signal.getsignal(signal.SIGINT) == signal.SIG_IGN:
        signal.signal(signal.SIGINT, signal.default_int_handler)
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--host", default=None,
                        help="Ollama base URL (default: OLLAMA_HOST, else " + DEFAULT_HOST + ")")
    parser.add_argument("--timeout", type=float, default=300.0,
                        help="seconds to wait for the server to connect or send more (default 300)")
    parser.add_argument("--sessions-dir", default=None,
                        help="save the chat in this directory, one JSON file per chat")
    parser.add_argument("--max-sessions", type=int, default=DEFAULT_MAX_SESSIONS,
                        help="saved chats to keep; older ones are deleted (default %d)" % DEFAULT_MAX_SESSIONS)
    parser.add_argument("--resume", metavar="ID", default=None,
                        help="continue the saved chat with this id (see --list-sessions)")
    parser.add_argument("--list-sessions", action="store_true",
                        help="print the saved chats as JSON, newest first, and exit")
    parser.add_argument("--delete-session", metavar="ID", default=None, help="delete a saved chat and exit")
    parser.add_argument("model", nargs="?", default=None,
                        help="the model to chat with (with --resume: instead of the saved chat's)")
    args = parser.parse_args(argv)
    if (args.resume or args.list_sessions or args.delete_session) and not args.sessions_dir:
        parser.error("--resume, --list-sessions and --delete-session need --sessions-dir")
    if args.model is None and not (args.resume or args.list_sessions or args.delete_session):
        parser.error("a model name is required")
    store = SessionStore(args.sessions_dir, args.max_sessions) if args.sessions_dir else None

    if args.list_sessions:
        # One line of ASCII JSON: nothing in it depends on the console's encoding.
        sys.stdout.write(json.dumps({"sessions": store.list()}, ensure_ascii=True) + "\n")
        return 0
    if args.delete_session:
        try:
            store.delete(args.delete_session)
        except SessionError as err:
            sys.stderr.write("cannot delete the session: %s\n" % err)
            return 1
        return 0

    host = normalize_host(args.host or os.environ.get("OLLAMA_HOST"))
    # Text the terminal cannot take as UTF-8 becomes U+FFFD, not an exception.
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="replace")
    style = Style(sys.stdout.isatty() and not os.environ.get("NO_COLOR"))
    session = None
    model = args.model
    if args.resume:
        try:
            session = store.load(args.resume)
        except SessionError as err:
            # A non-zero status keeps the WezTerm tab open to show this.
            sys.stdout.write("Error: cannot resume the saved chat: %s.\n" % sanitize(str(err)))
            return 1
        if model is None:
            model = session.model
        session.model = model
    elif store is not None:
        session = Session(store, model)
    return chat(host, model, sys.stdout, input, style, args.timeout, session)


if __name__ == "__main__":
    sys.exit(main())
