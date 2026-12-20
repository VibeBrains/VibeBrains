"""Вход агента в Гугл от аккаунта владельца: ключи и токен живут в связке ключей macOS.

В связке, сервис `google-zcode-connector`:
  client_id, client_secret — ключ OAuth-приложения ZCode Connector (Desktop-клиент в Google Cloud)
  token                   — refresh-токен в base64, JSON

Запуск как скрипт:
  gauth.py login  — новый вход: ссылку согласия пишет в .login_url рядом с собой (права 0600)
                    и ждёт «Разрешить» на localhost:8765 до 15 минут
  gauth.py token  — проверить, что сохранённый токен работает
"""

import base64
import json
import os
import subprocess
import sys
import threading
import time

from google.auth.transport.requests import Request
from google.oauth2.credentials import Credentials
from google_auth_oauthlib.flow import InstalledAppFlow

SERVICE = "google-zcode-connector"
SCOPES = [
    "https://www.googleapis.com/auth/spreadsheets",
    "https://www.googleapis.com/auth/documents",
    "https://www.googleapis.com/auth/drive.readonly",
]
PORT = 8765


def keychain(name: str) -> str:
    out = subprocess.run(
        ["security", "find-generic-password", "-s", SERVICE, "-a", name, "-w"],
        capture_output=True, text=True,
    )
    return out.stdout.strip() if out.returncode == 0 else ""


def save(name: str, value: str) -> None:
    subprocess.run(
        ["security", "add-generic-password", "-U", "-s", SERVICE, "-a", name, "-w", value],
        check=True,
    )


def client_config() -> dict:
    cid, secret = keychain("client_id"), keychain("client_secret")
    if not cid or not secret:
        sys.exit("Нет ключа приложения в связке: клиент OAuth не создан")
    return {
        "installed": {
            "client_id": cid,
            "client_secret": secret,
            "auth_uri": "https://accounts.google.com/o/oauth2/auth",
            "token_uri": "https://oauth2.googleapis.com/token",
        }
    }


def creds() -> Credentials:
    """Сохранённый токен; при необходимости обновляет и перезаписывает его."""
    raw = keychain("token")
    if not raw:
        sys.exit("Нет токена: один раз выполните login")
    data = json.loads(base64.b64decode(raw))
    c = Credentials(
        token=None, refresh_token=data["refresh_token"], token_uri=data["token_uri"],
        client_id=data["client_id"], client_secret=data["client_secret"], scopes=SCOPES,
    )
    c.refresh(Request())
    save("token", base64.b64encode(json.dumps({
        "refresh_token": c.refresh_token, "token_uri": data["token_uri"],
        "client_id": data["client_id"], "client_secret": data["client_secret"],
    }).encode()).decode())
    return c


def login() -> None:
    flow = InstalledAppFlow.from_client_config(client_config(), SCOPES)
    link_file = os.path.join(os.path.dirname(os.path.abspath(__file__)), ".login_url")

    def wait():
        nonlocal c
        try:
            c = flow.run_local_server(port=PORT, open_browser=False, timeout_seconds=900)
        except Exception as e:  # таймаут или отказ — причина на экран, без трассировки
            print(f"Вход не завершён: {type(e).__name__}: {str(e)[:300]}", flush=True)
            os._exit(2)

    c = None
    # Адрес возврата — ровно тот, который приёмник ставит сам: с косой чертой в конце
    flow.redirect_uri = f"http://localhost:{PORT}/"
    auth_url, auth_state = flow.authorization_url(access_type="offline", prompt="consent")
    # Приёмник внутри run_local_server построил бы вторую ссылку с другим state — тогда
    # ответ на нашу ссылку он отверг бы как подмену. Он должен ждать ровно нашу ссылку.
    flow.authorization_url = lambda **kw: (auth_url, auth_state)
    threading.Thread(target=wait, daemon=True).start()
    fd = os.open(link_file, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(auth_url)
    print(f"Ссылка согласия записана в {link_file}; жду «Разрешить» до 15 минут", flush=True)
    while c is None:
        time.sleep(1)
    if not c.refresh_token:
        sys.exit("Гугл не выдал долгоживущий токен")
    cfg = client_config()["installed"]
    save("token", base64.b64encode(json.dumps({
        "refresh_token": c.refresh_token, "token_uri": cfg["token_uri"],
        "client_id": cfg["client_id"], "client_secret": cfg["client_secret"],
    }).encode()).decode())
    try:
        os.remove(link_file)
    except OSError:
        pass
    print("Готово: доступ к Гуглу сохранён в связку ключей")


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else "token"
    if mode == "login":
        login()
    else:
        creds()
        print("Токен работает")
