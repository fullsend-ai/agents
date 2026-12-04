import os
from dataclasses import dataclass, field
from pathlib import Path
from typing import List, Mapping, Optional


def _parse_bool(val: Optional[str], default: bool) -> bool:
    if val is None:
        return default
    v = val.strip().lower()
    if v in ("false", "0", "no", "off"):
        return False
    if v in ("true", "1", "yes", "on"):
        return True
    return default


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
        return bool(self.forge_host or self.forge_project)

    @classmethod
    def from_env(cls, env: Optional[Mapping[str, str]] = None) -> "ScribeConfig":
        env = os.environ if env is None else env
        root = env.get("SCRIBE_OUTPUT_ROOT")
        return cls(
            output_root=Path(root) if root else None,
            key=env.get("SCRIBE_GCP_SA_KEY_JSON") or env.get("GOOGLE_APPLICATION_CREDENTIALS") or "",
            query=env.get("SCRIBE_SEARCH_QUERY", ""),
            lookback_hours=int(env.get("SCRIBE_LOOKBACK_HOURS", "24")),
            forge_host=env.get("SCRIBE_FORGE_HOST", ""),
            forge_project=env.get("SCRIBE_FORGE_PROJECT", ""),
            default_branch=env.get("SCRIBE_DEFAULT_BRANCH", "main"),
            forge_token=env.get("SCRIBE_FORGE_TOKEN", ""),
            bot_name=env.get("SCRIBE_BOT_NAME", ""),
            bot_email=env.get("SCRIBE_BOT_EMAIL", ""),
            auto_merge=_parse_bool(env.get("SCRIBE_AUTO_MERGE"), True),
            scrub_emails=_parse_bool(env.get("SCRIBE_SCRUB_EMAILS"), True),
            scrub_names=_parse_bool(env.get("SCRIBE_SCRUB_NAMES"), False),
            email_allowlist=_parse_csv(env.get("SCRIBE_EMAIL_ALLOWLIST")),
        )

    def validate(self, dry_run: bool = False) -> List[str]:
        """Return a list of configuration problems (empty if valid)."""
        problems = []
        if not self.key:
            problems.append("Google service-account key is required (--key / SCRIBE_GCP_SA_KEY_JSON)")
        if self.output_root is None:
            problems.append("output root is required (--output-root / SCRIBE_OUTPUT_ROOT)")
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
