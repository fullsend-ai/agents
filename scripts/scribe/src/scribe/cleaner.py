import re
from typing import Optional
from scribe.config import ScribeConfig

def scrub_text(raw_text: str, is_meeting: bool = True, is_transcript: bool = False, config: Optional[ScribeConfig] = None) -> str:
    """
    Cleans exported Google Docs / Meet notes:
    1. Always removes invisible Unicode/zero-width chars (prompt injection defense).
    2. Drops boilerplate invitation headers if is_meeting is True.
    3. Anonymizes speaker names only if config.scrub_names is True.
    4. Redacts emails only if config.scrub_emails is True (preserving allowlist).
    5. Always redacts high-risk secrets (AWS keys, forge tokens, private keys).
       There is deliberately no setting to disable this step.
    """
    if not raw_text:
        return ""

    cfg = config or ScribeConfig()
    text = raw_text

    # 1. Unicode cleansing (Always active: remove BOM, zero-width, bidirectional overrides)
    text = re.sub(r'[\ufeff\u200b\u200c\u200d\u202a-\u202e\u2066-\u2069\U000e0000-\U000e007f]', '', text)

    # 2. Structural filtering for meeting notes
    if is_meeting and not is_transcript:
        lines = []
        for line in text.splitlines():
            line_stripped = line.strip()
            # Drop meeting invitation boilerplate
            if re.match(r'^(Invited|Attendees:?|Participants:?)$', line_stripped, flags=re.IGNORECASE):
                continue
            if re.match(r'^(Organizer|Host|Co-host):?', line_stripped, flags=re.IGNORECASE):
                continue
            lines.append(line)
        text = "\n".join(lines)

    # 3. Speaker Name Scrubbing (config.scrub_names). Independent of the
    # boilerplate filter above so transcript speakers are anonymized too.
    # Structured authors (comments, replies, person chips) are anonymized in
    # the converter, where they are still separate fields.
    if cfg.scrub_names and is_meeting:
        text = re.sub(r'\[(?!Resolved\])[A-Z][a-zA-Z .,-]+\](?!\()', '[attendee]', text)
        text = re.sub(r'(?m)^([ \t]*[-*][ \t]*)[A-Z][a-zA-Z]+ [A-Z][a-zA-Z .-]+:', r'\1[attendee]:', text)
        # Transcript speaker labels: "00:00:05 Pat Example: ..."
        text = re.sub(
            r"(?m)^([ \t]*(?:[-*][ \t]*)?\d{1,2}:\d{2}(?::\d{2})?[ \t]+)[A-Z][a-zA-Z.'-]*(?: [A-Z][a-zA-Z.'-]*)*:",
            r'\1[attendee]:',
            text,
        )

    # 4. Email Scrubbing (config.scrub_emails and config.email_allowlist)
    if cfg.scrub_emails:
        # Protect allowlisted emails using unique placeholders
        placeholders = {}
        for idx, allowed in enumerate(cfg.email_allowlist):
            if allowed in text:
                ph = f"___ALLOWLIST_EMAIL_{idx}___"
                placeholders[ph] = allowed
                text = text.replace(allowed, ph)

        # Scrub remaining emails
        text = re.sub(r'\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b', '[REDACTED_EMAIL]', text)

        # Restore allowlisted emails
        for ph, original in placeholders.items():
            text = text.replace(ph, original)

    # 5. Secret & Credential Scrubbing (always on)
    text = _scrub_emphasized_secrets(_scrub_secrets(text))

    # Normalize whitespace (max 2 consecutive newlines)
    text = re.sub(r'\n{3,}', '\n\n', text).strip()
    return text


# Inline Markdown link ``[text](url)``; the URL may contain one level of parentheses.
_LINK_RE = re.compile(r'\[([^\]\n]*)\]\((?:[^()\s]|\([^()\s]*\))*\)')


def _scrub_emphasized_secrets(text: str) -> str:
    """Catch secrets that Markdown emphasis or link markers split apart.

    The converters wrap styled runs in ``*``/``**``/``***`` and linked runs in
    ``[text](url)``, so a bold label (``**password**: value``), a linked label
    (``[password](url): value``) or a partially styled token (``**ghp_**abc...``,
    ``[ghp_](url)abc...``) is not contiguous in the Markdown. Check each line
    with the link syntax and markers removed and, if that reveals a secret,
    keep the redacted plain line (dropping its emphasis and links) so nothing
    is leaked."""
    lines = []
    for line in text.split("\n"):
        prefix, body = re.match(r'^(\s*(?:\*\s+)?)(.*)$', line).groups()
        plain = _LINK_RE.sub(r'\1', body).replace("*", "")
        redacted = _scrub_secrets(plain)
        lines.append(prefix + redacted if redacted != plain else line)
    return "\n".join(lines)


def _scrub_secrets(text: str) -> str:
    # AWS Access Keys
    text = re.sub(r'\b(AKIA|ABIA|ACCA|ASIA)[0-9A-Z]{16}\b', '[REDACTED_AWS_KEY]', text)
    # GitHub / GitLab tokens
    text = re.sub(r'\b(ghp|gho|ghs|ghr|ghu|glpat)_[A-Za-z0-9_.-]{20,255}\b', '[REDACTED_TOKEN]', text)
    # GitLab PATs use "glpat-" (routable tokens contain dots); GitHub fine-grained PATs use "github_pat_"
    text = re.sub(r'\b(?:glpat-|github_pat_)[A-Za-z0-9_.-]{20,}', '[REDACTED_TOKEN]', text)
    # Slack incoming webhooks
    text = re.sub(r'https://hooks\.slack\.com/services/T[A-Z0-9]+/B[A-Z0-9]+/[A-Za-z0-9]+', '[REDACTED_SLACK_WEBHOOK]', text)
    # Private keys
    text = re.sub(r'-----BEGIN[ \t]+(RSA |EC |DSA |OPENSSH )?PRIVATE KEY-----[\s\S]*?-----END[ \t]+(RSA |EC |DSA |OPENSSH )?PRIVATE KEY-----', '[REDACTED_PRIVATE_KEY]', text)
    # JWT tokens
    text = re.sub(r'\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b', '[REDACTED_JWT]', text)
    # Generic API keys, passwords, bearer tokens
    text = re.sub(r'(?i)(api[_-]?key|secret|password|bearer|token)\s*[:=]\s*["\']?[A-Za-z0-9_.~+/-]{20,}["\']?', r'\1: [REDACTED]', text)
    return text


def scrub_metadata(value: str, config: Optional[ScribeConfig] = None) -> str:
    """Sanitize an externally supplied single-line value (document title, URL,
    id, timestamp) before it is used in file content, paths, logs, commit
    messages or merge request text."""
    return " ".join(scrub_text(value or "", is_meeting=False, config=config).split())
