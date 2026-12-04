#!/usr/bin/env python3
"""Turns tmux screen captures into an animated SVG: docs/demo.svg at the top of the README.

Usage: ansi_svg.py screens.tsv [--type COMMAND] [--title TITLE] [--icons FONT.ttf] > demo.svg

Each line of screens.tsv is a screen: a name, a capture (tmux capture-pane -e -p) relative to
the tsv, the seconds it stays on screen, the keys that lead to it (one chip per space-separated
key), a caption, and the cursor as "column row shape" (empty when hidden). The SVG cuts from
screen to screen in a loop, after typing COMMAND at a prompt if given. Without animation (reduced
motion, static renderers) it shows the first screen.

Text keeps the terminal grid: every run sits at its column and is stretched to its width, so
any monospace font lines up. Box drawing and block elements become shapes, so they join without
the gaps fonts leave between cells. Icons (the Nerd Font private use area) and symbols are copied
as outlines from --icons, a TrueType Nerd Font, so the SVG looks the same without that font.
"""

import argparse
import html
import re
import struct
import sys
import unicodedata
from bisect import bisect_right
from collections import Counter, namedtuple
from pathlib import Path

INTRO_CAPTION = "a multi-repo workspace IDE, built on Neovim"
MONO = "'JetBrains Mono',ui-monospace,'SF Mono',SFMono-Regular,Menlo,Consolas,'Liberation Mono','DejaVu Sans Mono',monospace"
SANS = "-apple-system,BlinkMacSystemFont,'Segoe UI',Helvetica,Arial,sans-serif"

FS, CW, CH = 14, 8.4, 17  # font size, cell width and height
BASELINE = 12.6  # text baseline within a cell
ICON_MAX_W = 2 * CW - 1.5  # the widest an icon is drawn
PAD = 14  # around the terminal, inside the window
MARGIN = 24  # around the window, room for its shadow
TITLE_H, CAPTION_H = 34, 48  # window title bar and caption bar

# The workspace dark theme (lua/workspace/theme/palette.lua) and the logo's gradient.
BG, FG = "#1f1f1f", "#d4d4d4"
CHROME, EDGE, MUTED = "#181818", "#2b2b2b", "#858585"
KEY_BG, KEY_EDGE = "#2d2d2d", "#3c3c3c"
PROMPT = "#89d185"
GRADIENT = ("#0a8f5c", "#1450c8")
LIGHTS = ("#ff5f57", "#febc2e", "#28c840")

INTRO_S, TYPE_FROM, TYPE_STEP = 2.4, 0.5, 0.07  # intro length, typing start, seconds per key

ANSI16 = (
    "#1f1f1f", "#f14c4c", "#89d185", "#dcdcaa", "#569cd6", "#c586c0", "#4ec9b0", "#d4d4d4",
    "#5a5a5a", "#f14c4c", "#89d185", "#dcdcaa", "#3794ff", "#c586c0", "#4ec9b0", "#ffffff",
)

SGR = re.compile(r"\x1b\[([0-9;:]*)m")
# Everything else a capture can hold: hyperlinks (OSC 8), other CSI, stray controls.
NOISE = re.compile(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-9;:?]*[A-Za-ln-z]|\x1b.?|[\x00-\x08\x0b-\x1f\x7f]")
Style = namedtuple("Style", "fg bg sp bold dim italic underline reverse strike")
PLAIN = Style(None, None, None, False, False, False, None, False, False)
Screen = namedtuple("Screen", "name rows seconds keys caption cursor")
SGR_FLAGS = {
    1: ("bold", True), 2: ("dim", True), 3: ("italic", True), 4: ("underline", "line"), 7: ("reverse", True),
    9: ("strike", True), 21: ("underline", "double"), 23: ("italic", False), 24: ("underline", None),
    27: ("reverse", False), 29: ("strike", False),
}
UNDERLINES = {0: None, 1: "line", 2: "double", 3: "curl", 4: "dotted", 5: "dashed"}
COLOR_FIELD = {38: "fg", 48: "bg", 58: "sp"}


def xterm(n):
    if n < 16:
        return ANSI16[n]
    if n < 232:
        n -= 16
        level = (0, 95, 135, 175, 215, 255)
        return "#%02x%02x%02x" % (level[n // 36], level[n // 6 % 6], level[n % 6])
    v = 8 + 10 * (n - 232)
    return "#%02x%02x%02x" % (v, v, v)


def rgb(r, g, b):
    return "#%02x%02x%02x" % (r, g, b)


def apply_sgr(style, params):
    items = params.split(";") if params else ["0"]
    i = 0
    while i < len(items):
        item = items[i]
        if ":" in item:  # 4:3 (undercurl), 38:2::r:g:b
            sub = [int(p) if p else 0 for p in item.split(":")]
            if sub[0] == 4:
                style = style._replace(underline=UNDERLINES.get(sub[1], "line"))
            elif sub[0] in COLOR_FIELD and len(sub) > 1:
                color = xterm(sub[2]) if sub[1] == 5 and len(sub) > 2 else rgb(*sub[-3:]) if sub[1] == 2 and len(sub) >= 5 else None
                style = style._replace(**{COLOR_FIELD[sub[0]]: color})
            i += 1
            continue
        c = int(item) if item else 0
        if c == 0:
            style = PLAIN
        elif c in SGR_FLAGS:
            style = style._replace(**{SGR_FLAGS[c][0]: SGR_FLAGS[c][1]})
        elif c == 22:
            style = style._replace(bold=False, dim=False)
        elif 30 <= c <= 37 or 90 <= c <= 97:
            style = style._replace(fg=xterm(c - 30 if c < 90 else c - 82))
        elif 40 <= c <= 47 or 100 <= c <= 107:
            style = style._replace(bg=xterm(c - 40 if c < 100 else c - 92))
        elif c in (39, 49, 59):
            style = style._replace(**{COLOR_FIELD[c - 1]: None})
        elif c in COLOR_FIELD:
            kind = items[i + 1] if i + 1 < len(items) else ""
            if kind == "5" and i + 2 < len(items):
                style = style._replace(**{COLOR_FIELD[c]: xterm(int(items[i + 2]))})
                i += 2
            elif kind == "2" and i + 4 < len(items):
                style = style._replace(**{COLOR_FIELD[c]: rgb(*map(int, items[i + 2 : i + 5]))})
                i += 4
            else:
                i = len(items)
        i += 1
    return style


def read_screen(path):
    """Returns the rows of a capture, each a list of (char, style); a wide char is followed by ("", style)."""
    lines = Path(path).read_text(encoding="utf-8").split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    rows, style = [], PLAIN  # tmux carries the style over from the line before
    for line in lines:
        row, parts = [], SGR.split(line)
        for n, part in enumerate(parts):
            if n % 2:
                style = apply_sgr(style, part)
                continue
            for ch in NOISE.sub("", part):
                if unicodedata.combining(ch) or ch in "\ufe0e\ufe0f":
                    continue
                row.append((ch, style))
                if unicodedata.east_asian_width(ch) in "WF":
                    row.append(("", style))
        rows.append(row)
    return rows


def mix(a, b, t):
    pa, pb = (int(a[i : i + 2], 16) for i in (1, 3, 5)), (int(b[i : i + 2], 16) for i in (1, 3, 5))
    return "#%02x%02x%02x" % tuple(round(x + (y - x) * t) for x, y in zip(pa, pb))


def colors(style, bg_default):
    fg, bg = style.fg or FG, style.bg
    if style.reverse:
        fg, bg = bg or bg_default, fg
    if style.dim:
        fg = mix(fg, bg or bg_default, 0.45)
    return fg, bg


def num(v):
    s = "%.2f" % v
    return s.rstrip("0").rstrip(".") if "." in s else s


class Classes:
    """Hands out short CSS class names for repeated styles."""

    def __init__(self, prefix):
        self.prefix, self.names = prefix, {}

    def __call__(self, key):
        return self.names.setdefault(key, "%s%d" % (self.prefix, len(self.names)))


# ── Icon outlines ─────────────────────────────────────────────────────────────────


class IconFont:
    """Reads glyph outlines from a TrueType font, enough to draw icons as SVG paths."""

    def __init__(self, path):
        d = self.d = Path(path).read_bytes()
        base = struct.unpack(">I", d[12:16])[0] if d[:4] == b"ttcf" else 0
        tables = {}
        for i in range(struct.unpack(">H", d[base + 4 : base + 6])[0]):
            rec = base + 12 + 16 * i
            tables[d[rec : rec + 4].decode("latin-1")] = struct.unpack(">I", d[rec + 8 : rec + 12])[0]
        if "glyf" not in tables:
            raise ValueError("%s has no TrueType outlines" % path)
        self.glyf = tables["glyf"]
        head = tables["head"]
        self.upem = self.u16(head + 18)
        long_loca = self.i16(head + 50)
        count = self.u16(tables["maxp"] + 4) + 1
        loca = tables["loca"]
        self.loca = ([self.u32(loca + 4 * i) for i in range(count)] if long_loca
                     else [2 * self.u16(loca + 2 * i) for i in range(count)])
        self.cmap = self.read_cmap(tables["cmap"])
        self.paths = {}

    def u16(self, o):
        return struct.unpack(">H", self.d[o : o + 2])[0]

    def i16(self, o):
        return struct.unpack(">h", self.d[o : o + 2])[0]

    def u32(self, o):
        return struct.unpack(">I", self.d[o : o + 4])[0]

    def read_cmap(self, cmap):
        subtables = {}
        for i in range(self.u16(cmap + 2)):
            rec = cmap + 4 + 8 * i
            subtables[(self.u16(rec), self.u16(rec + 2))] = cmap + self.u32(rec + 4)
        for key in ((3, 10), (0, 6), (0, 4)):
            if key in subtables and self.u16(subtables[key]) == 12:
                o = subtables[key]
                groups = [struct.unpack(">III", self.d[o + 16 + 12 * i : o + 28 + 12 * i]) for i in range(self.u32(o + 12))]
                return groups
        for key in ((3, 1), (0, 3)):
            if key in subtables and self.u16(subtables[key]) == 4:
                return self.read_format4(subtables[key])
        raise ValueError("no Unicode cmap")

    def read_format4(self, o):
        segs = self.u16(o + 6) // 2
        ends, starts = o + 14, o + 16 + 2 * segs
        deltas, ranges = starts + 2 * segs, starts + 4 * segs
        groups = []
        for s in range(segs):
            start, end = self.u16(starts + 2 * s), self.u16(ends + 2 * s)
            delta, rng = self.i16(deltas + 2 * s), self.u16(ranges + 2 * s)
            for cp in range(start, min(end, 0xFFFE) + 1):
                if rng:
                    gid = self.u16(ranges + 2 * s + rng + 2 * (cp - start))
                    gid = (gid + delta) & 0xFFFF if gid else 0
                else:
                    gid = (cp + delta) & 0xFFFF
                if gid:
                    groups.append((cp, cp, gid))
        return groups

    def gid(self, cp):
        i = bisect_right(self.cmap, (cp, 0x10FFFF, 0xFFFFFFFF)) - 1
        if i >= 0:
            start, end, first = self.cmap[i]
            if start <= cp <= end:
                return first + cp - start
        return 0

    def contours(self, gid, depth=0):
        o, end = self.glyf + self.loca[gid], self.glyf + self.loca[gid + 1]
        if end <= o or depth > 4:
            return []
        n = self.i16(o)
        if n < 0:
            return self.composite(o + 10, depth)
        ends = [self.u16(o + 10 + 2 * i) for i in range(n)]
        p = o + 10 + 2 * n
        p += 2 + self.u16(p)
        total = ends[-1] + 1 if ends else 0
        flags = []
        while len(flags) < total:
            f = self.d[p]
            p += 1
            flags.append(f)
            if f & 8:
                flags += [f] * self.d[p]
                p += 1
        coords = []
        for short, same in ((2, 16), (4, 32)):
            v, vals = 0, []
            for f in flags[:total]:
                if f & short:
                    dv = self.d[p]
                    p += 1
                    v += dv if f & same else -dv
                elif not f & same:
                    v += self.i16(p)
                    p += 2
                vals.append(v)
            coords.append(vals)
        pts = [(x, y, bool(f & 1)) for x, y, f in zip(coords[0], coords[1], flags)]
        out, start = [], 0
        for e in ends:
            out.append(pts[start : e + 1])
            start = e + 1
        return out

    def composite(self, p, depth):
        out = []
        while True:
            flags, gid = self.u16(p), self.u16(p + 2)
            p += 4
            if flags & 1:
                dx, dy = self.i16(p), self.i16(p + 2)
                p += 4
            else:
                dx, dy = struct.unpack(">bb", self.d[p : p + 2])
                p += 2
            a, b, c, d = 1.0, 0.0, 0.0, 1.0
            f2 = lambda o: self.i16(o) / 16384
            if flags & 8:
                a = d = f2(p)
                p += 2
            elif flags & 0x40:
                a, d = f2(p), f2(p + 2)
                p += 4
            elif flags & 0x80:
                a, b, c, d = f2(p), f2(p + 2), f2(p + 4), f2(p + 6)
                p += 8
            if not flags & 2:
                dx = dy = 0  # point matching is not supported
            for contour in self.contours(gid, depth + 1):
                out.append([(a * x + c * y + dx, b * x + d * y + dy, on) for x, y, on in contour])
            if not flags & 0x20:
                return out

    def path(self, ch):
        """The outline of ch as path data in pixels, from the cell's left edge on the baseline; None if missing."""
        if ch in self.paths:
            return self.paths[ch]
        gid = self.gid(ord(ch))
        d = None
        contours = [c for c in self.contours(gid) if len(c) > 1] if gid else []
        if contours:
            s = FS / self.upem
            contours = [[(x * s, -y * s, on) for x, y, on in c] for c in contours]
            xs = [p[0] for c in contours for p in c]
            ys = [p[1] for c in contours for p in c]
            # A wide icon keeps to its cell and the space after it, as terminals draw it.
            k = min(1, ICON_MAX_W / max(1e-6, max(xs) - min(xs)))
            x0, cy = min(xs), (min(ys) + max(ys)) / 2
            contours = [[(x0 + (x - x0) * k, cy + (y - cy) * k, on) for x, y, on in c] for c in contours]
            d = "".join(contour_path(c) for c in contours)
        self.paths[ch] = d
        return d


def contour_path(pts):
    def mid(a, b):
        return ((a[0] + b[0]) / 2, (a[1] + b[1]) / 2, True)

    start = next((i for i, p in enumerate(pts) if p[2]), None)
    if start is None:
        pts = [mid(pts[0], pts[1])] + pts[1:] + pts[:1]
    else:
        pts = pts[start:] + pts[:start]
    first = pts[0]
    d, ctrl = ["M%s,%s" % (num1(first[0]), num1(first[1]))], None
    for p in pts[1:] + [first]:
        if p[2]:
            d.append("Q%s,%s %s,%s" % (num1(ctrl[0]), num1(ctrl[1]), num1(p[0]), num1(p[1])) if ctrl
                     else "L%s,%s" % (num1(p[0]), num1(p[1])))
            ctrl = None
        else:
            if ctrl:
                m = mid(ctrl, p)
                d.append("Q%s,%s %s,%s" % (num1(ctrl[0]), num1(ctrl[1]), num1(m[0]), num1(m[1])))
            ctrl = p
    return "".join(d) + "Z"


def num1(v):
    s = "%.1f" % v
    s = s.rstrip("0").rstrip(".")
    return "0" if s == "-0" else s


ICONS = None  # an IconFont, set by --icons
ICON_IDS = Classes("i")


def is_icon(ch):
    cp = ord(ch)
    return (0xE000 <= cp <= 0xF8FF or cp >= 0xF0000 or 0x2190 <= cp <= 0x21FF or 0x2300 <= cp <= 0x23FF
            or 0x25A0 <= cp <= 0x27BF or 0x2B00 <= cp <= 0x2BFF)


def icon_path(ch):
    return ICONS.path(ch) if ICONS and ch.strip() and is_icon(ch) else None


# ── Shapes ────────────────────────────────────────────────────────────────────────

# Box drawing: the weight of each arm, left right up down (1 light, 2 heavy).
BOX = {}
for chars, arms in (
    ("─━", (1, 1, 0, 0)), ("│┃", (0, 0, 1, 1)), ("┌┏", (0, 1, 0, 1)), ("┐┓", (1, 0, 0, 1)), ("└┗", (0, 1, 1, 0)),
    ("┘┛", (1, 0, 1, 0)), ("├┣", (0, 1, 1, 1)), ("┤┫", (1, 0, 1, 1)), ("┬┳", (1, 1, 0, 1)), ("┴┻", (1, 1, 1, 0)),
    ("┼╋", (1, 1, 1, 1)), ("╴", (1, 0, 0, 0)), ("╶", (0, 1, 0, 0)), ("╵", (0, 0, 1, 0)), ("╷", (0, 0, 0, 1)),
):
    BOX[chars[0]] = arms
    if len(chars) > 1:
        BOX[chars[1]] = tuple(2 * a for a in arms)
BOX["╂"], BOX["┿"] = (1, 1, 2, 2), (2, 2, 1, 1)
CORNERS = {
    "╭": "M{cx},{b}V{lo}A{r},{r} 0 0 1 {rx},{cy}H{R}",
    "╮": "M{L},{cy}H{lx}A{r},{r} 0 0 1 {cx},{lo}V{b}",
    "╰": "M{cx},{t}V{hi}A{r},{r} 0 0 0 {rx},{cy}H{R}",
    "╯": "M{L},{cy}H{lx}A{r},{r} 0 0 0 {cx},{hi}V{t}",
}
# Block elements as (left, top, right, bottom) fractions of the cell, and an opacity.
BLOCKS = {"█": (0, 0, 1, 1, 1), "▀": (0, 0, 1, 0.5, 1), "▐": (0.5, 0, 1, 1, 1), "▔": (0, 0, 1, 0.125, 1),
          "▕": (0.875, 0, 1, 1, 1), "░": (0, 0, 1, 1, 0.25), "▒": (0, 0, 1, 1, 0.5), "▓": (0, 0, 1, 1, 0.75)}
for n, ch in enumerate("▏▎▍▌▋▊▉", 1):
    BLOCKS[ch] = (0, 0, n / 8, 1, 1)
for n, ch in enumerate("▁▂▃▄▅▆▇", 1):
    BLOCKS[ch] = (0, 1 - n / 8, 1, 1, 1)


def cell_shapes(ch, x, y, fill):
    """Returns the rects for a line or block glyph as (x, y, w, h, fill, opacity)."""
    if ch in BOX:
        left, right, up, down = BOX[ch]
        out, cx, cy = [], x + CW / 2, y + CH / 2
        w = max(left, right)
        if w:
            x0 = x if left else cx - w / 2
            x1 = x + CW if right else cx + w / 2
            out.append((x0, cy - w / 2, x1 - x0, w, fill, 1))
        w = max(up, down)
        if w:
            y0 = y if up else cy - w / 2
            y1 = y + CH if down else cy + w / 2
            out.append((cx - w / 2, y0, w, y1 - y0, fill, 1))
        return out
    if ch in BLOCKS:
        l, t, r, b, o = BLOCKS[ch]
        return [(x + l * CW, y + t * CH, (r - l) * CW, (b - t) * CH, fill, o)]
    return []


def is_shape(ch):
    return ch in BOX or ch in BLOCKS or ch in CORNERS


def merge(rects):
    """Joins rects that touch side by side, then ones that touch top to bottom."""
    out = []
    for r in sorted(rects, key=lambda r: (r[4], r[5], r[1], r[3], r[0])):
        p = out[-1] if out else None
        if p and p[4:] == r[4:] and p[1] == r[1] and p[3] == r[3] and abs(p[0] + p[2] - r[0]) < 0.01:
            out[-1] = (p[0], p[1], r[0] + r[2] - p[0], p[3]) + p[4:]
        else:
            out.append(r)
    joined = []
    for r in sorted(out, key=lambda r: (r[4], r[5], r[0], r[2], r[1])):
        p = joined[-1] if joined else None
        if p and p[4:] == r[4:] and abs(p[0] - r[0]) < 0.01 and abs(p[2] - r[2]) < 0.01 and abs(p[1] + p[3] - r[1]) < 0.01:
            joined[-1] = (p[0], p[1], p[2], r[1] + r[3] - p[1]) + p[4:]
        else:
            joined.append(r)
    return joined


# ── Screens ───────────────────────────────────────────────────────────────────────


def screen_bg(rows):
    """The background most cells have: drawn once under the screen instead of per cell."""
    count = Counter(style.bg if not style.reverse else (style.fg or FG) for row in rows for _, style in row)
    return (count.most_common(1)[0][0] if count else None) or BG


def text_runs(row, bg):
    """Splits a row into runs of one text style as (column, cells, text, style key)."""
    runs, cur = [], None
    for col, (ch, style) in enumerate(row):
        if ch == "":  # the second cell of a wide char
            if cur:
                cur[1][-1] += 1
            continue
        fg, _ = colors(style, bg)
        key = (fg, style.bold, style.italic, style.strike)
        if ch == " " and cur:
            cur[0].append(col)
            cur[1].append(col + 1)
            cur[2] += " "
            continue
        if ch == " " or is_shape(ch) or icon_path(ch):
            cur = None
            continue
        if not cur or cur[3] != key:
            cur = [[], [], "", key]
            runs.append(cur)
        cur[0].append(col)
        cur[1].append(col + 1)
        cur[2] += ch
    chunks = []
    for starts, ends, text, key in runs:
        # Long gaps split a run, so a font slightly off the grid cannot drift far.
        for m in re.finditer(r"\S+(?: \S+)*", text):
            first, last = starts[m.start()], ends[m.end() - 1]
            chunks.append((first, last - first, m.group(), key))
    return chunks


def underline(kind, x, y, w, color):
    base = y + CH - 2
    if kind == "curl":
        n = max(1, round(w / 4))
        step = w / n
        d = "M%s,%s" % (num(x), num(base)) + "".join(
            "q%s,%s %s,0" % (num(step / 2), "-2.5" if i % 2 else "2.5", num(step)) for i in range(n))
        return '<path d="%s" fill="none" stroke="%s" stroke-width="1"/>' % (d, color)
    dash = {"dotted": ' stroke-dasharray="1.5 1.5"', "dashed": ' stroke-dasharray="4 2"'}.get(kind, "")
    lines = [base] if kind != "double" else [base - 1.5, base + 0.5]
    return "".join('<path d="M%s,%sh%s" stroke="%s" stroke-width="1"%s/>' % (num(x), num(ly + 0.5), num(w), color, dash)
                   for ly in lines)


def render_screen(rows, cursor, tclass, fclass, sclass):
    bg = screen_bg(rows)
    # Backgrounds and line/block glyphs are separate layers: merged together and
    # sorted by colour, a cell background could cover a glyph drawn on it.
    rects, shapes_fg, corners, texts, icons, lines = [], [], [], [], [], []
    for r, row in enumerate(rows):
        y = r * CH
        ul_run = None
        for c, (ch, style) in enumerate(row):
            x = c * CW
            fg, cell_bg = colors(style, bg)
            if cell_bg and cell_bg != bg:
                rects.append((x, y, CW, CH, cell_bg, 1))
            shapes = cell_shapes(ch, x, y, fg)
            if shapes:
                shapes_fg += shapes
            elif ch in CORNERS:
                cx, cy, rad = x + CW / 2, y + CH / 2, CW / 2
                d = CORNERS[ch].format(cx=num(cx), cy=num(cy), r=num(rad), t=num(y), b=num(y + CH), L=num(x),
                                       R=num(x + CW), lo=num(cy + rad), hi=num(cy - rad), lx=num(cx - rad),
                                       rx=num(cx + rad))
                corners.append((sclass(fg), d))
            elif icon_path(ch):
                icons.append((ICON_IDS(ch), x, y + BASELINE, tclass((fg, False, False, False))))
            # Underlines, joined across cells of one kind and color.
            ul = (style.underline, style.sp or fg) if style.underline and ch != "" else None
            if ul and ul_run and ul_run[0] == ul and ul_run[2] == c:
                ul_run[2] = c + 1
            else:
                if ul_run:
                    lines.append(underline(ul_run[0][0], ul_run[1] * CW, y, (ul_run[2] - ul_run[1]) * CW, ul_run[0][1]))
                ul_run = [ul, c, c + 1] if ul else None
        if ul_run:
            lines.append(underline(ul_run[0][0], ul_run[1] * CW, y, (ul_run[2] - ul_run[1]) * CW, ul_run[0][1]))
        for col, cells, text, key in text_runs(row, bg):
            fit = ' textLength="%s"' % num(cells * CW) if cells > 1 else ""
            texts.append('<text class="%s" x="%s" y="%s"%s>%s</text>'
                         % (tclass(key), num(col * CW), num(y + BASELINE), fit, html.escape(text, quote=False)))

    width = max(len(row) for row in rows) * CW
    out = ['<rect class="%s" x="%s" y="%s" width="%s" height="%s"/>'
           % (fclass(bg), -PAD, -PAD, num(width + 2 * PAD), num(len(rows) * CH + 2 * PAD))]
    for x, y, w, h, fill, opacity in merge(rects) + merge(shapes_fg):
        extra = ' opacity="%s"' % num(opacity) if opacity < 1 else ""
        out.append('<rect class="%s" x="%s" y="%s" width="%s" height="%s"%s/>' % (fclass(fill), num(x), num(y), num(w), num(h), extra))
    out += ['<path class="%s" d="%s"/>' % c for c in corners]
    out += texts
    out += ['<use href="#%s" x="%s" y="%s" class="%s"/>' % (i, num(x), num(y), cls) for i, x, y, cls in icons]
    out += lines
    if cursor:
        out += render_cursor(rows, cursor, bg, tclass, fclass)
    return out


def render_cursor(rows, cursor, bg, tclass, fclass):
    col, row, shape = cursor
    if row >= len(rows):
        return []
    cells = rows[row]
    ch, style = cells[col] if col < len(cells) else (" ", PLAIN)
    fg, cell_bg = colors(style, bg)
    x, y = col * CW, row * CH
    if shape == "bar":
        return ['<rect class="%s" x="%s" y="%s" width="2" height="%s"/>' % (fclass(fg), num(x), num(y + 1), CH - 2)]
    if shape == "underline":
        return ['<rect class="%s" x="%s" y="%s" width="%s" height="2"/>' % (fclass(fg), num(x), num(y + CH - 2), num(CW))]
    out = ['<rect class="%s" x="%s" y="%s" width="%s" height="%s"/>' % (fclass(fg), num(x), num(y), num(CW), CH)]
    under = cell_bg or bg
    if icon_path(ch):
        out.append('<use href="#%s" x="%s" y="%s" class="%s"/>'
                   % (ICON_IDS(ch), num(x), num(y + BASELINE), tclass((under, False, False, False))))
    elif ch.strip() and not is_shape(ch):
        out.append('<text class="%s" x="%s" y="%s">%s</text>'
                   % (tclass((under, style.bold, style.italic, False)), num(x), num(y + BASELINE), html.escape(ch, quote=False)))
    return out


# ── The window ────────────────────────────────────────────────────────────────────


def pct(t, total):
    return "%.3f%%" % (100 * t / total)


def logo(x, y, size):
    """The workspace.nvim mark: the region layout in white on the logo's gradient."""
    u = size / 512
    holes = ((165, 165, 347, 197), (165, 228, 205, 347), (235, 228, 347, 347))
    d = "M%s,%sh%sv%sh-%sZ" % (num(x + 128 * u), num(y + 128 * u), num(256 * u), num(256 * u), num(256 * u))
    d += "".join("M%s,%sv%sh%sv-%sZ" % (num(x + l * u), num(y + t * u), num((b - t) * u), num((r - l) * u), num((b - t) * u))
                 for l, t, r, b in holes)
    return ('<rect x="%s" y="%s" width="%s" height="%s" rx="%s" fill="url(#lg)"/><path d="%s" fill="#fff" fill-rule="evenodd"/>'
            % (num(x), num(y), size, size, num(size * 0.22), d))


def window(width, height, cap_y, name):
    mid = TITLE_H / 2
    label_w = len(name) * 7.2
    return [
        '<rect width="%s" height="%s" rx="10" fill="%s" stroke="%s" filter="url(#sh)"/>' % (num(width), num(height), BG, EDGE),
        '<path d="M0.5,%s V10.5 A10,10 0 0 1 10.5,0.5 H%s A10,10 0 0 1 %s,10.5 V%s Z" fill="%s"/>'
        % (TITLE_H, num(width - 10.5), num(width - 0.5), TITLE_H, CHROME),
        '<path d="M0.5,%s V%s A10,10 0 0 0 10.5,%s H%s A10,10 0 0 0 %s,%s V%s Z" fill="%s"/>'
        % (num(cap_y), num(height - 10.5), num(height - 0.5), num(width - 10.5), num(width - 0.5), num(height - 10.5),
           num(cap_y), CHROME),
        '<path d="M0,%sH%sM0,%sH%s" stroke="%s"/>' % (TITLE_H, num(width), num(cap_y), num(width), EDGE),
        *('<circle cx="%s" cy="%s" r="6" fill="%s"/>' % (20 + 20 * i, mid, c) for i, c in enumerate(LIGHTS)),
        logo(width / 2 - label_w / 2 - 12, mid - 8, 16),
        '<text class="ti" x="%s" y="%s" text-anchor="middle">%s</text>'
        % (num(width / 2 + 12), num(mid + 4.5), html.escape(name, quote=False)),
    ]


def defs(progress):
    out = ['<defs>',
           '<linearGradient id="lg" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="%s"/>'
           '<stop offset="1" stop-color="%s"/></linearGradient>' % GRADIENT,
           '<filter id="sh" x="-5%" y="-5%" width="110%" height="115%">'
           '<feDropShadow dx="0" dy="8" stdDeviation="10" flood-color="#000" flood-opacity=".35"/></filter>']
    if progress:
        x0, x1 = progress
        out.append('<linearGradient id="pg" gradientUnits="userSpaceOnUse" x1="%s" y1="0" x2="%s" y2="0">'
                   '<stop offset="0" stop-color="%s"/><stop offset="1" stop-color="%s"/></linearGradient>'
                   % (num(x0), num(x1), *GRADIENT))
    out += ['<path id="%s" d="%s"/>' % (name, ICONS.path(ch)) for ch, name in ICON_IDS.names.items()]
    out.append('</defs>')
    return out


def build(screens, command, title, name):
    cols = max(len(row) for s in screens for row in s.rows)
    lines = max(len(s.rows) for s in screens)
    width = cols * CW + 2 * PAD
    term_y = TITLE_H + PAD
    cap_y = term_y + lines * CH + PAD
    height = cap_y + CAPTION_H
    intro = INTRO_S if command else 0
    total = intro + sum(s.seconds for s in screens)
    looping = command or len(screens) > 1

    tclass, fclass, sclass = Classes("t"), Classes("f"), Classes("s")
    css, body = [], window(width, height, cap_y, name)

    starts, t = [], intro
    for s in screens:
        starts.append(t)
        t += s.seconds

    # Progress: a segment per screen that fills while it is on screen.
    progress = None
    if len(screens) > 1:
        gap = 5
        seg_w = max(10, min(26, (width * 0.4 - gap * len(screens)) / len(screens)))
        seg_x = width - PAD - len(screens) * (seg_w + gap) + gap
        seg_y = cap_y + CAPTION_H / 2 - 2
        progress = (seg_x, width - PAD)
        body.append('<g>')
        for i, s in enumerate(screens):
            x = seg_x + i * (seg_w + gap)
            a, b = starts[i], starts[i] + s.seconds
            body.append('<rect x="%s" y="%s" width="%s" height="4" rx="2" fill="%s"/>' % (num(x), num(seg_y), num(seg_w), KEY_BG))
            body.append('<rect class="pg p%d" x="%s" y="%s" width="%s" height="4" rx="2"/>' % (i, num(x), num(seg_y), num(seg_w)))
            css.append("@keyframes p%d{0%%,%s{transform:scaleX(0)}%s,100%%{transform:scaleX(1)}}.p%d{animation-name:p%d}"
                       % (i, pct(a, total), pct(b, total), i, i))
        body.append("</g>")

    if command:
        body += intro_scene(command, width, term_y, cap_y)
        typed = len(command) * TYPE_STEP
        css.append("@keyframes intro{0%%{visibility:visible}%s,100%%{visibility:hidden}}.intro{animation-name:intro}"
                   % pct(intro, total))
        css.append("@keyframes ty{0%%,%s{transform:translateX(0);animation-timing-function:steps(%d,end)}%s,100%%"
                   "{transform:translateX(%spx)}}.ty{animation:ty %ss linear infinite}"
                   % (pct(TYPE_FROM, total), len(command), pct(TYPE_FROM + typed, total), num(len(command) * CW), num(total)))

    for i, s in enumerate(screens):
        cls = ["sc"]
        if i == 0:
            cls.append("poster")
        if looping:
            a, b = starts[i], starts[i] + s.seconds
            shown = "%s{visibility:visible}" % pct(a, total) if a else ""
            css.append("@keyframes k%d{0%%{visibility:%s}%s%s,100%%{visibility:hidden}}.k%d{animation-name:k%d}"
                       % (i, "hidden" if a else "visible", shown, pct(b, total), i, i))
            cls.append("k%d" % i)
        body.append('<g class="%s">' % " ".join(cls))
        body.append('<g transform="translate(%s,%s)">' % (PAD, num(term_y)))
        body += render_screen(s.rows, s.cursor, tclass, fclass, sclass)
        body.append("</g>")
        body.append(caption_bar(s.keys, s.caption, cap_y))
        body.append("</g>")

    style = [
        "text{font-family:%s;font-size:%spx;white-space:pre}" % (MONO, FS),
        ".ti{font-family:%s;fill:%s;font-size:13px;font-weight:600}" % (SANS, MUTED),
        ".pr{fill:%s}.cm{fill:%s}.cur{fill:%s}" % (PROMPT, FG, FG),
        ".cap{font-family:%s;font-size:14.5px;fill:%s}" % (SANS, FG),
        ".key{fill:%s;stroke:%s}.kt{fill:#fff;font-size:13px;font-weight:700}" % (KEY_BG, KEY_EDGE),
        ".sc{visibility:hidden;animation-duration:%ss;animation-timing-function:step-end;animation-iteration-count:infinite}"
        % num(total),
        ".poster{visibility:visible}",
        ".pg{fill:url(#pg);transform:scaleX(0);transform-box:fill-box;transform-origin:0 50%%;"
        "animation-duration:%ss;animation-timing-function:linear;animation-iteration-count:infinite}" % num(total),
        ".cur{animation:blink 1s step-end infinite}@keyframes blink{50%{opacity:0}}",
    ]
    style += [".%s{fill:%s%s%s%s}" % (n, k[0], ";font-weight:700" if k[1] else "", ";font-style:italic" if k[2] else "",
                                       ";text-decoration:line-through" if k[3] else "") for k, n in tclass.names.items()]
    style += [".%s{fill:%s}" % (n, fill) for fill, n in fclass.names.items()]
    style += [".%s{fill:none;stroke:%s}" % (n, stroke) for stroke, n in sclass.names.items()]
    style += css
    style.append("@media (prefers-reduced-motion:reduce){.sc,.pg,.ty,.cur{animation:none}}")

    out_w, out_h = width + 2 * MARGIN, height + 2 * MARGIN
    return "\n".join([
        '<svg xmlns="http://www.w3.org/2000/svg" width="%s" height="%s" viewBox="%s %s %s %s" role="img">'
        % (num(out_w), num(out_h), -MARGIN, -MARGIN, num(out_w), num(out_h)),
        "<title>%s</title>" % html.escape(title, quote=False),
        "<style>%s</style>" % "".join(style),
        *defs(progress),
        *body,
        "</svg>",
        "",
    ])


def intro_scene(command, width, term_y, cap_y):
    """A prompt that types the command: the text sits under a cover that steps right."""
    x, y = PAD, term_y + BASELINE
    cmd_x, cmd_w = x + 2 * CW, len(command) * CW
    return [
        '<g class="sc intro">',
        '<text class="pr" x="%s" y="%s">$</text>' % (num(x), num(y)),
        '<text class="cm" x="%s" y="%s" textLength="%s">%s</text>'
        % (num(cmd_x), num(y), num(cmd_w), html.escape(command, quote=False)),
        '<g class="ty"><rect class="cur" x="%s" y="%s" width="%s" height="%s"/>'
        '<rect x="%s" y="%s" width="%s" height="%s" fill="%s"/></g>'
        % (num(cmd_x), num(term_y + 1), num(CW), CH - 2, num(cmd_x + CW), num(term_y), num(cmd_w + CW), CH, BG),
        caption_bar("", INTRO_CAPTION, cap_y),
        "</g>",
    ]


def caption_bar(keys, caption, cap_y):
    mid = cap_y + CAPTION_H / 2
    x, out = PAD + 2, []
    for key in keys.split():
        w = max(24, len(key) * CW + 16)
        out.append('<rect class="key" x="%s" y="%s" width="%s" height="24" rx="5"/>' % (num(x), num(mid - 12), num(w)))
        out.append('<text class="kt" x="%s" y="%s" text-anchor="middle">%s</text>'
                   % (num(x + w / 2), num(mid + 4.5), html.escape(key, quote=False)))
        x += w + 5
    if keys.strip():
        x += 9
    out.append('<text class="cap" x="%s" y="%s">%s</text>' % (num(x), num(mid + 5), html.escape(caption, quote=False)))
    return "".join(out)


def read_screens(tsv):
    screens = []
    for line in tsv.read_text(encoding="utf-8").splitlines():
        name, capture, seconds, keys, caption, cursor = line.split("\t")
        cur = cursor.split()
        cur = (int(cur[0]), int(cur[1]), cur[2] if len(cur) > 2 else "block") if len(cur) >= 2 else None
        screens.append(Screen(name, read_screen(tsv.parent / capture), float(seconds), keys, caption, cur))
    return screens


def main():
    global ICONS
    parser = argparse.ArgumentParser(description="Turns tmux screen captures into an animated SVG.")
    parser.add_argument("screens", type=Path, help="tsv: name, capture, seconds, keys, caption, cursor")
    parser.add_argument("--type", metavar="COMMAND", help="type this command at a prompt first")
    parser.add_argument("--title", default="workspace.nvim in the terminal", help="the SVG title")
    parser.add_argument("--name", default="workspace.nvim", help="the window title")
    parser.add_argument("--icons", type=Path, metavar="FONT", help="a TrueType Nerd Font to draw icons from")
    args = parser.parse_args()
    if args.icons:
        ICONS = IconFont(args.icons)
    sys.stdout.write(build(read_screens(args.screens), args.type, args.title, args.name))


if __name__ == "__main__":
    main()
