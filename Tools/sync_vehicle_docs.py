#!/usr/bin/env python3
"""Sync vehicle compatibility tables in READMEs and GitHub Pages from docs/data/vehicles.json."""
from __future__ import annotations

import argparse
import html
import json
from pathlib import Path
import re
import sys

BEGIN_MD = "<!-- BEGIN VEHICLE_TABLE -->"
END_MD = "<!-- END VEHICLE_TABLE -->"
BEGIN_HTML = "<!-- BEGIN GENERATED_MODELS -->"
END_HTML = "<!-- END GENERATED_MODELS -->"
ALLOWED_STATUS = {"已验证": "good", "已有适配": "", "实验": "test"}


def load_dataset(repo_root: Path) -> dict:
    data_path = repo_root / "docs" / "data" / "vehicles.json"
    dataset = json.loads(data_path.read_text(encoding="utf-8"))
    assert dataset.get("schemaVersion") == 1, "Unsupported schemaVersion"
    vehicles = dataset.get("vehicles")
    assert isinstance(vehicles, list) and vehicles, "vehicles list must not be empty"
    seen_ids: set[str] = set()
    required_keys = [
        "id", "brand", "brandEn", "models", "modelsEn", "status",
        "statusLabel", "statusLabelEn", "connection", "connectionEn",
        "defaultIP", "defaultIPEn", "officialApp", "officialAppEn",
        "minVersion", "notes", "notesEn", "docPath", "docPathEn",
        "docLabel", "docLabelEn",
    ]
    for item in vehicles:
        for key in required_keys:
            val = item.get(key)
            if not isinstance(val, str) or not val.strip():
                raise ValueError(f"Vehicle {item.get('id')} missing non-empty string field: {key}")
        vid = item["id"]
        if vid in seen_ids:
            raise ValueError(f"Duplicate vehicle id: {vid}")
        seen_ids.add(vid)
        if item["status"] not in ALLOWED_STATUS:
            raise ValueError(f"Invalid status '{item['status']}' on {vid}")
        for path_key in ("docPath", "docPathEn"):
            target = item[path_key]
            if target.startswith(("http://", "https://")):
                continue
            file_part = target.split("#", 1)[0]
            if not (repo_root / file_part).exists():
                raise FileNotFoundError(f"Vehicle {vid} {path_key} points to missing file: {file_part}")
    return dataset


def escape_md(text: str) -> str:
    return text.replace("|", "\\|").replace("\n", " ")


def render_markdown_table(dataset: dict, english: bool = False) -> str:
    if english:
        lines = [
            "| Brand / Dashboard | Status | Connection & Default IP | Official App Requirement | Min Version | Notes & Guide |",
            "| --- | --- | --- | --- | --- | --- |",
        ]
    else:
        lines = [
            "| 品牌 / 车型与尺寸 | 状态 | 连接方式与默认 IP | 官方 App 配合 | 最低版本 | 说明与文档 |",
            "| --- | --- | --- | --- | --- | --- |",
        ]
    for v in dataset["vehicles"]:
        brand = v["brandEn"] if english else v["brand"]
        models = v["modelsEn"] if english else v["models"]
        status = v["statusLabelEn"] if english else v["statusLabel"]
        conn = v["connectionEn"] if english else v["connection"]
        ip = v["defaultIPEn"] if english else v["defaultIP"]
        app = v["officialAppEn"] if english else v["officialApp"]
        ver = v["minVersion"]
        notes = v["notesEn"] if english else v["notes"]
        doc_path = v["docPathEn"] if english else v["docPath"]
        doc_label = v["docLabelEn"] if english else v["docLabel"]
        lines.append(
            f"| **{escape_md(brand)}** · {escape_md(models)} "
            f"| {escape_md(status)} "
            f"| {escape_md(conn)}（IP：{escape_md(ip)}） " if not english else
            f"| **{escape_md(brand)}** · {escape_md(models)} "
            f"| {escape_md(status)} "
            f"| {escape_md(conn)} (IP: {escape_md(ip)}) "
        )
        lines[-1] += (
            f"| {escape_md(app)} "
            f"| `{escape_md(ver)}` "
            f"| {escape_md(notes)} [{escape_md(doc_label)}]({doc_path}) |"
        )
    return "\n".join(lines)


def render_pages_html(dataset: dict) -> str:
    blob_base = dataset["repositoryBlobBase"].rstrip("/") + "/"
    rows: list[str] = []
    for v in dataset["vehicles"]:
        state_cls = ALLOWED_STATUS[v["status"]]
        cls_attr = f"state {state_cls}".strip()
        doc_url = v["docPath"]
        if not doc_url.startswith(("http://", "https://")):
            doc_url = blob_base + doc_url.lstrip("/")
        rows.append(
            f'        <li class="model" data-status="{html.escape(v["status"], quote=True)}">\n'
            f'          <div class="model-main">\n'
            f'            <div class="model-name"><span class="model-brand">{html.escape(v["brand"])}</span>'
            f'<strong>{html.escape(v["models"])}</strong></div>\n'
            f'            <dl class="model-meta">\n'
            f'              <div><dt>连接</dt><dd>{html.escape(v["connection"])}</dd></div>\n'
            f'              <div><dt>默认 IP</dt><dd><code>{html.escape(v["defaultIP"])}</code></dd></div>\n'
            f'              <div><dt>官方 App</dt><dd>{html.escape(v["officialApp"])}</dd></div>\n'
            f'              <div><dt>版本</dt><dd>{html.escape(v["minVersion"])}</dd></div>\n'
            f'            </dl>\n'
            f'          </div>\n'
            f'          <span class="{cls_attr}">{html.escape(v["statusLabel"])}</span>\n'
            f'          <details class="model-details"><summary>验证说明与文档</summary>'
            f'<p>{html.escape(v["notes"])} '
            f'<a class="text-link" href="{html.escape(doc_url, quote=True)}">{html.escape(v["docLabel"])}</a></p></details>\n'
            f'        </li>'
        )
    return "\n".join(rows)


def replace_block(content: str, begin: str, end: str, replacement: str, label: str) -> str:
    if begin not in content or end not in content:
        raise ValueError(f"Missing markers {begin} .. {end} in {label}")
    pre, rest = content.split(begin, 1)
    _, post = rest.split(end, 1)
    return f"{pre}{begin}\n{replacement}\n{end}{post}"


def sync_file(path: Path, new_content: str, check_only: bool, dirty: list[str]) -> None:
    old = path.read_text(encoding="utf-8") if path.exists() else None
    if old != new_content:
        if check_only:
            dirty.append(str(path))
        else:
            path.write_text(new_content, encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pages-dir", type=Path, help="Optional gh-pages directory to sync vehicles.json and index.html")
    parser.add_argument("--check", action="store_true", help="Verify generated sections without modifying files")
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parents[1]
    dataset = load_dataset(repo_root)
    dirty: list[str] = []

    for filename, is_en in [("README.md", False), ("README.en.md", True)]:
        path = repo_root / filename
        text = path.read_text(encoding="utf-8")
        updated = replace_block(text, BEGIN_MD, END_MD, render_markdown_table(dataset, english=is_en), filename)
        sync_file(path, updated, args.check, dirty)

    pages_dir = args.pages_dir
    if pages_dir is None:
        candidate = repo_root.parent / "CarWithin-pages-review"
        if (candidate / "index.html").exists():
            pages_dir = candidate

    if pages_dir is not None:
        pages_json = json.dumps(dataset, ensure_ascii=False, indent=2) + "\n"
        sync_file(pages_dir / "vehicles.json", pages_json, args.check, dirty)

        index_path = pages_dir / "index.html"
        index_html = index_path.read_text(encoding="utf-8")
        rendered_rows = render_pages_html(dataset)
        updated_html = replace_block(index_html, BEGIN_HTML, END_HTML, rendered_rows, "index.html")
        count = len(dataset["vehicles"])
        updated_html = re.sub(
            r'(<p class="model-count" id="model-matches" role="status">)显示 \d+ 条适配记录(</p>)',
            rf"\g<1>显示 {count} 条适配记录\g<2>",
            updated_html,
            count=1,
        )
        sync_file(index_path, updated_html, args.check, dirty)

    if dirty:
        print("Out-of-sync vehicle documentation files:", file=sys.stderr)
        for item in dirty:
            print(f"  - {item}", file=sys.stderr)
        return 1
    print(f"OK: synced {len(dataset['vehicles'])} vehicle records.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
