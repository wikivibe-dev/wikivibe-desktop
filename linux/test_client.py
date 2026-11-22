import contextlib
import hashlib
import http.server
import tempfile
import threading
import unittest
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

from client import Api, ClientError, Session, sign_in
from session import AccountSession


@contextlib.contextmanager
def local_http(handle):
    class Handler(http.server.BaseHTTPRequestHandler):
        do_GET = do_POST = handle

        def log_message(self, *_args):
            pass

    with http.server.HTTPServer(("127.0.0.1", 0), Handler) as server:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}"
        finally:
            server.shutdown()
            worker.join()


class OAuthTests(unittest.TestCase):
    def run_sign_in(self, cancel_exchange=False):
        cancelled = threading.Event()
        callbacks = []
        received = []
        browser = []
        test = self
        issued = Session("access-fixture", "refresh-fixture", 100)

        class OAuthApi(Api):
            def exchange(self, code, verifier, redirect):
                received.append((code, verifier, redirect))
                if cancel_exchange:
                    cancelled.set()
                return issued

        def open_browser(url):
            query = urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)
            redirect = query["redirect_uri"][0]
            state = query["state"][0]
            browser.append(query)

            def send():
                for values in ({"state": "foreign", "error": "denied"}, {"error": "denied"},
                               {"state": [state, state], "code": "duplicate"}, {"state": state, "code": "valid"}):
                    try:
                        with urllib.request.urlopen(redirect + "?" + urllib.parse.urlencode(values, doseq=True), timeout=2) as res:
                            callbacks.append(res.status)
                    except urllib.error.HTTPError as exc:
                        callbacks.append(exc.code)
                        exc.close()

            browser.append(threading.Thread(target=send, daemon=True))
            browser[1].start()

        result = sign_in(OAuthApi(), open_browser, cancelled, timeout=3)
        browser[1].join(timeout=3)
        test.assertEqual(callbacks, [400, 400, 400, 200])
        test.assertEqual(len(received), 1)
        code, verifier, redirect = received[0]
        test.assertEqual(code, "valid")
        test.assertEqual(redirect, browser[0]["redirect_uri"][0])
        challenge = browser[0]["code_challenge"][0]
        import base64
        test.assertEqual(challenge, base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("="))
        return result, issued

    def test_foreign_callbacks_do_not_settle_the_listener(self):
        completed, issued = self.run_sign_in()
        self.assertIs(completed, issued)

    def test_cancel_after_exchange_started_drops_returned_tokens(self):
        completed, _ = self.run_sign_in(cancel_exchange=True)
        self.assertIsNone(completed)

    def test_redirect_does_not_send_refresh_token_to_the_other_origin(self):
        received = []

        def destination(req):
            received.append(req.rfile.read(int(req.headers.get("Content-Length", 0))))
            req.send_error(500)

        def redirect(req):
            req.rfile.read(int(req.headers["Content-Length"]))
            req.send_response(307)
            req.send_header("Location", sink + "/receive")
            req.end_headers()

        with local_http(destination) as sink, local_http(redirect) as source:
            with self.assertRaisesRegex(ClientError, "HTTP 307"):
                Api(origin=source).refresh(Session("access-fixture", "refresh-fixture", 100))
            self.assertEqual(received, [])


class SessionTests(unittest.TestCase):
    def test_failed_delete_does_not_restore_session_on_relaunch(self):
        session = Session("access-fixture", "refresh-fixture", 100)

        class Store:
            saved = session
            fail = True
            loads = 0

            def is_blocked(self):
                return marker.exists()

            def block_restore(self):
                marker.touch()

            def unblock_restore(self):
                marker.unlink(missing_ok=True)

            def load(self):
                self.loads += 1
                return self.saved

            def clear(self):
                if self.fail:
                    raise ClientError("Keyring unavailable")
                self.saved = None

        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "restore-blocked"
            store = Store()
            first = AccountSession(None, store)
            first.current = session
            with self.assertRaisesRegex(ClientError, "Automatic sign-in is blocked"):
                first.forget()
            self.assertIsNone(first.current)
            self.assertTrue(marker.exists())
            self.assertIs(store.saved, session)

            store.fail = False
            relaunched = AccountSession(None, store)
            relaunched.restore()
            self.assertEqual(store.loads, 0)
            self.assertIsNone(relaunched.current)
            self.assertIsNone(store.saved)
            self.assertFalse(marker.exists())
