#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Рисует иконку приложения «Ядра» (AppIcon.icns) в стиле встроенных приложений macOS.

Без сторонних библиотек: только стандартный Python 3 + sips/iconutil.
Запуск: python3 tools/make_icon.py
"""

import math
import os
import struct
import subprocess
import zlib

S = 1024
PX = bytearray(S * S * 4)  # RGBA, straight alpha

CUR_DIR = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(CUR_DIR)
RES_DIR = os.path.join(ROOT, "Resources")
BUILD_DIR = os.path.join(ROOT, "build")
ICNS_PATH = os.path.join(RES_DIR, "AppIcon.icns")
PREVIEW_PATH = os.path.join(BUILD_DIR, "icon_preview.png")

CX = CY = 512.0
BODY_HALF = 412.0   # 824×824 — сеточно-стандартный размер иконки macOS (Big Sur+)
BODY_RADIUS = 185.0


def clamp(v, lo, hi):
    return lo if v < lo else hi if v > hi else v


def lerp(a, b, t):
    return a + (b - a) * t


def rounded_box_sdf(x, y, cx, cy, hw, hh, r):
    qx = abs(x - cx) - (hw - r)
    qy = abs(y - cy) - (hh - r)
    dx = max(qx, 0.0)
    dy = max(qy, 0.0)
    return math.hypot(dx, dy) + min(max(qx, qy), 0.0) - r


def blend_px(idx, r, g, b, a):
    """Source-over поверх RGBA (straight alpha)."""
    if a <= 0.0:
        return
    if a > 1.0:
        a = 1.0
    da = PX[idx + 3] / 255.0
    out_a = a + da * (1.0 - a)
    if out_a <= 0.0:
        return
    inv = da * (1.0 - a)
    PX[idx] = int(clamp((r * a + PX[idx] * inv) / out_a, 0.0, 255.0))
    PX[idx + 1] = int(clamp((g * a + PX[idx + 1] * inv) / out_a, 0.0, 255.0))
    PX[idx + 2] = int(clamp((b * a + PX[idx + 2] * inv) / out_a, 0.0, 255.0))
    PX[idx + 3] = int(clamp(out_a * 255.0, 0.0, 255.0))


def draw_shape(cx, cy, hw, hh, r, fill, alpha=1.0, ring=0.0, pad=2.0):
    """Скруглённый прямоугольник/рамка. fill(px, py) -> (r, g, b)."""
    x0 = max(0, int(cx - hw - ring - pad))
    x1 = min(S - 1, int(cx + hw + ring + pad))
    y0 = max(0, int(cy - hh - ring - pad))
    y1 = min(S - 1, int(cy + hh + ring + pad))
    for y in range(y0, y1 + 1):
        row = y * S * 4
        py = y + 0.5
        for x in range(x0, x1 + 1):
            px = x + 0.5
            d = rounded_box_sdf(px, py, cx, cy, hw, hh, r)
            if ring > 0.0:
                d = abs(d + ring * 0.5) - ring * 0.5
            cov = 0.5 - d
            if cov <= 0.0:
                continue
            if cov > 1.0:
                cov = 1.0
            cr, cg, cb = fill(px, py)
            blend_px(row + x * 4, cr, cg, cb, cov * alpha)


def solid(color, alpha=1.0):
    return lambda px, py: color


def draw_body_shadow():
    """Мягкая тень под иконкой (гауссово размытие силуэта)."""
    sigma = 20.0
    dy = 16.0
    shadow_alpha = 0.30
    reach = int(BODY_HALF + 3.0 * sigma)
    for y in range(max(0, int(CY + dy - reach)), min(S, int(CY + dy + reach))):
        row = y * S * 4
        py = y + 0.5
        for x in range(max(0, int(CX - reach)), min(S, int(CX + reach))):
            px = x + 0.5
            d = rounded_box_sdf(px, py, CX, CY + dy, BODY_HALF, BODY_HALF, BODY_RADIUS)
            a = shadow_alpha * 0.5 * math.erfc(d / (sigma * math.sqrt(2.0)))
            if a > 0.002:
                blend_px(row + x * 4, 0, 0, 0, a)


def draw_body():
    left = CX - BODY_HALF
    top = CY - BODY_HALF
    span = BODY_HALF * 2.0
    c_top_a = (96, 184, 255)   # светлый голубой сверху
    c_top_b = (54, 142, 250)
    c_bot_a = (22, 112, 236)   # насыщенный синий снизу
    c_bot_b = (8, 86, 214)

    def fill(px, py):
        tx = clamp((px - left) / span, 0.0, 1.0)
        ty = clamp((py - top) / span, 0.0, 1.0)
        t = clamp(ty * 0.86 + tx * 0.14, 0.0, 1.0)
        r = lerp(lerp(c_top_a[0], c_top_b[0], tx), lerp(c_bot_a[0], c_bot_b[0], tx), t)
        g = lerp(lerp(c_top_a[1], c_top_b[1], tx), lerp(c_bot_a[1], c_bot_b[1], tx), t)
        b = lerp(lerp(c_top_a[2], c_top_b[2], tx), lerp(c_bot_a[2], c_bot_b[2], tx), t)
        # мягкий блик сверху
        hx = (px - 410.0) / 300.0
        hy = (py - 170.0) / 190.0
        hl = math.exp(-0.5 * (hx * hx + hy * hy))
        r += 32.0 * hl
        g += 26.0 * hl
        b += 14.0 * hl
        return clamp(r, 0.0, 255.0), clamp(g, 0.0, 255.0), clamp(b, 0.0, 255.0)

    draw_shape(CX, CY, BODY_HALF, BODY_HALF, BODY_RADIUS, fill)

    # Тонкая внутренняя подсветка по краю (стеклянный объём в духе иконок macOS)
    def rim(px, py):
        ty = clamp((py - top) / span, 0.0, 1.0)
        t = 1.0 - ty
        return lerp(255.0, 235.0, t), lerp(255.0, 245.0, t), 255.0

    draw_shape(CX, CY, BODY_HALF - 3.0, BODY_HALF - 3.0, BODY_RADIUS - 3.0, rim,
               alpha=0.22, ring=4.0)


def draw_glyph():
    white = (255, 255, 255)

    # Контактные ножки чипа (рисуются первыми, корпус перекрывает их основания)
    pin_offsets = (-138.0, -69.0, 0.0, 69.0, 138.0)
    pin_len = 44.0
    pin_half_w = 12.0
    pin_half_l = 21.0
    pin_alpha = 0.94
    for off in pin_offsets:
        draw_shape(CX + off, CY - 190.0 - pin_half_l + 4.0, pin_half_w, pin_half_l, 9.0,
                   solid(white), alpha=pin_alpha)
        draw_shape(CX + off, CY + 190.0 + pin_half_l - 4.0, pin_half_w, pin_half_l, 9.0,
                   solid(white), alpha=pin_alpha)
        draw_shape(CX - 190.0 - pin_half_l + 4.0, CY + off, pin_half_l, pin_half_w, 9.0,
                   solid(white), alpha=pin_alpha)
        draw_shape(CX + 190.0 + pin_half_l - 4.0, CY + off, pin_half_l, pin_half_w, 9.0,
                   solid(white), alpha=pin_alpha)

    # Корпус чипа — белая рамка
    draw_shape(CX, CY, 190.0, 190.0, 84.0, solid(white), ring=44.0)

    # Ядра: 2 ряда по 4; 6 включены, 2 «выключены» (полупрозрачные)
    tile_half = 28.0
    gap = 16.0
    start_x = CX - (4 * 2 * tile_half + 3 * gap) / 2.0 + tile_half
    start_y = CY - (2 * 2 * tile_half + gap) / 2.0 + tile_half
    for row in range(2):
        for col in range(4):
            tx = start_x + col * (2 * tile_half + gap)
            ty = start_y + row * (2 * tile_half + gap)
            on = not (row == 1 and col >= 2)
            draw_shape(tx, ty, tile_half, tile_half, 13.0, solid(white),
                       alpha=1.0 if on else 0.32)


def write_png(path, data):
    raw = bytearray()
    stride = S * 4
    for y in range(S):
        raw.append(0)
        raw += data[y * stride:(y + 1) * stride]

    def chunk(tag, payload):
        return (
            struct.pack(">I", len(payload))
            + tag
            + payload
            + struct.pack(">I", zlib.crc32(tag + payload) & 0xFFFFFFFF)
        )

    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", S, S, 8, 6, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(bytes(raw), 9))
    png += chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)


def main():
    os.makedirs(RES_DIR, exist_ok=True)
    os.makedirs(BUILD_DIR, exist_ok=True)

    draw_body_shadow()
    draw_body()
    draw_glyph()

    write_png(PREVIEW_PATH, bytes(PX))

    iconset = os.path.join(BUILD_DIR, "AppIcon.iconset")
    os.makedirs(iconset, exist_ok=True)
    for base in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            size = base * scale
            name = f"icon_{base}x{base}{'@2x' if scale == 2 else ''}.png"
            dst = os.path.join(iconset, name)
            if size == 1024:
                subprocess.run(["cp", PREVIEW_PATH, dst], check=True)
            else:
                subprocess.run(
                    ["sips", "-z", str(size), str(size), PREVIEW_PATH, "--out", dst],
                    check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )

    subprocess.run(["iconutil", "-c", "icns", iconset, "-o", ICNS_PATH], check=True)
    subprocess.run(["rm", "-rf", iconset], check=True)
    print("Готово:", ICNS_PATH)


if __name__ == "__main__":
    main()
