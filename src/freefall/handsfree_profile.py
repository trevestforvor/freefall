"""Explicitly pinned, local-only Switchboard profile for the hands-free lab."""

from __future__ import annotations

import json
import os
import stat
from collections.abc import Sequence
from pathlib import Path
from urllib.parse import urlsplit

from .providers import Frame, Message
from .providers.openai_compatible import OpenAICompatibleProvider

MODEL = "basalt-glimmer15-lowthink"


class OlaresProvider(OpenAICompatibleProvider):
    """Leave stock providers alone. Switchboard must not retry via cloud."""

    strict_sse = True
    reply_schema: dict | None = None

    def payload(self, messages: list[Message], images: Sequence[Frame], max_tokens: int) -> dict:
        payload = super().payload(messages, images, max_tokens)
        if self.reply_schema is not None:
            # Glimmer can otherwise preface a valid action with narration.
            # Keep Guide and Practice on their original text protocol.
            payload.update(temperature=0, response_format={"type": "json_schema", "json_schema": self.reply_schema})
        return payload

    def headers(self) -> dict[str, str]:
        return {**super().headers(), "x-smart-cloud": "off"}


def _private_text(path: Path) -> str:
    # Check the open file, so a replacement between validation and read cannot
    # bypass the ownership check. Refuse final symlinks, devices and pipes.
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "r", encoding="utf-8") as stream:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError("Use an owner-only file (chmod 600).")
        data = stream.read(16385)
        if len(data) > 16384:
            raise ValueError("Profile or credential too large.")
        return data


def _private_config(path: Path) -> tuple[str, str]:
    # The developer supplies a file outside the repository. Do not discover
    # credentials based on an endpoint in the checkout or the working directory.
    try:
        cfg = json.loads(_private_text(path))
        if not isinstance(cfg, dict):
            raise ValueError("Expected an object.")
        endpoint, key_file = cfg["base_url"], cfg["key_file"]
        if not isinstance(key_file, str) or not Path(key_file).is_absolute():
            raise ValueError("Expected an absolute credential path.")
        return endpoint, _private_text(Path(key_file)).strip()
    except (OSError, KeyError, json.JSONDecodeError) as exc:
        raise ValueError("Check the local Switchboard profile and credential file.") from exc


def olares_provider() -> OlaresProvider:
    """Use one explicit profile or an explicit pair of environment variables."""
    profile = os.environ.get("FREEFALL_HANDSFREE_CONFIG")
    if profile:
        endpoint, key = _private_config(Path(profile))
    else:
        endpoint = os.environ.get("FREEFALL_OPENAI_COMPATIBLE_BASE_URL", "")
        key = os.environ.get("OPENAI_COMPATIBLE_API_KEY", "").strip()
    if not isinstance(endpoint, str) or not endpoint.isascii() or any(c.isspace() or c in "\\?#" for c in endpoint):
        raise ValueError("Invalid Switchboard endpoint.")
    url = urlsplit(endpoint)
    if (
        url.scheme != "https"
        or not url.hostname
        or url.username is not None
        or url.port == 0
        or url.path not in ("", "/", "/v1", "/v1/")
    ):
        raise ValueError("Use the Switchboard HTTPS origin or its /v1 URL.")
    if not key or not key.isascii() or not key.isprintable() or any(c.isspace() for c in key):
        raise ValueError("A scoped Switchboard credential is required.")
    return OlaresProvider(MODEL, key, f"https://{url.netloc}/v1")
