import json
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Optional, Dict, Any

# Seconds before a GitLab request is abandoned.
REQUEST_TIMEOUT = 60


class GitLabClient:
    """Minimal GitLab REST client for opening and merging archive merge requests."""

    def __init__(self, host: str, project_path: str, token: str):
        self.host = host.rstrip('/')
        self.project_path = project_path
        self.project_encoded = urllib.parse.quote(project_path, safe='')
        self.token = token

    def _api_request(self, method: str, endpoint: str, data: Optional[Dict[str, Any]] = None) -> Any:
        url = f"https://{self.host}/api/v4/projects/{self.project_encoded}{endpoint}"
        encoded_data = None
        headers = {"PRIVATE-TOKEN": self.token}

        if data is not None:
            encoded_data = urllib.parse.urlencode(data).encode("utf-8")
            headers["Content-Type"] = "application/x-www-form-urlencoded"

        req = urllib.request.Request(url, data=encoded_data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=REQUEST_TIMEOUT) as resp:
                body = resp.read().decode("utf-8")
                return json.loads(body) if body else {}
        except urllib.error.HTTPError as e:
            err_body = e.read().decode("utf-8")
            print(f"GitLab API Error ({e.code}) on {method} {endpoint}: {err_body}", file=sys.stderr)
            return None

    def mr_exists(self, source_branch: str) -> bool:
        """Return whether an open merge request exists for ``source_branch``; raises ``RuntimeError`` if the lookup fails."""
        endpoint = f"/merge_requests?state=opened&source_branch={urllib.parse.quote(source_branch, safe='')}"
        res = self._api_request("GET", endpoint)
        if not isinstance(res, list):
            # A failed lookup is not "no MR": the caller would force-push over
            # the branch of an MR that may already be open.
            raise RuntimeError(f"could not check for an existing merge request on {source_branch}")
        return len(res) > 0

    def create_mr(self, source_branch: str, target_branch: str, title: str, description: str) -> Optional[Dict[str, Any]]:
        """Open a merge request and return the API response, or ``None`` if GitLab rejected it."""
        endpoint = "/merge_requests"
        payload = {
            "source_branch": source_branch,
            "target_branch": target_branch,
            "title": title,
            "description": description,
            "remove_source_branch": "true"
        }
        return self._api_request("POST", endpoint, payload)

    def merge_mr(self, mr_iid: int, auto_merge: bool = True, retries: int = 5, delay: float = 2.0) -> bool:
        """Merge a merge request now or arm merge-when-pipeline-succeeds; return whether either took effect."""
        endpoint = f"/merge_requests/{mr_iid}/merge"

        for attempt in range(retries):
            # 1. Attempt immediate merge
            res = self._api_request("PUT", endpoint)
            if res and res.get("state") == "merged":
                return True

            # 2. If immediate merge failed (e.g. 405 because branch checking or pipeline unsettled), try arming
            if auto_merge:
                payload = {"merge_when_pipeline_succeeds": "true"}
                res = self._api_request("PUT", endpoint, payload)
                if res and (res.get("merge_when_pipeline_succeeds") is True or res.get("state") == "merged"):
                    return True

            time.sleep(delay)

        return False
