import hashlib
import re
from typing import Tuple, Dict, Any

_SHORT_ID_RE = re.compile(r"[A-Za-z0-9_-]{8}")


def _short_id(doc_id: Any) -> str:
    """First 8 characters of the file id, which become part of paths and branch names.

    An id that is not 8 characters of ``[A-Za-z0-9_-]`` is replaced by a stable
    digest of it, so a hostile or malformed id cannot reach a path."""
    prefix = doc_id[:8] if isinstance(doc_id, str) else ""
    if _SHORT_ID_RE.fullmatch(prefix):
        return prefix
    return hashlib.sha256(str(doc_id).encode("utf-8")).hexdigest()[:8]


def get_target_path(doc: Dict[str, Any]) -> Tuple[str, str, str, str, str]:
    """
    Deterministically computes the relative storage paths and metadata for any Google Drive document.

    Structure:
    - Meetings:
        Notes:      meetings/<meeting-slug>/<YYYY-MM-DD>_<HHMM>_<file-id-prefix>.md
        Transcript: meetings/<meeting-slug>/<YYYY-MM-DD>_<HHMM>_<file-id-prefix>_transcript.md
    - General Documents:
        Document:   documents/<title-slug>_<file-id-prefix>.md

    Returns:
    - section ('meetings' or 'documents')
    - title (clean human title)
    - rel_path (e.g. 'meetings/test/2026-10-02_1604_1Oa6LexG.md')
    - transcript_rel_path (e.g. 'meetings/test/2026-10-02_1604_1Oa6LexG_transcript.md' or '')
    - branch_tag (for git branch naming)
    """
    raw_name = doc.get("name", "Untitled Document").strip()
    doc_id = doc.get("id", "unknown")
    short_id = _short_id(doc_id)
    modified_time = doc.get("modifiedTime", "")

    is_gemini_meeting = bool(
        re.search(r'Notes by Gemini', raw_name, flags=re.IGNORECASE) or
        re.search(r'Meeting started \d{4}[/-]', raw_name, flags=re.IGNORECASE)
    )

    if is_gemini_meeting:
        clean = re.sub(r'\s*-\s*Notes by Gemini\s*$', '', raw_name, flags=re.IGNORECASE).strip()
        m = re.match(r'^(.*?)\s*-\s*([0-9]{4}[/-][0-9]{2}[/-][0-9]{2}.*)$', clean)
        if m:
            meeting_title = m.group(1).strip()
            time_part = m.group(2).strip()
        else:
            m2 = re.match(r'^(Meeting(?:\s+started)?)\s+([0-9]{4}[/-][0-9]{2}[/-][0-9]{2}.*)$', clean, flags=re.IGNORECASE)
            if m2:
                meeting_title = "General Meeting"
                time_part = m2.group(2).strip()
            else:
                meeting_title = clean
                time_part = ""

        date_match = re.search(r'([0-9]{4})[/-]([0-9]{2})[/-]([0-9]{2})', time_part)
        if date_match:
            date_str = f"{date_match.group(1)}-{date_match.group(2)}-{date_match.group(3)}"
        elif modified_time:
            date_str = modified_time[:10]
        else:
            date_str = "unknown-date"

        time_match = re.search(r'([0-9]{2}):([0-9]{2})', time_part)
        time_str = f"_{time_match.group(1)}{time_match.group(2)}" if time_match else ""

        folder_slug = re.sub(r'[^a-zA-Z0-9]+', '-', meeting_title.lower()).strip('-') or "general"
        filename = f"{date_str}{time_str}_{short_id}.md"
        transcript_filename = f"{date_str}{time_str}_{short_id}_transcript.md"

        rel_path = f"meetings/{folder_slug}/{filename}"
        transcript_rel_path = f"meetings/{folder_slug}/{transcript_filename}"
        branch_tag = f"meetings-{folder_slug}-{date_str}{time_str}_{short_id}"
        return "meetings", meeting_title, rel_path, transcript_rel_path, branch_tag

    # General Google Document
    doc_title = raw_name
    slug = re.sub(r'[^a-zA-Z0-9]+', '-', doc_title.lower()).strip('-') or "document"
    filename = f"{slug}_{short_id}.md"
    rel_path = f"documents/{filename}"
    branch_tag = f"docs-{slug}_{short_id}"
    return "documents", doc_title, rel_path, "", branch_tag
