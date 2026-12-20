#!/usr/bin/env python3
"""Простые векторные варианты логотипа Hardware Control (1024×1024 PNG)."""
from PIL import Image, ImageDraw
import numpy as np
import os

W = 1024
S = 4          # суперсэмплинг для гладких краёв
R = 230        # радиус скругления иконки
GRAPHITE = (35, 43, 54, 255)
GRAPHITE_SOFT = (64, 76, 92, 255)
BLUE = (47, 124, 246, 255)
BLUE_LIGHT = (86, 155, 255, 255)
WHITE = (255, 255, 255, 255)
SILVER = (232, 238, 246, 255)

OUT_DIR = os.path.dirname(os.path.abspath(__file__))


def sc(v):
    return int(round(v * S))


def sbox(box):
    return [sc(v) for v in box]


def rounded(draw, box, radius, fill=None, outline=None, width=0):
    draw.rounded_rectangle(sbox(box), radius=sc(radius), fill=fill,
                           outline=outline, width=sc(width) if width else 0)


def circle(draw, cx, cy, r, fill=None, outline=None, width=0):
    draw.ellipse(sbox([cx - r, cy - r, cx + r, cy + r]), fill=fill,
                 outline=outline, width=sc(width) if width else 0)


def stroke_line(draw, points, fill, width):
    pts = [(sc(x), sc(y)) for x, y in points]
    draw.line(pts, fill=fill, width=sc(width), joint="curve")
    for x, y in points:
        circle(draw, x, y, width / 2, fill=fill)


def stroke_arc(draw, cx, cy, r, start, end, fill, width):
    import math
    steps = max(8, int(abs(end - start)))
    pts = []
    for i in range(steps + 1):
        ang = math.radians(start + (end - start) * i / steps)
        pts.append((cx + r * math.cos(ang), cy + r * math.sin(ang)))
    stroke_line(draw, pts, fill, width)


def rotated_ellipse_points(cx, cy, rx, ry, rot_deg, n=96):
    import math
    rot = math.radians(rot_deg)
    pts = []
    for i in range(n):
        t = 2 * math.pi * i / n
        x = rx * math.cos(t)
        y = ry * math.sin(t)
        px = cx + x * math.cos(rot) - y * math.sin(rot)
        py = cy + x * math.sin(rot) + y * math.cos(rot)
        pts.append((sc(px), sc(py)))
    return pts


def gradient_tile(top, bottom):
    yy, xx = np.mgrid[0:W, 0:W].astype(np.float32)
    t = np.clip((xx * 0.30 + yy * 0.70) / (W - 1), 0, 1)
    top = np.array(top[:3], dtype=np.float32)
    bottom = np.array(bottom[:3], dtype=np.float32)
    rgb = top[None, None, :] * (1 - t[..., None]) + bottom[None, None, :] * t[..., None]
    arr = np.zeros((W, W, 4), dtype=np.uint8)
    arr[..., :3] = np.clip(rgb, 0, 255).astype(np.uint8)
    arr[..., 3] = 255
    img = Image.fromarray(arr, "RGBA")

    mask_hi = Image.new("L", (W * 2, W * 2), 0)
    md = ImageDraw.Draw(mask_hi)
    md.rounded_rectangle([0, 0, W * 2 - 1, W * 2 - 1], radius=R * 2, fill=255)
    mask = mask_hi.resize((W, W), Image.LANCZOS)
    img.putalpha(mask)
    return img


def render(name, top, bottom, draw_fn):
    bg = gradient_tile(top, bottom)
    fg = Image.new("RGBA", (W * S, W * S), (0, 0, 0, 0))
    d = ImageDraw.Draw(fg)
    draw_fn(d)
    fg_small = fg.resize((W, W), Image.LANCZOS)
    bg.alpha_composite(fg_small)
    path = os.path.join(OUT_DIR, name)
    bg.save(path)
    print("saved", path)


# ------------------------------------------------------------------
# 1. Чип с ползунками
# ------------------------------------------------------------------
def draw_chip_sliders(d):
    # Пины чипа
    pin_w, pin_l = 26, 44
    for i in range(5):
        c = 388 + i * 62
        rounded(d, [c - pin_w / 2, 300 - pin_l, c + pin_w / 2, 312], 11, fill=GRAPHITE)
        rounded(d, [c - pin_w / 2, 712, c + pin_w / 2, 724 + pin_l], 11, fill=GRAPHITE)
        rounded(d, [300 - pin_l, c - pin_w / 2, 312, c + pin_w / 2], 11, fill=GRAPHITE)
        rounded(d, [712, c - pin_w / 2, 724 + pin_l, c + pin_w / 2], 11, fill=GRAPHITE)
    # Корпус чипа
    rounded(d, [292, 292, 732, 732], 86, fill=GRAPHITE)
    # Три ползунка
    rows = [(414, 430), (512, 588), (610, 486)]
    for y, knob_x in rows:
        stroke_line(d, [(378, y), (646, y)], GRAPHITE_SOFT, 15)
        stroke_line(d, [(378, y), (knob_x, y)], BLUE_LIGHT, 15)
        circle(d, knob_x, y, 33, fill=BLUE)
        circle(d, knob_x, y, 11, fill=WHITE)


# ------------------------------------------------------------------
# 2. Чип с монограммой HC (белый фон, как маркировка на STM32)
# ------------------------------------------------------------------
def draw_hc_mark(d, cx, cy, height, color_h, color_c):
    """Монограмма HC из H-образных стоек и дуги C; height — высота букв."""
    t = height * 0.168
    hw = height * 0.603
    left = cx - height * 0.696
    top = cy - height / 2
    rounded(d, [left, top, left + t, top + height], t / 2, fill=color_h)
    rounded(d, [left + hw - t, top, left + hw, top + height], t / 2, fill=color_h)
    rounded(d, [left, cy - t / 2, left + hw, cy + t / 2], t / 2, fill=color_h)
    c_cx = left + height * 0.933
    c_r = height * 0.375
    stroke_arc(d, c_cx, cy, c_r, 46, 314, color_c, t)


def filled_ellipse(d, cx, cy, rx, ry, rot_deg, fill):
    d.polygon(rotated_ellipse_points(cx, cy, rx, ry, rot_deg, n=160), fill=fill)


def draw_hard_hat_3q(d, cx, cy):
    """Белая строительная каска в ракурсе три четверти."""
    white = (255, 255, 255, 255)
    soft_white = (246, 249, 253, 255)
    shade = (206, 218, 232, 255)
    shade_dark = (176, 192, 211, 255)

    # Задняя/нижняя часть полей и тень под ними
    filled_ellipse(d, cx + 8, cy + 118, 252, 62, -9, shade_dark)
    filled_ellipse(d, cx + 6, cy + 108, 250, 58, -9, soft_white)

    # Купол: лёгкая тень справа-снизу и белая освещённая часть
    filled_ellipse(d, cx + 2, cy - 4, 178, 192, -10, shade)
    filled_ellipse(d, cx - 12, cy - 16, 174, 186, -10, white)

    # Блик-тень по нижней правой кромке купола
    filled_ellipse(d, cx + 26, cy + 22, 138, 150, -10, shade)
    filled_ellipse(d, cx - 2, cy - 6, 144, 154, -10, white)

    # Передняя часть полей (козырёк) поверх низа купола
    filled_ellipse(d, cx + 8, cy + 132, 254, 56, -9, shade)
    filled_ellipse(d, cx + 6, cy + 122, 254, 54, -9, white)

    # Ребро жёсткости по центру купола (от переда к заду)
    ridge_pts = [(cx - 40, cy + 86), (cx - 28, cy - 4), (cx - 2, cy - 98),
                 (cx + 26, cy - 158)]
    shadow_pts = [(x + 12, y + 5) for x, y in ridge_pts]
    stroke_line(d, shadow_pts, shade, 38)
    stroke_line(d, ridge_pts, white, 32)

    # Боковые вентиляционные прорези-блики на куполе
    stroke_line(d, [(cx + 86, cy - 72), (cx + 106, cy - 8), (cx + 112, cy + 44)], shade, 18)
    stroke_line(d, [(cx - 98, cy - 42), (cx - 106, cy + 6), (cx - 102, cy + 42)], shade, 16)


def draw_chip_helmet(d):
    # Крупный корпус 650×650, пины почти до краёв иконки.
    pin_w = 34
    left, top, right, bottom = 187, 187, 837, 837
    centers = [343, 427, 512, 597, 681]
    for c in centers:
        rounded(d, [c - pin_w / 2, top - 56, c + pin_w / 2, top + 12], 12, fill=GRAPHITE)
        rounded(d, [c - pin_w / 2, bottom - 12, c + pin_w / 2, bottom + 56], 12, fill=GRAPHITE)
        rounded(d, [left - 56, c - pin_w / 2, left + 12, c + pin_w / 2], 12, fill=GRAPHITE)
        rounded(d, [right - 12, c - pin_w / 2, right + 56, c + pin_w / 2], 12, fill=GRAPHITE)
    # Корпус чипа
    rounded(d, [left, top, right, bottom], 132, fill=GRAPHITE)
    # Синяя точка (pin 1) слева сверху, как на STM32
    circle(d, 238, 272, 12, fill=BLUE_LIGHT)
    # Белая строительная каска в ракурсе три четверти
    draw_hard_hat_3q(d, 512, 514)


# ------------------------------------------------------------------
# 3. Монограмма HC
# ------------------------------------------------------------------
def draw_hc(d):
    # H — графит
    rounded(d, [189, 280, 267, 744], 39, fill=GRAPHITE)
    rounded(d, [391, 280, 469, 744], 39, fill=GRAPHITE)
    rounded(d, [189, 473, 469, 551], 39, fill=GRAPHITE)
    # C — синяя дуга с круглыми концами
    stroke_arc(d, 622, 512, 174, 46, 314, BLUE, 78)


# ------------------------------------------------------------------
# 4. Крутилка (циферблат) с чипом
# ------------------------------------------------------------------
def draw_dial_chip(d):
    # Внешнее кольцо
    circle(d, 512, 512, 262, outline=GRAPHITE, width=58)
    # Синий сектор-указатель сверху справа
    stroke_arc(d, 512, 512, 262, -78, -24, BLUE, 58)
    # Чип в центре
    pin_w, pin_l = 22, 38
    for i in range(4):
        c = 418 + i * 63
        rounded(d, [c - pin_w / 2, 386 - pin_l, c + pin_w / 2, 396], 9, fill=GRAPHITE)
        rounded(d, [c - pin_w / 2, 628, c + pin_w / 2, 638 + pin_l], 9, fill=GRAPHITE)
        rounded(d, [386 - pin_l, c - pin_w / 2, 396, c + pin_w / 2], 9, fill=GRAPHITE)
        rounded(d, [628, c - pin_w / 2, 638 + pin_l, c + pin_w / 2], 9, fill=GRAPHITE)
    rounded(d, [382, 382, 642, 642], 58, fill=WHITE, outline=GRAPHITE, width=30)
    circle(d, 512, 512, 40, fill=BLUE)


def main():
    render("option1-chip-sliders.png", (248, 251, 255), (207, 223, 242), draw_chip_sliders)
    render("option2-chip-helmet.png", (255, 255, 255), (240, 243, 247), draw_chip_helmet)
    render("option3-hc-monogram.png", (251, 250, 247), (228, 233, 240), draw_hc)
    render("option4-dial-chip.png", (242, 246, 251), (200, 214, 231), draw_dial_chip)


if __name__ == "__main__":
    main()
