#!/usr/bin/env python3
"""MCP-сервер zcode-connector: Гугл-таблицы, документы и поиск по Диску от аккаунта владельца.

Запускается плагином по stdio. Вход и ключи — в gauth.py (связка ключей macOS).
Ничего не печатает в stdout, кроме протокола MCP: сообщения — только в stderr.
"""

import json
import os
import re
import sys

# Соседний модуль входа ищется рядом со скриптом, как бы сервер ни был запущен
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from googleapiclient.discovery import build
from googleapiclient.errors import HttpError
from mcp.server.mcpserver import MCPServer

import gauth

mcp = MCPServer("zcode-connector", instructions=(
    "Доступ к Гуглу от аккаунта владельца. Таблицы и документы: чтение и запись, Диск: поиск по названию. "
    "Перед записью прочитать то, что собираетесь менять."
))


def log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


def _service(name: str, version: str):
    return build(name, version, credentials=gauth.creds(), cache_discovery=False)


def sheets():
    return _service("sheets", "v4")


def docs():
    return _service("docs", "v1")


def drive():
    return _service("drive", "v3")


_ID_PATTERNS = [
    ("spreadsheets", re.compile(r"/spreadsheets/d/([A-Za-z0-9_-]{20,})")),
    ("document", re.compile(r"/document/d/([A-Za-z0-9_-]{20,})")),
    ("file", re.compile(r"/file/d/([A-Za-z0-9_-]{20,})")),
    ("folders", re.compile(r"/folders/([A-Za-z0-9_-]{20,})")),
]


def file_id(id_or_url: str) -> str:
    """Принимает и идентификатор, и ссылку на файл — из ссылки достаёт идентификатор."""
    s = (id_or_url or "").strip()
    for _, pattern in _ID_PATTERNS:
        m = pattern.search(s)
        if m:
            return m.group(1)
    return s


def _err(e: HttpError) -> str:
    """Причину ошибки Гугла — на экран, без тела ответа с лишними полями."""
    try:
        detail = json.loads(e.content.decode()).get("error", {}).get("message", "")
    except Exception:
        detail = str(e)[:300]
    return f"Ошибка Гугла ({e.resp.status}): {detail}"


def _quote(sheet: str) -> str:
    return "'" + sheet.replace("'", "''") + "'"


# --- Диск: поиск --------------------------------------------------------------------------------

@mcp.tool(description=(
    "Find Google Sheets spreadsheets by name on the owner's Drive. "
    "Returns id, name, modified time and url for each match. Empty query lists recent spreadsheets."
))
def find_spreadsheets(query: str = "", max_results: int = 20) -> list[dict]:
    return _find("application/vnd.google-apps.spreadsheet", query, max_results)


@mcp.tool(description=(
    "Find Google Docs documents by name on the owner's Drive. "
    "Returns id, name, modified time and url for each match. Empty query lists recent documents."
))
def find_documents(query: str = "", max_results: int = 20) -> list[dict]:
    return _find("application/vnd.google-apps.document", query, max_results)


def _find(mime: str, query: str, max_results: int) -> list[dict]:
    q = f"mimeType = '{mime}' and trashed = false"
    if query.strip():
        words = query.strip().replace("'", "\\'")
        q += " and " + " and ".join(f"name contains '{w}'" for w in words.split())
    res = drive().files().list(
        q=q, fields="files(id,name,modifiedTime,webViewLink)",
        orderBy="modifiedTime desc", pageSize=max(1, min(max_results, 100)),
    ).execute()
    return [{"id": f["id"], "name": f["name"], "modified": f.get("modifiedTime", ""), "url": f.get("webViewLink", "")}
            for f in res.get("files", [])]


# --- Таблицы ------------------------------------------------------------------------------------

@mcp.tool(description=(
    "Describe a Google Sheets spreadsheet: title and its sheets (tabs) with id, row and column counts. "
    "Accepts a spreadsheet id or its URL."
))
def sheet_info(spreadsheet_id: str) -> dict:
    try:
        s = sheets().spreadsheets().get(spreadsheetId=file_id(spreadsheet_id)).execute()
    except HttpError as e:
        return {"error": _err(e)}
    # Новые версии API отдают заголовок, id и размеры вкладки внутри properties, старые — на верхнем уровне
    return {
        "title": s.get("properties", {}).get("title", ""),
        "url": s.get("spreadsheetUrl", ""),
        "sheets": [{"name": sh.get("properties", {}).get("title", ""),
                    "id": sh.get("properties", {}).get("sheetId", sh.get("sheetId")),
                    "rows": sh.get("properties", {}).get("gridProperties", {}).get("rowCount", 0),
                    "cols": sh.get("properties", {}).get("gridProperties", {}).get("columnCount", 0)}
                   for sh in s.get("sheets", [])],
    }


@mcp.tool(description=(
    "Read cell values from a Google Sheets spreadsheet. "
    "`range` is in A1 notation with the tab name, for example 'Автор user flows'!A1:L50 or Лист1!A:C. "
    "Returns rows as arrays of strings; empty trailing cells are trimmed. Use sheet_info to learn tab names."
))
def sheet_read(spreadsheet_id: str, range: str, max_rows: int = 200) -> dict:
    try:
        res = sheets().spreadsheets().values().get(
            spreadsheetId=file_id(spreadsheet_id), range=range, majorDimension="ROWS",
        ).execute()
    except HttpError as e:
        return {"error": _err(e)}
    rows = res.get("values", [])
    return {"range": res.get("range", range), "truncated": len(rows) > max_rows, "rows": rows[:max_rows]}


@mcp.tool(description=(
    "Write values into a Google Sheets spreadsheet starting at `range` (A1 notation with tab name). "
    "`values` is an array of rows, each an array of cell strings; overwrites existing cells. "
    "RAW writes text as is (formulas are not evaluated), USER_ENTERED lets Sheets parse numbers, dates and formulas."
))
def sheet_write(spreadsheet_id: str, range: str, values: list[list], input_option: str = "USER_ENTERED") -> dict:
    try:
        res = sheets().spreadsheets().values().update(
            spreadsheetId=file_id(spreadsheet_id), range=range, valueInputOption=input_option,
            body={"values": values},
        ).execute()
    except HttpError as e:
        return {"error": _err(e)}
    return {"updated_range": res.get("updatedRange", ""), "updated_cells": res.get("updatedCells", 0),
            "updated_rows": res.get("updatedRows", 0)}


@mcp.tool(description=(
    "Append rows after the last filled row of a table in a Google Sheets spreadsheet. "
    "`range` names the table, for example 'Баги'!A:F. Existing data is never overwritten."
))
def sheet_append(spreadsheet_id: str, range: str, values: list[list], input_option: str = "USER_ENTERED") -> dict:
    try:
        res = sheets().spreadsheets().values().append(
            spreadsheetId=file_id(spreadsheet_id), range=range, valueInputOption=input_option,
            insertDataOption="INSERT_ROWS", body={"values": values},
        ).execute()
    except HttpError as e:
        return {"error": _err(e)}
    u = res.get("updates", {})
    return {"updated_range": u.get("updatedRange", ""), "updated_rows": u.get("updatedRows", 0)}


@mcp.tool(description=(
    "Change the structure of a Google Sheets spreadsheet with one or more raw Sheets API requests "
    "(addSheet, updateCells, repeatCell for number format, setDataValidation for dropdown lists, "
    "mergeCells, deleteDimension and so on). Use for anything cell values cannot express."
))
def sheet_batch_update(spreadsheet_id: str, requests: list[dict]) -> dict:
    try:
        res = sheets().spreadsheets().batchUpdate(
            spreadsheetId=file_id(spreadsheet_id), body={"requests": requests},
        ).execute()
    except HttpError as e:
        return {"error": _err(e)}
    return {"replies": res.get("replies", []), "applied": len(requests)}


# --- Документы ----------------------------------------------------------------------------------

@mcp.tool(description=(
    "Read a Google Docs document as text: headings, paragraphs, lists and tables. "
    "Returns a document_id and the text; use the returned document_id for doc_append and doc_batch_update. "
    "Accepts a document id or its URL."
))
def doc_read(document_id: str, max_chars: int = 60000) -> dict:
    try:
        d = docs().documents().get(documentId=file_id(document_id)).execute()
    except HttpError as e:
        return {"error": _err(e)}
    out = []
    for block in d.get("body", {}).get("content", []):
        if "paragraph" in block:
            p = block["paragraph"]
            text = "".join(el.get("textRun", {}).get("content", "") for el in p.get("elements", []))
            text = text.rstrip("\n")
            style = p.get("paragraphStyle", {}).get("namedStyleType", "")
            if style == "HEADING_1":
                text = "# " + text.strip()
            elif style == "HEADING_2":
                text = "## " + text.strip()
            elif style == "HEADING_3":
                text = "### " + text.strip()
            out.append(text)
        elif "table" in block:
            for row in block["table"].get("tableRows", []):
                cells = []
                for cell in row.get("tableCells", []):
                    cells.append(" ".join(
                        "".join(el.get("textRun", {}).get("content", "") for el in p.get("elements", [])).strip()
                        for p in cell.get("content", []) if "paragraph" in p
                    ).strip())
                out.append("| " + " | ".join(cells) + " |")
    text = "\n".join(out)
    return {"document_id": d.get("documentId", ""), "title": d.get("title", ""),
            "truncated": len(text) > max_chars, "text": text[:max_chars]}


@mcp.tool(description=(
    "Append text to the end of a Google Docs document body. "
    "`text` may contain markdown-style headings (# , ## , ### ) and blank lines; each line becomes a paragraph. "
    "For insertions in the middle or rich formatting use doc_batch_update."
))
def doc_append(document_id: str, text: str) -> dict:
    try:
        d = docs().documents().get(documentId=file_id(document_id)).execute()
        # Вставлять можно только перед последним переводом строки тела: индекс endIndex сам Гугл отвергает
        pos = d.get("body", {}).get("content", [])[-1]["endIndex"] - 1
        requests = []
        paragraphs = 0
        for line in text.split("\n"):
            m = re.match(r"^(#{1,3}) (.*)$", line)
            heading = len(m.group(1)) if m else 0
            body = m.group(2) if m else line
            requests.append({"insertText": {"location": {"index": pos}, "text": body + "\n"}})
            if heading:
                requests.append({"updateParagraphStyle": {
                    "range": {"startIndex": pos, "endIndex": pos + len(body)},
                    "paragraphStyle": {"namedStyleType": f"HEADING_{heading}"}, "fields": "namedStyleType",
                }})
            pos += len(body) + 1
            paragraphs += 1
        docs().documents().batchUpdate(documentId=d["documentId"], body={"requests": requests}).execute()
    except HttpError as e:
        return {"error": _err(e)}
    return {"document_id": d.get("documentId", ""), "appended_paragraphs": paragraphs}


@mcp.tool(description=(
    "Apply one or more raw Google Docs API requests (insertText, deleteContentRange, updateParagraphStyle, "
    "insertTable, replaceAllText and so on). Indices refer to the document as Docs API counts them: "
    "read the document with doc_read first, and for index-precise edits get them from the Docs API structure."
))
def doc_batch_update(document_id: str, requests: list[dict]) -> dict:
    try:
        res = docs().documents().batchUpdate(
            documentId=file_id(document_id), body={"requests": requests},
        ).execute()
    except HttpError as e:
        return {"error": _err(e)}
    return {"replies": res.get("replies", []), "applied": len(requests)}


if __name__ == "__main__":
    mcp.run()
