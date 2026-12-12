import json
from typing import Any, Dict, Iterator, List, Tuple

from scribe.cleaner import scrub_metadata, scrub_text
from scribe.config import ScribeConfig
from scribe.converter import doc_tab_to_markdown, format_comments_markdown, html_to_markdown

ARCHIVED_BY = "scribe"


def _yaml_str(value: str) -> str:
    """Quote a value as a YAML double-quoted scalar (JSON strings are valid YAML)."""
    return json.dumps(value, ensure_ascii=False)


def _frontmatter(title: str, now_iso: str, doc_url: str, doc_id: str, modified_time: str) -> str:
    return f"""---
title: {_yaml_str(title)}
date: {_yaml_str(now_iso)}
source: {_yaml_str(doc_url)}
gdrive_id: {_yaml_str(doc_id)}
gdrive_modified: {_yaml_str(modified_time)}
archived_by: {_yaml_str(ARCHIVED_BY)}
---
"""


def _iter_tabs(tabs: List[Dict[str, Any]]) -> Iterator[Dict[str, Any]]:
    """Yield tabs in document order, descending into nested ``childTabs``."""
    for t in tabs:
        yield t
        yield from _iter_tabs(t.get("childTabs", []))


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
    transcript_parts: List[str] = []
    is_meeting = section == "meetings"

    if tabs:
        for t in _iter_tabs(tabs):
            tab_title = t.get("tabProperties", {}).get("title", "")
            md_chunk = doc_tab_to_markdown(t.get("documentTab", {}), scrub_names=config.scrub_names)
            # Only meetings have a transcript output file; for general documents
            # a "Transcript" tab is ordinary content and stays in the notes.
            if is_meeting and "transcript" in tab_title.lower():
                if md_chunk.strip():
                    transcript_parts.append(md_chunk)
            elif md_chunk.strip():
                notes_parts.append(f"# {tab_title}\n\n{md_chunk}")
    elif "fallback_html" in doc_data:
        notes_parts.append(html_to_markdown(doc_data["fallback_html"]))
    else:
        notes_parts.append(doc_tab_to_markdown({"body": doc_data.get("body", {})}, scrub_names=config.scrub_names))
    transcript_md = "\n\n".join(transcript_parts)

    comments_md = format_comments_markdown(comments, scrub_names=config.scrub_names)
    if comments_md:
        notes_parts.append(comments_md)

    cleaned_notes = scrub_text("\n\n".join(notes_parts), is_meeting=is_meeting, is_transcript=False, config=config)
    cleaned_transcript = scrub_text(transcript_md, is_meeting=is_meeting, is_transcript=True, config=config) if transcript_md else ""

    # Metadata comes from Drive too: sanitize it exactly like the body.
    title = scrub_metadata(item_title, config)
    doc_id = scrub_metadata(doc["id"], config)
    modified_time = scrub_metadata(doc.get("modifiedTime", ""), config)
    doc_url = scrub_metadata(doc.get("webViewLink", ""), config)

    notes = _frontmatter(title, now_iso, doc_url, doc_id, modified_time) + f"\n{cleaned_notes}\n"
    transcript = ""
    if cleaned_transcript:
        transcript = _frontmatter(f"{title} (Transcript)", now_iso, doc_url, doc_id, modified_time) + f"\n{cleaned_transcript}\n"
    return notes, transcript
