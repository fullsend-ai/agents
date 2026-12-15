import json
import time
import base64
import urllib.request
import urllib.parse
from typing import List, Dict, Any, Optional, Tuple

# Seconds before any single Google request is abandoned, so a stalled
# connection cannot hang the whole run.
REQUEST_TIMEOUT = 60


class DriveClient:
    """Read-only Google Drive / Docs client authenticated with a service-account key."""

    def __init__(self, key_source: str):
        if key_source.strip().startswith("{"):
            self.key_data = json.loads(key_source)
        else:
            with open(key_source, "r", encoding="utf-8") as f:
                self.key_data = json.load(f)
        self.access_token: Optional[str] = None
        self.token_expiry: float = 0

    def _get_access_token(self) -> str:
        now = int(time.time())
        if self.access_token and now < (self.token_expiry - 60):
            return self.access_token

        exp = now + 3600

        def b64url(b):
            if isinstance(b, str):
                b = b.encode("utf-8")
            return base64.urlsafe_b64encode(b).decode("utf-8").rstrip("=")

        header = b64url(json.dumps({"alg": "RS256", "typ": "JWT"}))
        claims = b64url(json.dumps({
            "iss": self.key_data["client_email"],
            "scope": "https://www.googleapis.com/auth/drive.readonly",
            "aud": "https://oauth2.googleapis.com/token",
            "exp": exp,
            "iat": now
        }))

        signing_input = f"{header}.{claims}".encode("utf-8")

        from cryptography.hazmat.primitives import hashes
        from cryptography.hazmat.primitives.asymmetric import padding
        from cryptography.hazmat.primitives.serialization import load_pem_private_key

        pkey = load_pem_private_key(self.key_data["private_key"].encode("utf-8"), password=None)
        sig = pkey.sign(signing_input, padding.PKCS1v15(), hashes.SHA256())
        jwt_sig = b64url(sig)

        assertion = f"{header}.{claims}.{jwt_sig}"
        data = urllib.parse.urlencode({
            "grant_type": "urn:ietf:params:oauth:grant-type:jwt-bearer",
            "assertion": assertion
        }).encode("utf-8")

        req = urllib.request.Request(
            "https://oauth2.googleapis.com/token",
            data=data,
            headers={"Content-Type": "application/x-www-form-urlencoded"}
        )
        with urllib.request.urlopen(req, timeout=REQUEST_TIMEOUT) as resp:
            res = json.loads(resp.read().decode("utf-8"))
            self.access_token = res["access_token"]
            self.token_expiry = exp
            return self.access_token

    def search_docs(self, query: str = "", lookback_hours: int = 24) -> List[Dict[str, Any]]:
        """
        Searches for ALL Google Docs shared with or visible to this service account,
        filtered by modifiedTime within lookback_hours (default: 24h).
        """
        token = self._get_access_token()
        cutoff_epoch = time.time() - (lookback_hours * 3600)
        cutoff_iso = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(cutoff_epoch))

        escaped_query = query.replace("'", "\\'") if query else ""
        q_parts = [
            "mimeType = 'application/vnd.google-apps.document'",
            "trashed = false",
            f"modifiedTime > '{cutoff_iso}'"
        ]
        if escaped_query:
            q_parts.append(f"name contains '{escaped_query}'")

        q_string = " and ".join(q_parts)
        base_params = {
            "q": q_string,
            "fields": "nextPageToken,files(id,name,createdTime,modifiedTime,webViewLink)",
            "orderBy": "modifiedTime desc",
            "pageSize": 50,
            "supportsAllDrives": "true",
            "includeItemsFromAllDrives": "true"
        }
        return self._get_all_pages("https://www.googleapis.com/drive/v3/files", base_params, "files", token)

    def _get_all_pages(self, url: str, params: Dict[str, Any], items_key: str, token: str) -> List[Dict[str, Any]]:
        """Follow nextPageToken until the listing is exhausted."""
        items: List[Dict[str, Any]] = []
        page_token = ""
        while True:
            page_params = dict(params)
            if page_token:
                page_params["pageToken"] = page_token
            req = urllib.request.Request(
                f"{url}?{urllib.parse.urlencode(page_params)}",
                headers={"Authorization": f"Bearer {token}"},
            )
            with urllib.request.urlopen(req, timeout=REQUEST_TIMEOUT) as resp:
                result =json.loads(resp.read().decode("utf-8"))
            items.extend(result.get(items_key, []))
            page_token = result.get("nextPageToken", "")
            if not page_token:
                return items

    def fetch_doc_data(self, file_id: str) -> Dict[str, Any]:
        """
        Fetches structured document content including all tabs via Docs API v1.
        """
        token = self._get_access_token()
        url = f"https://docs.googleapis.com/v1/documents/{file_id}?includeTabsContent=true"
        req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})

        with urllib.request.urlopen(req, timeout=REQUEST_TIMEOUT) as resp:
            return json.loads(resp.read().decode("utf-8"))

    def export_doc_html(self, file_id: str) -> str:
        """
        Fallback: Exports a Google Doc as HTML.
        """
        token = self._get_access_token()
        url = f"https://www.googleapis.com/drive/v3/files/{file_id}/export?mimeType=text/html"
        req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})

        with urllib.request.urlopen(req, timeout=REQUEST_TIMEOUT) as resp:
            return resp.read().decode("utf-8")

    def fetch_comments(self, file_id: str) -> List[Dict[str, Any]]:
        """
        Fetches all comments from Drive Comments API v3 (every page).

        Raises on failure so the caller can leave the document unsynchronized
        instead of archiving it with an apparently empty comment list.
        """
        token = self._get_access_token()
        params = {
            "fields": "nextPageToken,comments(id,author(displayName),content,quotedFileContent(value),resolved,createdTime,replies(id,author(displayName),content,createdTime))",
            "pageSize": 100,
        }
        return self._get_all_pages(
            f"https://www.googleapis.com/drive/v3/files/{file_id}/comments", params, "comments", token
        )
