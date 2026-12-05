import os
import re
from dataclasses import dataclass, field
from pathlib import Path
from typing import List, Mapping, Optional

# One year: a larger window is almost certainly a typo, and makes Drive search
# every document the account can see.
MAX_LOOKBACK_HOURS = 24 * 365

# hostname[:port]: no userinfo, path, query or whitespace.
_HOST_RE = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?(?::[0-9]{1,5})?")
# namespace/project path: segments joined by single slashes, no leading slash.
_PROJECT_RE = re.compile(r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*")


def _parse_bool(val: Optional[str], default: bool, name: str = "value") -> bool:
    """Parse a boolean setting; an unrecognized value is an error, not the default."""
    if val is None:
        return default
    v = val.strip().lower()
    if v in ("false", "0", "no", "off"):
        return False
    if v in ("true", "1", "yes", "on"):
        return True
    raise ValueError(f"{name} must be one of true/false/yes/no/on/off/1/0 (got {val!r})")


def _lookback_problem(hours: int) -> Optional[str]:
    if not 0 <= hours <= MAX_LOOKBACK_HOURS:
        return f"lookback must be between 0 and {MAX_LOOKBACK_HOURS} hours (got {hours})"
    return None


def _parse_lookback(val: str) -> int:
    """Parse ``SCRIBE_LOOKBACK_HOURS``: a whole number of hours within range."""
    try:
        hours = int(val.strip())
    except ValueError:
        raise ValueError(f"SCRIBE_LOOKBACK_HOURS must be a whole number of hours (got {val!r})") from None
    problem = _lookback_problem(hours)
    if problem:
        raise ValueError(f"SCRIBE_LOOKBACK_HOURS: {problem}")
    return hours


def _parse_csv(val: Optional[str]) -> List[str]:
    if not val:
        return []
    return [item.strip() for item in val.split(",") if item.strip()]


@dataclass
class ScribeConfig:
    """Scribe settings (Fullsend ADR 0049: ``SCRIBE_<SETTING_NAME>``).

    Nothing here is derived from the location of the source files or from CI
    variables. Destination and identity are always passed in explicitly, either
    through ``from_env`` or by constructing the dataclass directly.
    Secret scrubbing has no setting: it is always on.
    """

    # Where archived Markdown is written (the root of the target checkout).
    output_root: Optional[Path] = None

    # Google Drive source
    key: str = ""  # path to, or raw JSON of, a GCP service-account key
    query: str = ""
    lookback_hours: int = 24

    # Forge publishing (optional). Without forge_host/forge_project, files are
    # only written to output_root.
    forge_host: str = ""
    forge_project: str = ""
    default_branch: str = "main"
    forge_token: str = field(default="", repr=False)
    bot_name: str = ""
    bot_email: str = ""
    auto_merge: bool = True

    # PII scrubbing (configurable)
    scrub_emails: bool = True
    scrub_names: bool = False
    email_allowlist: List[str] = field(default_factory=list)

    @property
    def publishes(self) -> bool:
        """True when a forge host or project is set, i.e. results are published as merge requests."""
        return bool(self.forge_host or self.forge_project)

    @classmethod
    def from_env(cls, env: Optional[Mapping[str, str]] = None) -> "ScribeConfig":
        """Build a config from ``SCRIBE_*`` variables; raises ``ValueError`` on a malformed value."""
        env = os.environ if env is None else env
        root = env.get("SCRIBE_OUTPUT_ROOT")
        return cls(
            output_root=Path(root) if root else None,
            key=env.get("SCRIBE_GCP_SA_KEY_JSON") or env.get("GOOGLE_APPLICATION_CREDENTIALS") or "",
            query=env.get("SCRIBE_SEARCH_QUERY", ""),
            lookback_hours=_parse_lookback(env.get("SCRIBE_LOOKBACK_HOURS", "24")),
            forge_host=env.get("SCRIBE_FORGE_HOST", ""),
            forge_project=env.get("SCRIBE_FORGE_PROJECT", ""),
            default_branch=env.get("SCRIBE_DEFAULT_BRANCH", "main"),
            forge_token=env.get("SCRIBE_FORGE_TOKEN", ""),
            bot_name=env.get("SCRIBE_BOT_NAME", ""),
            bot_email=env.get("SCRIBE_BOT_EMAIL", ""),
            auto_merge=_parse_bool(env.get("SCRIBE_AUTO_MERGE"), True, "SCRIBE_AUTO_MERGE"),
            scrub_emails=_parse_bool(env.get("SCRIBE_SCRUB_EMAILS"), True, "SCRIBE_SCRUB_EMAILS"),
            scrub_names=_parse_bool(env.get("SCRIBE_SCRUB_NAMES"), False, "SCRIBE_SCRUB_NAMES"),
            email_allowlist=_parse_csv(env.get("SCRIBE_EMAIL_ALLOWLIST")),
        )

    def validate(self, dry_run: bool = False) -> List[str]:
        """Return a list of configuration problems (empty if valid)."""
        problems = []
        if not self.key:
            problems.append("Google service-account key is required (--key / SCRIBE_GCP_SA_KEY_JSON)")
        if self.output_root is None:
            problems.append("output root is required (--output-root / SCRIBE_OUTPUT_ROOT)")
        lookback_problem = _lookback_problem(self.lookback_hours)
        if lookback_problem:
            problems.append(lookback_problem)
        # The host and project become the clone URL and the target of the
        # token-bearing auth header, so they must be exactly what they claim.
        if self.forge_host and not _HOST_RE.fullmatch(self.forge_host):
            problems.append("forge host must be a hostname[:port] with no scheme, userinfo, path or spaces")
        if self.forge_project and (
            not _PROJECT_RE.fullmatch(self.forge_project)
            or ".." in self.forge_project
            or "." in self.forge_project.split("/")
        ):
            problems.append("forge project must be a namespace/project path with no '..', leading '/' or special characters")
        if self.publishes and not dry_run:
            required = {
                "forge host (--forge-host / SCRIBE_FORGE_HOST)": self.forge_host,
                "forge project (--forge-project / SCRIBE_FORGE_PROJECT)": self.forge_project,
                "forge token (SCRIBE_FORGE_TOKEN)": self.forge_token,
                "bot name (--bot-name / SCRIBE_BOT_NAME)": self.bot_name,
                "bot email (--bot-email / SCRIBE_BOT_EMAIL)": self.bot_email,
            }
            for label, value in required.items():
                if not value:
                    problems.append(f"{label} is required when publishing to a forge")
        return problems
