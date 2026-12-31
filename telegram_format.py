import re
from collections.abc import Iterator
from dataclasses import dataclass
from html import escape, unescape

from aiogram.types import MessageEntity

ENTITY_TYPES = {
    "b": "bold",
    "i": "italic",
    "code": "code",
    "pre": "pre",
    "tg-spoiler": "spoiler",
}
TAG = re.compile(r"<(/?)(b|i|code|pre|tg-spoiler)>")
ESCAPE = re.compile(r"&(?:amp|lt|gt|quot|apos|#[0-9]{1,7}|#x[0-9a-fA-F]{1,6});")
CODE_TAGS = {"code", "pre"}
PROTECTED_MARKUP = re.compile(
    r"(?P<html><(?P<tag>code|pre)>[\s\S]*?(?:</(?P=tag)>|\Z))"
    r"|^[ \t]{0,3}(?P<fence>`{3,}|~{3,})[^\n]*\n"
    r"(?P<block>[\s\S]*?)(?:^[ \t]{0,3}(?P=fence)[ \t]*$|\Z)"
    r"|(?<![\\`])(?P<ticks>`+)(?!`)(?P<inline>[^\n]+?)(?<!`)(?P=ticks)(?!`)",
    re.MULTILINE,
)
MARKDOWN_BOLD = re.compile(
    r"(?<![\\*])\*\*(?![\s*])(?P<stars>[^\n]+?)(?<![\s*])\*\*(?!\*)"
    r"|(?<![\\\w_])__(?![\s_])(?P<underscores>[^\n]+?)(?<![\s_])__(?![\w_])"
)
MARKDOWN_HEADING = re.compile(r"^[ \t]{0,3}#{1,6}[ \t]+(\S[^\n]*?)[ \t]*$", re.MULTILINE)


@dataclass(frozen=True)
class TextLink:
    label: str
    url: str


def normalize_model_markup(markup: str) -> str:
    """Accept common Markdown from models that also emit Telegram HTML."""
    markup = markup.replace("\r\n", "\n")
    marker = "\x00"
    while marker in markup:
        marker += "\x00"
    protected: list[str] = []

    def protect(match: re.Match[str]) -> str:
        if match["html"] is not None:
            fragment = match["html"]
        elif match["block"] is not None:
            fragment = f"<pre>{escape(match['block'], quote=False)}</pre>"
        else:
            fragment = f"<code>{escape(match['inline'], quote=False)}</code>"
        protected.append(fragment)
        return f"{marker}{len(protected) - 1}{marker}"

    markup = PROTECTED_MARKUP.sub(protect, markup)
    markup = MARKDOWN_BOLD.sub(
        lambda match: f"<b>{match['stars'] or match['underscores']}</b>", markup,
    )
    markup = MARKDOWN_HEADING.sub(r"<b>\1</b>", markup)
    return re.sub(
        re.escape(marker) + r"([0-9]+)" + re.escape(marker),
        lambda match: protected[int(match[1])], markup,
    )


def utf16_length(text: str) -> int:
    return len(text.encode("utf-16-le")) // 2


def telegram_chunks(text: str) -> Iterator[str]:
    """Split text within Telegram's limit, preferring a nearby line break."""
    limit = 4000
    start = size = 0
    last_break = -1
    for index, char in enumerate(text):
        width = 2 if ord(char) > 0xFFFF else 1
        if size + width > limit:
            end = last_break + 1 if last_break >= start + limit // 3 else index
            yield text[start:end]
            start = end
            size = utf16_length(text[start:index])
            last_break = -1
        size += width
        if char == "\n":
            last_break = index
    if start < len(text):
        yield text[start:]


def links_as_text(text: str, entities: list[MessageEntity]) -> str:
    """Keep source URLs available if a message must be sent without entities."""
    encoded = text.encode("utf-16-le")
    for entity in reversed(entities):
        if entity.type == "text_link" and entity.url:
            start = entity.offset * 2
            end = start + entity.length * 2
            encoded = encoded[:start] + entity.url.encode("utf-16-le") + encoded[end:]
    return encoded.decode("utf-16-le")


def formatted_chunks(markup: str, *parts: str | TextLink) -> Iterator[tuple[str, list[MessageEntity]]]:
    """Render allowed markup and explicit links over UTF-16 text offsets."""
    pieces: list[str] = []
    spans: list[tuple[int, int, str, str | None]] = []
    position = 0

    def append(plain: str) -> None:
        nonlocal position
        pieces.append(plain)
        position += utf16_length(plain)

    def append_markup(fragment: str) -> None:
        def append_text(text: str) -> None:
            append(ESCAPE.sub(lambda match: unescape(match.group()), text))

        active: list[tuple[str, int]] = []
        previous = 0
        for match in TAG.finditer(fragment):
            append_text(fragment[previous:match.start()])
            previous = match.end()
            closing, tag = match.groups()
            if closing and active and active[-1][0] == tag:
                _, start = active.pop()
                if start < position:
                    spans.append((start, position, ENTITY_TYPES[tag], None))
                    if tag in CODE_TAGS:
                        # Telegram requires code and pre to be separate from styles.
                        for index, (style, style_start) in enumerate(active):
                            if style_start < start:
                                spans.append((style_start, start, ENTITY_TYPES[style], None))
                            active[index] = (style, position)
            elif not closing and (not active or active[-1][0] not in CODE_TAGS):
                active.append((tag, position))
            else:
                append_text(match.group())
        append_text(fragment[previous:])

    append_markup(markup)
    for part in parts:
        if isinstance(part, TextLink):
            start = position
            append(part.label)
            if start < position:
                spans.append((start, position, "text_link", part.url))
        else:
            append_markup(part)

    # Keep the text of unclosed spans without relying on HTML parsing by Telegram.
    spans.sort(key=lambda span: (span[0], -span[1]))
    unique_spans: list[tuple[int, int, str, str | None]] = []
    last_end: dict[str, int] = {}
    for start, stop, kind, url in spans:
        if stop > last_end.get(kind, 0):
            unique_spans.append((start, stop, kind, url))
            last_end[kind] = stop
    offset = 0
    for chunk in telegram_chunks("".join(pieces)):
        end = offset + utf16_length(chunk)
        if chunk.strip():
            entities = [
                MessageEntity(
                    type=kind,
                    offset=max(start, offset) - offset,
                    length=min(stop, end) - max(start, offset),
                    url=url,
                )
                for start, stop, kind, url in unique_spans
                if start < end and stop > offset
            ]
            yield chunk, entities
        offset = end
