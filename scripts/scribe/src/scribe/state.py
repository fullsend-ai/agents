import re
from pathlib import Path
from typing import Dict, Any, Optional

def read_frontmatter(file_path: Path) -> Dict[str, str]:
    """
    Extracts key-value pairs from YAML frontmatter in a markdown file.
    """
    if not file_path.exists():
        return {}

    try:
        content = file_path.read_text(encoding="utf-8")
        m = re.match(r"^---\n(.*?)\n---\n", content, re.DOTALL)
        if not m:
            return {}

        fields = {}
        for line in m.group(1).splitlines():
            if ":" in line:
                k, v = line.split(":", 1)
                fields[k.strip()] = v.strip().strip('"').strip("'")
        return fields
    except Exception:
        return {}

def should_sync(doc: Dict[str, Any], target_file: Path) -> bool:
    """
    Checks if a Google Drive document needs to be downloaded / updated.
    Returns True if:
    1. Local file does not exist yet.
    2. Local file exists, but gdrive_modified in frontmatter is different from doc['modifiedTime'].
    """
    if not target_file.exists():
        return True

    fm = read_frontmatter(target_file)
    last_modified = fm.get("gdrive_modified")
    current_modified = doc.get("modifiedTime")

    if not last_modified or not current_modified:
        return True

    # If the timestamps match, the file is already up to date
    return last_modified != current_modified
