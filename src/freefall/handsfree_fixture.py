"""A synthetic two-button target. No capture, desktop or action dispatcher."""

from __future__ import annotations

import io
import random
import time

from PIL import Image, ImageDraw, ImageFont

from .brain.prompt import build_context, system_prompt
from .commands import GRID, NORM1000, Command, LineParser, coordinate_space
from .elements import ElementTable, parse_table
from .providers import Frame, Message, Provider

Boxes = dict[str, tuple[int, int, int, int]]


def make_fixture(*, swap: bool | None = None, rng: random.Random | None = None) -> tuple[Frame, Boxes]:
    """Blue left (False) or right (True). Supply an RNG to vary locations independently."""
    image = Image.new("RGB", (1000, 600), "#f4f6fa")
    draw = ImageDraw.Draw(image)
    font = ImageFont.load_default(size=50)
    colors = {"blue": "#1659d4", "green": "#008044"}
    if swap is None:
        rng = rng or random.Random()
        swap = rng.choice([False, True])
    boxes: Boxes = {}
    for x, color in zip((250, 750), ("green", "blue") if swap else ("blue", "green")):
        cx = x + rng.randint(-60, 60) if rng else x
        cy = rng.randint(140, 460) if rng else 300
        boxes[color] = (cx - 160, cy - 90, cx + 160, cy + 90)
        draw.rectangle(boxes[color], fill=colors[color])
        draw.text((cx, cy), color.title(), font=font, anchor="mm", fill="white")
    buf = io.BytesIO()
    image.save(buf, format="JPEG", quality=90)
    return Frame(buf.getvalue(), image.width, image.height, t=0.0), boxes


def target_at(boxes: Boxes, x: int, y: int) -> str | None:
    for color, (left, top, right, bottom) in boxes.items():
        if left <= x <= right and top <= y <= bottom:
            return color
    return None


def _guide_table(frame: Frame, boxes: Boxes) -> ElementTable:
    # Discard color names and insertion order. As with a real accessibility
    # table, the model sees only control roles and their location on screen.
    buttons = []
    for n, (x, y, right, bottom) in enumerate(sorted(boxes.values()), 1):
        buttons.append({"n": n, "role": "AXButton", "x": x, "y": y, "w": right - x + 1, "h": bottom - y + 1})
    table = parse_table(
        {"table": "fixture", "frame_seq": frame.seq, "frame": [frame.width, frame.height], "elements": buttons}
    )
    if len(table) != 2:
        raise ValueError("expected two visible buttons")
    return table


async def infer(
    provider: Provider, frame: Frame, task: str, *, space: str | None = None, elements: Boxes | None = None
) -> tuple[int, int, int, int]:
    """Dry-parse a real planner stream. Return (x, y, first text ms, first command ms).

    Keep the first valid command's timing but release the result only after checking
    the entire reply. An optional final done line is part of Freefall's dry-run prompt.
    """
    table = _guide_table(frame, elements) if elements is not None else None
    guide = table is not None
    space = coordinate_space(provider, space)
    # Describe only the coordinate system. The expected target is unavailable
    # to the planner and parser, even when the answer misses.
    axes = (
        f"Use the normalized grid: X runs from 0 to {GRID} and Y runs from 0 to {GRID}."
        if space == NORM1000
        else f"Use original image pixels: X runs from 0 to {frame.width - 1} and Y runs from 0 to {frame.height - 1}."
    )
    system = system_prompt(space, platform="macos", app_client=True, elements=guide, guide=guide)
    if guide:
        system += (
            "\nThis Guide client supports pointing only. Override the answer-first instruction above. "
            "Output exactly one line: point #N. Use a listed number, no label or other commands."
        )
        hints = ["Use the image to choose the requested button. #1 is on the left and #2 is on the right."]
    else:
        hints = [
            axes + " X increases rightward, Y downward from the top-left corner.",
            "Locate the requested button by its fill and label. Return one click X Y line at its center.",
        ]
    context = build_context(
        task=task,
        frame=frame,
        turn=1,
        max_turns=1,
        held="none",
        confirmed=[],
        feedback=[],
        hints=hints,
        guide=guide,
        elements=table.lines(space) if table else None,
        dry_run=True,
        space=space,
    )
    if guide:
        context += "\nPoint only. Reply with one point #N command."
    messages = [Message("system", system), Message("user", context)]
    parser = LineParser(width=frame.width, height=frame.height, space=space, elements=table)
    started = time.monotonic()
    first_ms = command_ms = None
    lines = []
    async for delta in provider.stream(messages, images=[frame], max_tokens=600):
        if delta and first_ms is None:
            first_ms = round((time.monotonic() - started) * 1000)
        lines.extend(parser.feed(delta))
        if lines and command_ms is None:
            command_ms = round((time.monotonic() - started) * 1000)
    if first_ms is None or provider.timing.truncated:
        raise ValueError("empty or truncated planner response")
    lines.extend(parser.flush())
    if command_ms is None:
        command_ms = round((time.monotonic() - started) * 1000)
    if not guide and len(lines) == 2 and isinstance(lines[1], Command) and lines[1].verb == "done":
        lines.pop()
    if parser.prose or len(lines) != 1 or not isinstance(lines[0], Command):
        raise ValueError("expected one fixture command")
    if guide:
        if lines[0].verb != "el_point":
            raise ValueError("expected one indexed point")
        box = lines[0].args["element"]
        return box["x"] + box["w"] // 2, box["y"] + box["h"] // 2, first_ms, command_ms
    click = lines[0]
    if click.verb != "click" or click.args["button"] != "left" or click.args["count"] != 1:
        raise ValueError("expected a single left click")
    return click.args["x"], click.args["y"], first_ms, command_ms
