from typing import Any, Dict, List, Optional, Tuple

from scribe.cleaner import scrub_text
from scribe.config import ScribeConfig
from scribe.converter import doc_tab_to_markdown, format_comments_markdown, html_to_markdown

ARCHIVED_BY = "scribe"


def _frontmatter(title: str, now_iso: str, doc_url: str, doc_id: str, modified_time: str) -> str:
    return f"""---
title: "{title}"
date: "{now_iso}"
source: "{doc_url}"
gdrive_id: "{doc_id}"
gdrive_modified: "{modified_time}"
archived_by: "{ARCHIVED_BY}"
---
"""


def render_document(
    doc: Dict[str, Any],
    doc_data: Dict[str, Any],
    comments: List[Dict[str, Any]],
    section: str,
    item_title: str,
    now_iso: str,
    config: ScribeConfig,
) -> Tuple[str, str]:
    """Turn fetched Drive data into (notes_markdown, transcript_markdown).

    Pure function: no I/O. The transcript is "" when the document has no
    transcript tab.
    """
    tabs = doc_data.get("tabs", [])
    notes_parts: List[str] = []
    transcript_md = ""

    if tabs:
        for t in tabs:
            tab_title = t.get("tabProperties", {}).get("title", "")
            md_chunk = doc_tab_to_markdown(t.get("documentTab", {}))
            if "transcript" in tab_title.lower():
                transcript_md = md_chunk
            elif md_chunk.strip():
                notes_parts.append(f"# {tab_title}\n\n{md_chunk}")
    elif "fallback_html" in doc_data:
        notes_parts.append(html_to_markdown(doc_data["fallback_html"]))
    else:
        notes_parts.append(doc_tab_to_markdown({"body": doc_data.get("body", {})}))

    comments_md = format_comments_markdown(comments)
    if comments_md:
        notes_parts.append(comments_md)

    is_meeting = section == "meetings"
    cleaned_notes = scrub_text("\n\n".join(notes_parts), is_meeting=is_meeting, is_transcript=False, config=config)
    cleaned_transcript = scrub_text(transcript_md, is_meeting=is_meeting, is_transcript=True, config=config) if transcript_md else ""

    doc_id = doc["id"]
    modified_time = doc.get("modifiedTime", "")
    doc_url = doc.get("webViewLink", "")

    notes = _frontmatter(item_title, now_iso, doc_url, doc_id, modified_time) + f"\n{cleaned_notes}\n"
    transcript = ""
    if cleaned_transcript:
        transcript = _frontmatter(f"{item_title} (Transcript)", now_iso, doc_url, doc_id, modified_time) + f"\n{cleaned_transcript}\n"
    return notes, transcript
