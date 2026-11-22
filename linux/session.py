"""Secret Service storage and the single-session lifecycle."""

import os
import time
from pathlib import Path

from client import ClientError, Session, Unauthorized


class SecretStore:
    def __init__(self):
        import gi
        gi.require_version("Secret", "1")
        from gi.repository import GLib, Secret
        self.secret = Secret
        self.glib = GLib
        self.schema = Secret.Schema.new("dev.wikivibe.Desktop", Secret.SchemaFlags.NONE,
                                        {"account": Secret.SchemaAttributeType.STRING})
        self.attributes = {"account": "desktop-oauth"}
        config = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
        self.block = config / "wikivibe" / "restore-blocked"

    def load(self):
        try:
            raw = self.secret.password_lookup_sync(self.schema, self.attributes, None)
        except self.glib.Error:
            raise ClientError("Could not read the system keyring.") from None
        if raw is not None:
            try:
                return Session.decode(raw)
            except (ValueError, ClientError):
                self.clear()
                raise ClientError("The saved session was unreadable. Sign in again.") from None
        return None

    def save(self, session):
        try:
            saved = self.secret.password_store_sync(self.schema, self.attributes, self.secret.COLLECTION_DEFAULT,
                                                    "WikiVibe desktop session", session.encode(), None)
            if not saved:
                raise ClientError("Could not save the session in the system keyring.")
        except self.glib.Error:
            raise ClientError("Could not save the session in the system keyring.") from None

    def clear(self):
        try:
            # False without a D-Bus error means there was no matching password.
            self.secret.password_clear_sync(self.schema, self.attributes, None)
        except self.glib.Error:
            raise ClientError("Could not delete the session from the system keyring.") from None

    def block_restore(self):
        self.block.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.block.touch(mode=0o600)

    def unblock_restore(self):
        self.block.unlink(missing_ok=True)

    def is_blocked(self):
        try:
            self.block.stat()
        except FileNotFoundError:
            return False
        return True


class AccountSession:
    def __init__(self, api, store):
        self.api = api
        self.store = store
        self.current = None
        self.name = None
        self.wallet = None

    def restore(self):
        if self.store.is_blocked():
            self.store.clear()
            self.store.unblock_restore()
        else:
            self.current = self.store.load()
            if self.current:
                self.refresh_view()

    def accept(self, session):
        self.store.save(session)
        try:
            self.store.unblock_restore()
        except OSError:
            raise ClientError("Could not reactivate saved sign-in. Check the WikiVibe settings directory.") from None
        self.current = session
        self.refresh_view()

    def forget(self):
        self.current = self.name = self.wallet = None
        try:
            self.store.block_restore()
        except OSError:
            try:
                self.store.clear()
            except ClientError:
                raise ClientError("Could not remove the saved session or block automatic sign-in. Check the keyring before restarting.") from None
            return
        try:
            self.store.clear()
        except ClientError:
            raise ClientError("Automatic sign-in is blocked. Unlock the system keyring and restart to retry deletion.") from None
        self.store.unblock_restore()

    def sign_out(self):
        session = self.current
        try:
            self.forget()
        finally:
            if session:
                try:
                    self.api.revoke(session)
                except ClientError:
                    pass

    def renew(self):
        replaced = self.api.refresh(self.current)
        try:
            self.store.save(replaced)
        except ClientError:
            self.forget()
            raise
        self.current = replaced

    def authorized(self, operation):
        if self.current is None:
            raise ClientError("Sign in to WikiVibe first.")
        renewed = False
        try:
            if time.time() >= self.current.expires_at - 30:
                self.renew()
                renewed = True
            try:
                return operation(self.current)
            except Unauthorized:
                if renewed:
                    raise
                self.renew()
                return operation(self.current)
        except Unauthorized:
            self.forget()
            raise

    def refresh_view(self):
        self.wallet = None
        self.name = self.authorized(self.api.account)
        try:
            self.wallet = self.authorized(self.api.wallet)
        except Unauthorized:
            raise
        except ClientError:
            raise ClientError("The WikiVibe balance could not be read.") from None
