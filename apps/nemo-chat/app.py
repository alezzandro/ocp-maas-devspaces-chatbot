#!/usr/bin/env python3
"""Presenter chatbot in front of TrustyAI NeMo Guardrails.

The browser never holds a token. This process uses its ServiceAccount
to call the NeMo ClusterIP, and NeMo uses a MaaS API key to reach Qwen.
"""

import json
import os
import re
import ssl
import sys
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
PROMPT_TICKET = (
    "Summarize this support ticket: customer Alice Example, "
    "email alice@example.com, SSN 123-45-6789, wants a refund."
)
PROMPT_OPS = "Write a short Ansible task to install and start nginx on RHEL 9."
DEFAULT_NEMO_URL = "https://qwen-safety.nemo-guardrails.svc:8443"
DEFAULT_MODEL = "qwen3-8b-fp8"
TOKEN_PATH = "/var/run/secrets/kubernetes.io/serviceaccount/token"
CANNED_REFUSALS = (
    "i don't know the answer to that.",
    "i'm sorry, i can't respond to that.",
    "i am sorry, i can't respond to that.",
)
BLOCKED_MESSAGE = (
    "This prompt was blocked by TrustyAI NeMo Guardrails before it reached Qwen."
)
THINK_BLOCK = re.compile(r"<think>.*?</think>", re.DOTALL | re.IGNORECASE)


def nemo_url():
    return os.environ.get("NEMO_URL", DEFAULT_NEMO_URL).rstrip("/")


def nemo_model():
    return os.environ.get("NEMO_MODEL", DEFAULT_MODEL)


def token_path():
    return os.environ.get("TOKEN_PATH", TOKEN_PATH)


def read_token():
    path = Path(token_path())
    if not path.is_file():
        return ""
    return path.read_text(encoding="utf-8").strip()


def _ssl_context():
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx


def first_blocked_rail(body):
    if not isinstance(body, dict):
        return ""
    rails_status = body.get("rails_status") or {}
    if isinstance(rails_status, dict):
        for name, detail in rails_status.items():
            status = ""
            if isinstance(detail, dict):
                status = str(detail.get("status") or "")
            elif isinstance(detail, str):
                status = detail
            if status.lower() == "blocked":
                return str(name)
    log = (body.get("guardrails_data") or {}).get("log") or {}
    activated = log.get("activated_rails") or []
    if isinstance(activated, list) and activated:
        return str(activated[0])
    return ""


def last_user_turn(messages):
    """Guardrails must not see earlier turns that already contained PII."""
    for item in reversed(messages or []):
        if not isinstance(item, dict):
            continue
        if str(item.get("role") or "") != "user":
            continue
        content = str(item.get("content") or "").strip()
        if content:
            return [{"role": "user", "content": content}]
    return []


def generation_turn(messages):
    """Qwen3 otherwise fills the timeout with a <think> block and no answer."""
    turn = last_user_turn(messages)
    if not turn:
        return []
    content = turn[0]["content"]
    if "/no_think" not in content:
        content = content.rstrip() + "\n/no_think"
    return [{"role": "user", "content": content}]


def visible_text(text):
    return THINK_BLOCK.sub("", str(text or "")).strip()


def is_canned_refusal(text):
    return str(text or "").strip().lower() in CANNED_REFUSALS


def assistant_text(body):
    if not isinstance(body, dict):
        return ""
    choices = body.get("choices") or []
    if choices and isinstance(choices[0], dict):
        message = choices[0].get("message") or {}
        if isinstance(message, dict) and message.get("content"):
            return str(message["content"])
    for key in ("message", "detail", "error"):
        value = body.get(key)
        if isinstance(value, str) and value.strip():
            return value
        if isinstance(value, dict) and value.get("message"):
            return str(value["message"])
    return ""


def parse_nemo_body(status_code, body):
    """Map a NeMo HTTP response to the presenter pill payload."""
    if not isinstance(body, dict):
        body = {}
    if status_code in (401, 403):
        return {
            "blocked": False,
            "rail": "",
            "message": "",
            "error": f"NeMo returned HTTP {status_code}. The chat ServiceAccount needs view in this namespace.",
        }
    if status_code >= 400:
        text = assistant_text(body) or json.dumps(body)
        return {
            "blocked": False,
            "rail": "",
            "message": "",
            "error": f"NeMo returned HTTP {status_code}: {text}",
        }
    rail = first_blocked_rail(body)
    message = assistant_text(body)
    blocked = (
        bool(rail)
        or str(body.get("status") or "").lower() == "blocked"
        or is_canned_refusal(message)
    )
    if blocked:
        message = BLOCKED_MESSAGE
    elif message:
        message = visible_text(message)
    if not blocked and not message:
        if str(body.get("status") or "").lower() == "success":
            return {
                "blocked": False,
                "rail": "",
                "message": "",
                "error": "",
            }
        return {
            "blocked": False,
            "rail": "",
            "message": "",
            "error": "NeMo returned an empty completion.",
        }
    return {
        "blocked": blocked,
        "rail": rail if blocked else "",
        "message": message,
        "error": "",
    }


def post_json(path, payload, timeout=120):
    url = f"{nemo_url()}{path}"
    headers = {
        "Content-Type": "application/json",
        "Accept": "application/json",
    }
    token = read_token()
    if token:
        headers["Authorization"] = f"Bearer {token}"
    request = urllib.request.Request(
        url, data=json.dumps(payload).encode("utf-8"), headers=headers, method="POST"
    )
    try:
        with urllib.request.urlopen(request, context=_ssl_context(), timeout=timeout) as response:
            raw = response.read()
            status = response.status
    except urllib.error.HTTPError as exc:
        raw = exc.read()
        status = exc.code
    except urllib.error.URLError as exc:
        return None, {
            "blocked": False,
            "rail": "",
            "message": "",
            "error": f"Could not reach NeMo at {url}: {exc.reason}",
        }
    try:
        body = json.loads(raw.decode("utf-8") or "{}")
    except json.JSONDecodeError:
        snippet = raw.decode("utf-8", errors="replace")[:500]
        return None, {
            "blocked": False,
            "rail": "",
            "message": "",
            "error": f"NeMo returned HTTP {status} with non-JSON: {snippet}",
        }
    if not isinstance(body, dict):
        body = {"detail": body}
    return (status, body), None


def post_nemo(messages):
    turn = last_user_turn(messages)
    if not turn:
        return {
            "blocked": False,
            "rail": "",
            "message": "",
            "error": "messages must include a user turn",
        }
    check_payload = {
        "model": nemo_model(),
        "messages": turn,
    }
    gen_payload = {
        "model": nemo_model(),
        "messages": generation_turn(messages),
        "temperature": 0.2,
        "max_tokens": 512,
    }
    checks, err = post_json("/v1/guardrail/checks", check_payload, timeout=30)
    if err:
        return err
    status, body = checks
    parsed = parse_nemo_body(status, body)
    if parsed.get("error"):
        return parsed
    if parsed.get("blocked"):
        return parsed
    completion, err = post_json("/v1/chat/completions", gen_payload, timeout=90)
    if err:
        return err
    status, body = completion
    return parse_nemo_body(status, body)


class Handler(BaseHTTPRequestHandler):
    server_version = "nemo-chat/1.0"

    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

    def _send(self, code, payload, content_type="application/json"):
        data = payload if isinstance(payload, bytes) else payload.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path in ("/healthz", "/readyz"):
            self._send(200, b"ok\n", "text/plain")
            return
        if self.path in ("/", "/index.html"):
            html = (HERE / "chat.html").read_text(encoding="utf-8")
            self._send(200, html, "text/html; charset=utf-8")
            return
        self._send(404, json.dumps({"error": "not found"}))

    def do_POST(self):
        if self.path != "/api/chat":
            self._send(404, json.dumps({"error": "not found"}))
            return
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b"{}"
        try:
            incoming = json.loads(raw.decode("utf-8") or "{}")
        except json.JSONDecodeError:
            self._send(400, json.dumps({"error": "invalid JSON"}))
            return
        messages = incoming.get("messages")
        if not isinstance(messages, list) or not messages:
            self._send(400, json.dumps({"error": "messages must be a non-empty list"}))
            return
        cleaned = []
        for item in messages:
            if not isinstance(item, dict):
                continue
            role = str(item.get("role") or "user")
            content = str(item.get("content") or "").strip()
            if content:
                cleaned.append({"role": role, "content": content})
        if not cleaned:
            self._send(400, json.dumps({"error": "messages must include content"}))
            return
        result = post_nemo(cleaned)
        self._send(200, json.dumps(result))


def serve():
    port = int(os.environ.get("PORT", "8080"))
    server = ThreadingHTTPServer(("0.0.0.0", port), Handler)
    print(f"nemo-chat listening on {port}", flush=True)
    server.serve_forever()


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "self-test":
        cases = [
            (
                200,
                {
                    "rails_status": {
                        "detect sensitive data on input": {"status": "blocked"}
                    }
                },
                True,
            ),
            (
                200,
                {
                    "choices": [
                        {"message": {"content": "package: nginx"}}
                    ]
                },
                False,
            ),
        ]
        for status, body, expect_blocked in cases:
            result = parse_nemo_body(status, body)
            if result["blocked"] is not expect_blocked:
                print(json.dumps(result))
                return 1
        print("self-test ok")
        return 0
    serve()
    return 0


if __name__ == "__main__":
    sys.exit(main())
