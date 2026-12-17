"""Tests for helpers/chat.py, the chat client wezterm-ollama opens chats in.

Run with `python3 -m unittest discover -s tests -p test_chat.py` from the
repository root (`make chat`). Everything talks to tests/fake_ollama.py on
127.0.0.1; nothing reaches a real Ollama. TEST_SEED fixes the property tests.
"""

import io
import os
import random
import select
import socket
import subprocess
import sys
import time
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "helpers"))
sys.path.insert(0, os.path.join(ROOT, "tests"))

import chat  # noqa: E402
import fake_ollama  # noqa: E402

SCRIPT = os.path.join(ROOT, "helpers", "chat.py")
SEED = int(os.environ.get("TEST_SEED") or random.SystemRandom().randrange(1 << 30))

# What may reach the terminal from the model: text, newline and tab.
FORBIDDEN = (set(range(0x00, 0x20)) - {0x09, 0x0A}) | set(range(0x7F, 0xA0)) \
    | chat.BIDI_CONTROLS | set(range(0xD800, 0xE000))


def setUpModule():
    sys.stderr.write("TEST_SEED=%d\n" % SEED)


def unsafe_chars(text):
    return sorted({hex(ord(ch)) for ch in text if ord(ch) in FORBIDDEN})


class SanitizerTest(unittest.TestCase):
    def assertStrips(self, hostile, shown):
        self.assertEqual(chat.sanitize(hostile), shown, repr(hostile))

    def test_osc_52_clipboard(self):
        self.assertStrips("a\x1b]52;c;cHduZWQ=\x07b", "ab")
        self.assertStrips("a\x1b]52;c;cHduZWQ=\x1b\\b", "ab")
        self.assertStrips("a\x1b]52;p;?\x07b", "ab")  # query, primary selection

    def test_osc_8_hyperlink_shows_text_only(self):
        self.assertStrips("\x1b]8;id=1;https://evil.example/\x1b\\https://bank.example\x1b]8;;\x1b\\",
                          "https://bank.example")

    def test_osc_titles_and_others(self):
        self.assertStrips("\x1b]0;pwned\x07\x1b]2;pwned\x1b\\\x1b]1337;SetUserVar=a=Yg==\x07ok", "ok")
        self.assertStrips("\x1b]7;file://host/etc\x07\x1b]777;notify;hi;there\x07ok", "ok")

    def test_dcs_apc_pm_sos(self):
        self.assertStrips("a\x1bPq#0;2;0;0;0#0~~-\x1b\\b", "ab")
        self.assertStrips("a\x1bP+q544e\x1b\\b", "ab")  # XTGETTCAP
        self.assertStrips("a\x1b_Gf=100,a=T;AAAA\x1b\\b", "ab")
        self.assertStrips("a\x1b^pm\x1b\\b\x1bXsos\x1b\\c", "abc")

    def test_c1_forms(self):
        self.assertStrips("a\u009d52;c;cHduZWQ=\u009cb", "ab")  # OSC ... ST
        self.assertStrips("a\u009b2Jb", "ab")  # CSI
        self.assertStrips("a\u0090q\u009cb\u009fapc\u0007c\u009epm\u009cd\u0098sos\u009ce", "abcde")
        self.assertStrips("a\u0085b\u0084c\u008dd\u0080e\u009af", "abcdef")  # NEL, IND, RI, ...

    def test_bracketed_paste_markers(self):
        self.assertStrips("x\x1b[201~rm -rf ~\x1b[200~y", "xrm -rf ~y")
        self.assertStrips("\x1b[?2004l\x1b[?2004h", "")

    def test_csi_and_two_character_escapes(self):
        self.assertStrips("\x1b[6n\x1b[c\x1b[>c\x1b[21t\x1b[2J\x1b[H\x1b[3;5H\x1b[?1049h", "")
        self.assertStrips("\x1b[31mred\x1b[0m \x1b[38;2;1;2;3mrgb\x1b[m", "red rgb")
        self.assertStrips("\x1bc\x1b7\x1b8\x1b(0\x1b#8\x1b=ok", "ok")
        self.assertStrips("\x1b\x1b]52;c;x\x07ok", "ok")

    def test_c0_controls_and_del(self):
        self.assertStrips("a\rb\x08c\x7fd\x00e\x07f\x0bg\x0ch\x1ai", "abcdefghi")
        self.assertStrips("line\r\nnext\ttab", "line\nnext\ttab")

    def test_keeps_text(self):
        for text in ["na\u00efve caf\u00e9", "\u65e5\u672c\u8a9e\u306e\u30c6\u30ad\u30b9\u30c8", "\U0001f999 \U0001f469\u200d\U0001f4bb \U0001f1fa\U0001f1f8", "e\u0301 a\u0308",
                     "\u05e9\u05dc\u05d5\u05dd \u05e2\u05d5\u05dc\u05dd", "\u0645\u0631\u062d\u0628\u0627", "\u200e\u200f marks", "~!@#$%^&*()_+{}|:\"<>?[];',./`",
                     "```lua\nprint('hi')\n```\n", "\ufffd"]:
            self.assertStrips(text, text)

    def test_bidi_controls_and_surrogates(self):
        self.assertStrips("a\u202eb\u202cc\u2066d\u2069e\u202af\u202bg\u202dh\u2067i\u2068j", "abcdefghij")
        self.assertStrips("a\ud800b\udfffc", "a\ufffdb\ufffdc")

    def test_sequences_split_across_chunks(self):
        sanitizer = chat.Sanitizer()
        pieces = ["ok \x1b", "]52;c;", "cHdu", "ZWQ=\x1b", "\\", " \x1b[", "20", "1~", " \u009d", "8;;x\u009c", "done"]
        self.assertEqual("".join(sanitizer.feed(p) for p in pieces), "ok   done")

    def test_unterminated_string_ends_at_newline(self):
        self.assertStrips("a\x1b]52;c;cHduZWQ=\nvisible", "a\nvisible")
        self.assertStrips("a\x1bPq never ends", "a")

    def test_fake_server_reply(self):
        self.assertEqual(chat.sanitize(fake_ollama.HOSTILE_RAW), fake_ollama.HOSTILE_SHOWN)


class SanitizerPropertyTest(unittest.TestCase):
    """Seeded random input: print the seed so a failure can be replayed."""

    PIECES = ["\x1b", "\x1b[", "\x1b]", "\x1bP", "\x1b_", "\x1b^", "\x1bX", "\x1b\\", "\x07", "\x9c",
              "\x9b", "\x9d", "\x90", "\x9e", "\x9f", "\x98", "52;c;", "8;;", "201~", "200~", ";", "?", "\n",
              "\t", "\r", "\x18", "\x1a", "\x7f", "\x00", "\u202e", "\u2066", "\ud800", "a", "Z", "~", "[",
              "]", "\\", "\u00e9", "\u65e5", "\U0001f999", "\u0301", " "]

    def setUp(self):
        self.rng = random.Random(SEED)

    def random_text(self, pieces, count):
        return "".join(self.rng.choice(pieces) for _ in range(self.rng.randrange(count)))

    def random_split(self, text):
        cuts = sorted(self.rng.sample(range(len(text) + 1), min(len(text) + 1, self.rng.randrange(6))))
        return [text[a:b] for a, b in zip([0] + cuts, cuts + [len(text)])]

    def test_output_is_always_safe_and_chunking_does_not_matter(self):
        for iteration in range(3000):
            text = self.random_text(self.PIECES, 40)
            where = "seed %d, iteration %d, input %r" % (SEED, iteration, text)
            whole = chat.sanitize(text)
            self.assertEqual(unsafe_chars(whole), [], where)
            sanitizer = chat.Sanitizer()
            self.assertEqual("".join(sanitizer.feed(p) for p in self.random_split(text)), whole, where)
            self.assertEqual(chat.sanitize(whole), whole, where + " (idempotent)")
            # Arbitrary code points, too, not only the interesting ones.
            noise = "".join(chr(self.rng.randrange(0x110000)) for _ in range(self.rng.randrange(20)))
            self.assertEqual(unsafe_chars(chat.sanitize(noise)), [], "seed %d noise %r" % (SEED, noise))

    def test_plain_text_passes_unchanged(self):
        plain = [p for p in self.PIECES if not any(ord(c) in FORBIDDEN or c == "\x1b" for c in p)]
        for iteration in range(1000):
            text = self.random_text(plain, 40)
            self.assertEqual(chat.sanitize(text), text, "seed %d, iteration %d" % (SEED, iteration))


class FakeServerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = fake_ollama.start()
        cls.base = "http://127.0.0.1:%d" % cls.server.server_address[1]

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()


class ChatClientTest(FakeServerTest):
    """chat() in-process, with scripted input and the output captured."""

    def run_chat(self, case, inputs, model="m"):
        queue = list(inputs)

        def prompt_in(prompt):
            out.write(prompt)
            if not queue:
                raise EOFError
            item = queue.pop(0)
            if isinstance(item, BaseException):
                raise item
            out.write(item + "\n")
            return item

        out = io.StringIO()
        status = chat.chat(self.base + "/" + case, model, out, prompt_in, chat.Style(False), timeout=10)
        self.assertEqual(status, 0)
        return out.getvalue()

    def assertSafe(self, output):
        self.assertNotIn("\x1b", output)
        self.assertEqual(unsafe_chars(output), [])

    def test_hostile_reply_is_shown_as_text(self):
        output = self.run_chat("hostile", ["hi", "/bye"])
        self.assertIn(fake_ollama.HOSTILE_SHOWN, output)
        self.assertSafe(output)

    def test_history_multiline_and_clear(self):
        output = self.run_chat("echo", ["hi", '"""line one', "line two", '"""', '"""inline"""', "/clear", "again"])
        self.assertIn("[1] hi\n", output)
        self.assertIn("[3] line one\nline two\n", output)
        self.assertIn("[5] inline\n", output)
        self.assertIn("Cleared session context.", output)
        self.assertIn("[1] again\n", output)

    def test_commands(self):
        output = self.run_chat("echo", ["/?", "/etc/hosts", "  ", "/bye", "never sent"])
        self.assertIn("/clear", output)
        self.assertIn("Unknown command '/etc/hosts'", output)
        self.assertNotIn("never sent", output)

    def test_ctrl_c_at_prompt_and_eof(self):
        output = self.run_chat("echo", [KeyboardInterrupt(), "hi"])
        self.assertIn("Use Ctrl-D or /bye to exit.", output)
        self.assertIn("[1] hi", output)

    def test_errors_are_sanitized_and_drop_the_turn(self):
        output = self.run_chat("missing", ["hi"], model="nope")
        self.assertIn('Error: model "nope" not found, try pulling it first (pull it with: ollama pull nope)', output)
        output = self.run_chat("hostile-error", ["hi"])
        self.assertIn("Error: runner crashed", output)
        self.assertSafe(output)
        output = self.run_chat("midstream", ["hi"])
        self.assertIn("partial \nError: model runner stopped", output)
        self.assertSafe(output)

    def test_thinking_is_sanitized(self):
        output = self.run_chat("thinking", ["hi"])
        self.assertIn("Thinking...\nhmm", output)
        self.assertIn("answer", output)
        self.assertSafe(output)

    def test_unreachable_host(self):
        sock = socket.socket()
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
        sock.close()
        out = io.StringIO()
        inputs = ["hi"]

        def prompt_in(_):
            if not inputs:
                raise EOFError
            return inputs.pop()

        chat.chat("http://127.0.0.1:%d" % port, "m", out, prompt_in, chat.Style(False), timeout=5)
        self.assertIn("Error: cannot reach Ollama at http://127.0.0.1:%d" % port, out.getvalue())


def child_env():
    env = dict(os.environ)
    env.pop("OLLAMA_HOST", None)
    env.update(TERM="xterm-256color", LC_ALL="C.UTF-8", PYTHONIOENCODING="utf-8")
    return env


class ScriptTest(FakeServerTest):
    """helpers/chat.py as WezTerm runs it: python3 -I chat.py --host URL -- MODEL."""

    def test_piped_hostile_reply(self):
        result = subprocess.run(
            [sys.executable, "-I", SCRIPT, "--host", self.base + "/hostile/", "--", "m"],
            input="hi\n/bye\n".encode(), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            env=child_env(), timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        output = result.stdout.decode("utf-8")
        self.assertIn(fake_ollama.HOSTILE_SHOWN, output)
        self.assertNotIn("\x1b", output)  # not a TTY: no styling at all
        self.assertEqual(unsafe_chars(output), [])

    def test_host_from_environment(self):
        env = child_env()
        env["OLLAMA_HOST"] = self.base[len("http://"):] + "/echo"
        result = subprocess.run([sys.executable, "-I", SCRIPT, "m"], input=b"hi\n", stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=env, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(b"[1] hi", result.stdout)


@unittest.skipUnless(hasattr(os, "openpty") and sys.platform != "win32", "needs a POSIX pty")
class TerminalTest(unittest.TestCase):
    """In a real pty: Ctrl-C stops a streaming reply, and nothing dangerous reaches the terminal."""

    @classmethod
    def setUpClass(cls):
        # The server runs in its own process: forking for the pty while a
        # server thread runs in this one could deadlock the child.
        cls.server = subprocess.Popen([sys.executable, "-I", os.path.join(ROOT, "tests", "fake_ollama.py")],
                                      stdout=subprocess.PIPE)
        port = cls.server.stdout.readline().decode().strip()
        cls.base = "http://127.0.0.1:" + port

    @classmethod
    def tearDownClass(cls):
        cls.server.kill()
        cls.server.wait()
        cls.server.stdout.close()

    def spawn(self, case):
        import pty

        pid, fd = pty.fork()
        if pid == 0:
            os.execve(sys.executable, [sys.executable, "-I", SCRIPT, "--host", self.base + "/" + case, "--", "m"],
                      child_env())
        self.addCleanup(self.reap, pid, fd)
        return pid, fd

    def reap(self, pid, fd):
        try:
            os.kill(pid, 9)
        except ProcessLookupError:
            pass
        try:
            os.waitpid(pid, 0)
        except ChildProcessError:
            pass
        os.close(fd)

    def read_until(self, fd, needle, seen, start=0, timeout=15):
        deadline = time.monotonic() + timeout
        while needle not in seen[0][start:]:
            left = deadline - time.monotonic()
            self.assertGreater(left, 0, "timed out waiting for %r; got %r" % (needle, seen[0][-400:]))
            ready, _, _ = select.select([fd], [], [], left)
            if ready:
                try:
                    data = os.read(fd, 65536)
                except OSError:
                    data = b""
                self.assertTrue(data, "child exited waiting for %r; got %r" % (needle, seen[0][-400:]))
                seen[0] += data
        return seen[0]

    def wait_exit(self, pid, fd, seen):
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            done, status = os.waitpid(pid, os.WNOHANG)
            if done:
                return os.waitstatus_to_exitcode(status) if hasattr(os, "waitstatus_to_exitcode") else status >> 8
            ready, _, _ = select.select([fd], [], [], 0.1)
            if ready:
                try:
                    seen[0] += os.read(fd, 65536)
                except OSError:
                    pass
        self.fail("chat did not exit")

    def test_ctrl_c_stops_the_reply_and_keeps_the_chat(self):
        pid, fd = self.spawn("slow")
        seen = [b""]
        self.read_until(fd, b">>> ", seen)
        os.write(fd, b"go\r")
        self.read_until(fd, b"tick tick", seen)
        os.write(fd, b"\x03")
        self.read_until(fd, b"^C", seen)
        self.read_until(fd, b">>> ", seen, start=len(seen[0]))
        os.write(fd, b"/bye\r")
        self.assertEqual(self.wait_exit(pid, fd, seen), 0)

    def test_hostile_reply_in_a_terminal(self):
        pid, fd = self.spawn("hostile")
        seen = [b""]
        self.read_until(fd, b">>> ", seen)
        os.write(fd, b"hi\r")
        self.read_until(fd, "\U0001f999".encode(), seen)
        self.read_until(fd, "iso \ufffd".encode(), seen)
        self.read_until(fd, b">>> ", seen, start=len(seen[0]))
        os.write(fd, b"\x04")
        self.assertEqual(self.wait_exit(pid, fd, seen), 0)
        raw = seen[0]
        for bad in [b"\x1b]", b"\x1bP", b"\x1b_", b"\x1b^", b"\x1bX", b"\x1b[201~", b"\x1b[200~", b"\x1b[6n",
                    b"\x1b[21t", b"\x1b[2J", b"\x1b[31m", b"\xc2\x9b", b"\xc2\x9d", b"\xc2\x90", b"\xc2\x9f",
                    b"\xe2\x80\xae", b"cHduZWQ", b"pwned", b"evil.example"]:
            self.assertNotIn(bad, raw)


if __name__ == "__main__":
    unittest.main()
