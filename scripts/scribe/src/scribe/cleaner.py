import re
from typing import List, Optional, Tuple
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
            if re.match(r'^(Organizer|Host|Co-host)\s*:', line_stripped, flags=re.IGNORECASE):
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


def _link_dest_end(text: str, start: int) -> int:
    """Given ``text[start] == '('`` opening a link destination, return the index
    just past its closing ``)``, or -1 if there is none.

    Parentheses nest to any depth. If they never balance (a URL with a stray
    ``(``), the destination is taken to end at the last ``)`` of the
    non-whitespace run, so the link is still recognized."""
    depth = 0
    last_close = -1
    i = start
    while i < len(text) and not text[i].isspace():
        if text[i] == "(":
            depth += 1
        elif text[i] == ")":
            last_close = i
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return last_close + 1 if last_close > start else -1


def _strip_markup(text: str) -> Tuple[str, List[int]]:
    """Remove emphasis markers (``*``) and inline link syntax (``[text](url)``,
    keeping only ``text``) from ``text``.

    Returns the plain text and, for each plain character, its index in
    ``text``, so a span found in the plain text can be redacted in the original."""
    plain: List[str] = []
    index: List[int] = []
    i = 0
    while i < len(text):
        ch = text[i]
        if ch == "*":
            i += 1
            continue
        if ch == "[":
            close = text.find("]", i + 1)
            if close != -1 and "\n" not in text[i + 1:close] and text[close + 1:close + 2] == "(":
                end = _link_dest_end(text, close + 1)
                if end != -1:
                    for j in range(i + 1, close):
                        if text[j] != "*":
                            plain.append(text[j])
                            index.append(j)
                    i = end
                    continue
        plain.append(ch)
        index.append(i)
        i += 1
    return "".join(plain), index


def _scrub_emphasized_secrets(text: str) -> str:
    """Catch secrets that Markdown emphasis or link markers split apart.

    The converters wrap styled runs in ``*``/``**``/``***`` and linked runs in
    ``[text](url)``, so a bold label (``**password**: value``), a linked label
    (``[password](url): value``) or a partially styled token (``**ghp_**abc...``,
    ``[ghp_](url)abc...``) is not contiguous in the Markdown.

    Private keys span many lines, so they are located in the whole document with
    markup removed and the matching original span is replaced. Everything else
    is checked line by line with the markup removed and, if that reveals a
    secret, the redacted plain line (without its emphasis and links) is kept so
    nothing is leaked."""
    plain, index = _strip_markup(text)
    spans = [m.span() for m in _PRIVATE_KEY_RE.finditer(plain)]
    for start, end in reversed(spans):
        text = text[:index[start]] + "[REDACTED_PRIVATE_KEY]" + text[index[end - 1] + 1:]

    lines = []
    for line in text.split("\n"):
        prefix, body = re.match(r'^(\s*(?:\*\s+)?)(.*)$', line).groups()
        plain_line = _strip_markup(body)[0]
        redacted = _scrub_secrets(plain_line)
        lines.append(prefix + redacted if redacted != plain_line else line)
    return "\n".join(lines)


_PRIVATE_KEY_RE = re.compile(
    r'-----BEGIN[ \t]+(?:RSA |EC |DSA |OPENSSH )?PRIVATE KEY-----[\s\S]*?'
    r'-----END[ \t]+(?:RSA |EC |DSA |OPENSSH )?PRIVATE KEY-----'
)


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
    text = _PRIVATE_KEY_RE.sub('[REDACTED_PRIVATE_KEY]', text)
    # JWT tokens
    text = re.sub(r'\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b', '[REDACTED_JWT]', text)
    # Explicitly labeled credentials: redact the whole value (quoted values may
    # contain spaces), whatever its length or characters.
    text = re.sub(
        r'(?i)(api[_-]?key|secret|password|bearer|token)[ \t]*[:=][ \t*]*(?:"[^"\n]*"|\'[^\'\n]*\'|\S+)',
        r'\1: [REDACTED]',
        text,
    )
    return text


def scrub_metadata(value: str, config: Optional[ScribeConfig] = None) -> str:
    """Sanitize an externally supplied single-line value (document title, URL,
    id, timestamp) before it is used in file content, paths, logs, commit
    messages or merge request text."""
    return " ".join(scrub_text(value or "", is_meeting=False, config=config).split())
