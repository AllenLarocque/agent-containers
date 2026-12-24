#!/usr/bin/env bash
# Install zotero-mcp (python.txt) into /opt/zotero/venv, and our one script, zotero-papers. Usage: install.sh <dir>
set -euo pipefail
dir=${1:?directory holding python.txt and zotero-papers}
out=/opt/zotero
export UV_PYTHON_DOWNLOADS=never UV_NO_CACHE=1   # only the distro /usr/bin/python3
uv venv --python /usr/bin/python3 "$out/venv"
uv pip install --python "$out/venv/bin/python" -r "$dir/python.txt"
uv pip freeze --python "$out/venv/bin/python" > "$out/python.freeze"
install -m 0755 "$dir/zotero-papers" "$out/zotero-papers"
ln -sf "$out/venv/bin/zotero-mcp" /usr/local/bin/zotero-mcp
ln -sf "$out/zotero-papers" /usr/local/bin/zotero-papers
chmod -R a+rX "$out"
