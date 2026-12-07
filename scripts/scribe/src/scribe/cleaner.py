import re
import unicodedata
from typing import Callable, List, Optional, Tuple
from scribe.config import ScribeConfig

_EMAIL_RE = re.compile(r'\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b')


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

    # 1. Unicode cleansing (Always active: remove every invisible character, so
    # none can be inserted into a token to defeat the matching below)
    text = _strip_invisible(text)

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
        # Match on the markup-normalized text first, so an address split by
        # emphasis or link syntax (``**alice**@example.com``) is still seen, then
        # on the text as written (link destinations such as ``mailto:`` targets).
        # An address is kept only when the whole address is allowlisted.
        allowed = set(cfg.email_allowlist)
        text = _redact_logical(text, _EMAIL_RE, lambda m: None if m.group(0) in allowed else "[REDACTED_EMAIL]")
        text = _EMAIL_RE.sub(lambda m: m.group(0) if m.group(0) in allowed else "[REDACTED_EMAIL]", text)

    # 5. Secret & Credential Scrubbing (always on)
    # Match on the markup-normalized text first (raw-text substitution would
    # destroy the syntax needed to see where a secret ends), then catch secrets
    # that live inside markup (link destinations).
    text = _scrub_secrets(_scrub_logical_secrets(text))

    # Normalize whitespace (max 2 consecutive newlines)
    text = re.sub(r'\n{3,}', '\n\n', text).strip()
    return text


# Variation selectors (category Mn) are invisible too, but are not format characters.
_VARIATION_SELECTORS = re.compile('[\ufe00-\ufe0f\U000e0100-\U000e01ef]')


def _strip_invisible(text: str) -> str:
    """Remove every Unicode format character (category ``Cf``: BOM, zero-width,
    bidirectional marks and overrides, word joiner and invisible operators, soft
    hyphen, the Tag block, ...) and the variation selectors."""
    text = _VARIATION_SELECTORS.sub('', text)
    return ''.join(ch for ch in text if unicodedata.category(ch) != 'Cf')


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


_PRIVATE_KEY_RE = re.compile(
    r'-----BEGIN[ \t]+(?:RSA |EC |DSA |OPENSSH )?PRIVATE KEY-----[\s\S]*?'
    r'-----END[ \t]+(?:RSA |EC |DSA |OPENSSH )?PRIVATE KEY-----'
)

# (pattern, replacement), applied in order; each pattern sees earlier redactions.
_SECRET_PATTERNS = [
    # AWS Access Keys
    (re.compile(r'\b(AKIA|ABIA|ACCA|ASIA)[0-9A-Z]{16}\b'), '[REDACTED_AWS_KEY]'),
    # GitHub / GitLab tokens
    (re.compile(r'\b(ghp|gho|ghs|ghr|ghu|glpat)_[A-Za-z0-9_.-]{20,255}\b'), '[REDACTED_TOKEN]'),
    # GitLab PATs use "glpat-" (routable tokens contain dots); GitHub fine-grained PATs use "github_pat_"
    (re.compile(r'\b(?:glpat-|github_pat_)[A-Za-z0-9_.-]{20,}'), '[REDACTED_TOKEN]'),
    # Slack incoming webhooks
    (re.compile(r'https://hooks\.slack\.com/services/T[A-Z0-9]+/B[A-Z0-9]+/[A-Za-z0-9]+'), '[REDACTED_SLACK_WEBHOOK]'),
    # Private keys
    (_PRIVATE_KEY_RE, '[REDACTED_PRIVATE_KEY]'),
    # JWT tokens
    (re.compile(r'\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b'), '[REDACTED_JWT]'),
    # Google API keys, Google OAuth access tokens, Slack bot/user/app tokens
    (re.compile(r'\bAIza[0-9A-Za-z_-]{35}'), '[REDACTED_GOOGLE_KEY]'),
    (re.compile(r'\bya29\.[0-9A-Za-z_-]{20,}'), '[REDACTED_TOKEN]'),
    (re.compile(r'\bxox[abposr]-[0-9A-Za-z-]{10,}'), '[REDACTED_TOKEN]'),
    # Password in URL userinfo (scheme://user:password@host)
    (re.compile(r'(?i)\b([a-z][a-z0-9+.-]*://[^\s:/@]+:)[^\s/@]+@'), r'\1[REDACTED]@'),
    # "Bearer <token>" / "Basic <credentials>" (the Authorization header form, with
    # no ``:`` after the scheme). The value must contain a digit or a symbol, so
    # ordinary prose ("basic understanding") is left alone.
    (re.compile(
        r'(?i)\b(bearer|basic)[ \t]+(?=[A-Za-z0-9._~+/=-]{8,})(?=[A-Za-z]*[0-9._~+/=-])[A-Za-z0-9._~+/=-]+'
    ), r'\1 [REDACTED]'),
    # Explicitly labeled credentials: redact the whole value (quoted values may
    # contain spaces and backslash-escaped quotes), whatever its length or
    # characters.
    (re.compile(
        r'(?i)([A-Za-z_]*(?:api[_-]?key|secret|password|passwd|pwd|bearer|token)[A-Za-z_]*)[ \t]*[:=][ \t]*'
        r'(?:"(?:\\.|[^"\\\n])*"|\'(?:\\.|[^\'\\\n])*\'|\S+)'
    ), r'\1: [REDACTED]'),
]


def _scrub_secrets(text: str) -> str:
    """Redact secrets in ``text`` exactly as written, Markdown syntax included."""
    for pattern, repl in _SECRET_PATTERNS:
        text = pattern.sub(repl, text)
    return text


def _redact_logical(text: str, pattern: "re.Pattern[str]", replace: Callable[["re.Match[str]"], Optional[str]]) -> str:
    """Redact matches of ``pattern`` as they read, not as they are written.

    The converters wrap styled runs in ``*``/``**``/``***`` and linked runs in
    ``[text](url)``, so a bold label (``**password**: value``), a linked label
    (``[password:](url) value``) or a partially styled token (``**ghp_**abc...``,
    ``ghp_abc...**def...**``) is not contiguous in the Markdown. The pattern is
    therefore matched against the markup-stripped text and each match is mapped
    back to the original span it came from, including the markup interleaved
    with it and the markup removed immediately around it, and replaced there.
    ``replace(match)`` returns the replacement text, or ``None`` to keep the
    match. Because matching happens on the logical text before any raw-text
    substitution, no substitution can destroy the syntax needed to see where a
    match ends."""
    plain, index = _strip_markup(text)
    for m in reversed(list(pattern.finditer(plain))):
        new = replace(m)
        if new is None:
            continue
        start, end = m.span()
        lo = index[start - 1] + 1 if start > 0 else 0
        hi = index[end] if end < len(plain) else len(text)
        text = text[:lo] + new + text[hi:]
    return text


def _scrub_logical_secrets(text: str) -> str:
    """Redact secrets as they read (see ``_redact_logical``)."""
    for pattern, repl in _SECRET_PATTERNS:
        text = _redact_logical(text, pattern, lambda m, repl=repl: m.expand(repl))
    return text


def scrub_metadata(value: str, config: Optional[ScribeConfig] = None) -> str:
    """Sanitize an externally supplied single-line value (document title, URL,
    id, timestamp) before it is used in file content, paths, logs, commit
    messages or merge request text."""
    return " ".join(scrub_text(value or "", is_meeting=False, config=config).split())
