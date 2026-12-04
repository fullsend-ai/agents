import re
import urllib.parse
from html.parser import HTMLParser
from typing import List, Tuple, Dict, Any, Optional

def _table_to_lines(table: Dict[str, Any], scrub_names: bool) -> List[str]:
    """Render a Docs API table as a Markdown table, converting each cell's content recursively."""
    rows = []
    for row in table.get("tableRows", []):
        cells = []
        for cell in row.get("tableCells", []):
            cell_lines = _elements_to_lines(cell.get("content", []), scrub_names)
            text = " ".join(line.strip() for line in cell_lines if line.strip())
            cells.append(text.replace("|", "\\|"))
        rows.append(cells)
    if not any(cell for row in rows for cell in row):
        return []
    width = max(len(r) for r in rows)
    out = [""]
    for idx, r in enumerate(rows):
        r = r + [""] * (width - len(r))
        out.append("| " + " | ".join(r) + " |")
        if idx == 0:
            out.append("|" + " --- |" * width)
    out.append("")
    return out


def _elements_to_lines(content: List[Dict[str, Any]], scrub_names: bool) -> List[str]:
    lines = []

    for elem in content:
        table = elem.get("table")
        if table:
            lines.extend(_table_to_lines(table, scrub_names))
            continue

        para = elem.get("paragraph")
        if not para:
            continue

        para_style = para.get("paragraphStyle", {}).get("namedStyleType", "")
        prefix = ""
        if para_style == "HEADING_1":
            prefix = "# "
        elif para_style == "HEADING_2":
            prefix = "## "
        elif para_style == "HEADING_3":
            prefix = "### "
        elif para_style == "HEADING_4":
            prefix = "#### "

        # Check for list bullet
        bullet = para.get("bullet")
        if bullet:
            nesting_level = bullet.get("nestingLevel", 0)
            indent = "  " * nesting_level
            prefix = f"{indent}* "

        para_text = []
        for pe in para.get("elements", []):
            # Check for Person chip / mention (@user)
            person = pe.get("person")
            if person:
                props = person.get("personProperties", {})
                person_name = props.get("name") or props.get("email") or "mention"
                if scrub_names:
                    person_name = "[attendee]"
                para_text.append(f"@{person_name} ")
                continue

            tr = pe.get("textRun")
            if not tr:
                continue

            raw_txt = tr.get("content", "")
            ts = tr.get("textStyle", {})
            link = ts.get("link", {}).get("url")

            # Unwrap google tracking url
            if link and "google.com/url?" in link:
                parsed = urllib.parse.urlparse(link)
                qs = urllib.parse.parse_qs(parsed.query)
                if 'q' in qs and qs['q']:
                    link = qs['q'][0]

            # Bold / Italic
            is_bold = ts.get("bold")
            is_italic = ts.get("italic")

            txt = raw_txt
            # Avoid markdown markers on pure whitespace / trailing newlines
            ws_prefix = ""
            ws_suffix = ""
            m = re.match(r"^(\s*)(.*?)(\s*)$", txt, re.DOTALL)
            if m:
                ws_prefix, core, ws_suffix = m.groups()
                if core:
                    if is_bold and is_italic:
                        core = f"***{core}***"
                    elif is_bold:
                        core = f"**{core}**"
                    elif is_italic:
                        core = f"*{core}*"

                    if link:
                        core = f"[{core}]({link})"
                    txt = f"{ws_prefix}{core}{ws_suffix}"

            para_text.append(txt)

        line_str = "".join(para_text).rstrip("\n")
        if line_str:
            lines.append(f"{prefix}{line_str}")
        else:
            lines.append("")

    return lines


def doc_tab_to_markdown(tab_content: Dict[str, Any], scrub_names: bool = False) -> str:
    """
    Converts Google Docs API v1 DocumentTab JSON to clean Markdown.
    Preserves headings, links, bullet points, tables, and inline styling.
    """
    content = tab_content.get("body", {}).get("content", [])
    md = "\n".join(_elements_to_lines(content, scrub_names))
    md = re.sub(r'\n{3,}', '\n\n', md).strip()
    return md

class GDocsHTMLToMarkdown(HTMLParser):
    def __init__(self):
        super().__init__()
        self.result: List[str] = []
        self.list_stack: List[str] = []
        self.in_link = False
        self.link_href = ""
        self.link_text: List[str] = []
        self.in_style = False
        self.in_script = False

    def handle_starttag(self, tag: str, attrs: List[Tuple[str, str]]):
        attrs_dict = dict(attrs)
        if tag in ['style', 'head']:
            self.in_style = True
        elif tag == 'script':
            self.in_script = True
        elif self.in_style or self.in_script:
            return
        elif tag in ['h1', 'h2', 'h3', 'h4', 'h5', 'h6']:
            level = int(tag[1])
            self.result.append("\n\n" + "#" * level + " ")
        elif tag == 'p':
            self.result.append("\n\n")
        elif tag == 'br':
            self.result.append("\n")
        elif tag in ['ul', 'ol']:
            self.list_stack.append(tag)
            self.result.append("\n")
        elif tag == 'li':
            indent = "  " * max(0, len(self.list_stack) - 1)
            bullet = "* " if self.list_stack and self.list_stack[-1] == 'ul' else "1. "
            self.result.append(f"\n{indent}{bullet}")
        elif tag == 'a':
            href = attrs_dict.get('href', '')
            if "google.com/url?" in href:
                parsed = urllib.parse.urlparse(href)
                qs = urllib.parse.parse_qs(parsed.query)
                if 'q' in qs and qs['q']:
                    href = qs['q'][0]
            self.in_link = True
            self.link_href = href
            self.link_text = []
        elif tag in ['b', 'strong']:
            self.result.append("**")
        elif tag in ['i', 'em']:
            self.result.append("*")

    def handle_endtag(self, tag: str):
        if tag in ['style', 'head']:
            self.in_style = False
        elif tag == 'script':
            self.in_script = False
        elif self.in_style or self.in_script:
            return
        elif tag == 'a' and self.in_link:
            text = "".join(self.link_text).strip()
            if text:
                self.result.append(f"[{text}]({self.link_href})")
            elif self.link_href:
                self.result.append(f"<{self.link_href}>")
            self.in_link = False
        elif tag in ['ul', 'ol']:
            if self.list_stack:
                self.list_stack.pop()
            self.result.append("\n")
        elif tag in ['b', 'strong']:
            self.result.append("**")
        elif tag in ['i', 'em']:
            self.result.append("*")

    def handle_data(self, data: str):
        if self.in_style or self.in_script:
            return
        if self.in_link:
            self.link_text.append(data)
        else:
            self.result.append(data)

    def get_markdown(self) -> str:
        md = "".join(self.result)
        md = re.sub(r'[ \t]+', ' ', md)
        md = re.sub(r' \n', '\n', md)
        md = re.sub(r'\n{3,}', '\n\n', md).strip()
        return md

def html_to_markdown(html_content: str) -> str:
    parser = GDocsHTMLToMarkdown()
    parser.feed(html_content)
    return parser.get_markdown()

def format_comments_markdown(comments: List[Dict[str, Any]], scrub_names: bool = False) -> str:
    if not comments:
        return ""

    lines = ["\n\n---\n\n## Comments\n"]
    for c in comments:
        cid = c.get("id", "")
        author = "[attendee]" if scrub_names else c.get("author", {}).get("displayName", "Unknown")
        date_str = c.get("createdTime", "")[:10]
        resolved = " [Resolved]" if c.get("resolved") else ""

        lines.append(f"### comment.{cid}{resolved}")
        lines.append(f"- **Author:** {author} ({date_str})\n")

        quoted = c.get("quotedFileContent", {}).get("value")
        if quoted:
            lines.append(f"> {quoted}\n")

        lines.append(f"{c.get('content', '')}\n")

        replies = c.get("replies", [])
        if replies:
            lines.append("**Replies:**")
            for r in replies:
                r_author = "[attendee]" if scrub_names else r.get("author", {}).get("displayName", "Unknown")
                r_date = r.get("createdTime", "")[:10]
                lines.append(f"- *{r_author}* ({r_date}): {r.get('content', '')}")
            lines.append("")

    return "\n".join(lines).strip()
