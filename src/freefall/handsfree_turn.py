"""One isolated, read-only visual task per child process. No input injection."""

from __future__ import annotations

import asyncio
import json
import sys

from .handsfree_fixture import infer, make_fixture, target_at
from .handsfree_profile import olares_provider
from .providers import ProviderError, _http


async def run(target: str, swap: bool) -> dict:
    if target not in ("green", "blue"):
        return {"error": "target"}
    try:
        provider = olares_provider()
    except ValueError:
        return {"error": "config"}
    frame, boxes = make_fixture(swap=swap)
    try:
        async with asyncio.timeout(20):
            x, y, first, command = await infer(provider, frame, f"Point to the {target} button.", elements=boxes)
        if target_at(boxes, x, y) != target:
            return {"error": "miss"}
        return {"color": target, "x": x, "y": y, "first_ms": first, "command_ms": command}
    except TimeoutError:
        return {"error": "timeout"}
    except ValueError:
        return {"error": "invalid"}
    except ProviderError as exc:
        return {"error": "auth" if exc.status in (401, 403) else "provider"}
    except Exception:
        return {"error": "offline"}
    finally:
        await _http.aclose_all()


if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[2] not in ("left", "right"):
        raise SystemExit(2)
    print(json.dumps(asyncio.run(run(sys.argv[1], sys.argv[2] == "right"))))
