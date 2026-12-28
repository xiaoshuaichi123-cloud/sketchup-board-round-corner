# encoding: utf-8
"""生成插件图标（透明底 PNG，24/32/48 三种尺寸）。

图标风格统一约定：
- 24x24 网格，线宽 1.9，圆头/圆角；
- 深灰 #2F3540 画板件轮廓，橙色 #FF8C00 画“圆角/选角标记”（与插件里的圆环标记同色）；
- 两个图标共用同一块板件外框尺寸（16.4 x 12.2），只是圆角数量和标记不同：
  * single_corner：只倒右上角 + 角上套一个橙色圆环（点哪个环倒哪个角）
  * batch_corner ：四个角全部倒圆，四段圆弧都用橙色高亮（全部凸角批量）

实现：全部用“填充多边形/圆环 + 超采样”生成（先画 384x384，再 LANCZOS 缩小），
不用带线宽的描边，避免接头处出现鼓包或缺口。
"""
import math
import os

from PIL import Image, ImageChops, ImageDraw

K = 16                  # 超采样倍数：384x384 -> 缩小到 24/32/48
GRID = 24
CANVAS = GRID * K
STROKE = 1.9
DARK = (47, 53, 64, 255)        # #2F3540
ORANGE = (255, 140, 0, 255)     # #FF8C00


def s(v):
    return v * K


def arc_points(cx, cy, r, a0, a1, steps=48):
    """圆上从 a0 到 a1 的采样点（角度制，0°=3 点方向，顺时针增大）。"""
    pts = []
    for i in range(steps + 1):
        a = math.radians(a0 + (a1 - a0) * i / float(steps))
        pts.append((s(cx + r * math.cos(a)), s(cy + r * math.sin(a))))
    return pts


def rounded_rect_points(x0, y0, x1, y1, radii):
    """圆角矩形轮廓点（顺时针）。radii = (tl, tr, br, bl)。"""
    tl, tr, br, bl = radii
    pts = []
    pts += arc_points(x1 - tr, y0 + tr, tr, 270, 360)
    pts += arc_points(x1 - br, y1 - br, br, 0, 90)
    pts += arc_points(x0 + bl, y1 - bl, bl, 90, 180)
    pts += arc_points(x0 + tl, y0 + tl, tl, 180, 270)
    return pts


def poly_mask(points):
    mask = Image.new('L', (CANVAS, CANVAS), 0)
    ImageDraw.Draw(mask).polygon(points, fill=255)
    return mask


def outline_band_mask(x0, y0, x1, y1, radii, stroke):
    """圆角矩形描边（以 (x0,y0)-(x1,y1) 为中心线，粗细 stroke）。"""
    h = stroke / 2.0
    outer = rounded_rect_points(x0 - h, y0 - h, x1 + h, y1 + h,
                                tuple(r + h for r in radii))
    inner = rounded_rect_points(x0 + h, y0 + h, x1 - h, y1 - h,
                                tuple(max(r - h, 0.05) for r in radii))
    return ImageChops.subtract(poly_mask(outer), poly_mask(inner))


def circle_mask(cx, cy, r):
    return poly_mask(arc_points(cx, cy, r, 0, 360, steps=96))


def ring_mask(cx, cy, r, stroke):
    outer = circle_mask(cx, cy, r + stroke / 2.0)
    inner = circle_mask(cx, cy, max(r - stroke / 2.0, 0.05))
    return ImageChops.subtract(outer, inner)


def corner_arc_mask(cx, cy, r, stroke, a0, a1):
    """某一段圆角弧的描边（外弧 + 内弧反向围成的扇环）。"""
    h = stroke / 2.0
    outer = arc_points(cx, cy, r + h, a0, a1)
    inner = arc_points(cx, cy, r - h, a0, a1)
    return poly_mask(outer + inner[::-1])


def paste_color(img, mask, color):
    layer = Image.new('RGBA', (CANVAS, CANVAS), color)
    img.paste(layer, (0, 0), mask)


# 两个图标共用的板件外框尺寸（24 网格坐标）
BW, BH = 16.4, 12.2


def draw_single_corner():
    img = Image.new('RGBA', (CANVAS, CANVAS), (0, 0, 0, 0))
    x0, y0 = 3.0, 6.75
    x1, y1 = x0 + BW, y0 + BH
    r = 5.0
    radii = (1.6, r, 1.6, 1.6)
    paste_color(img, outline_band_mask(x0, y0, x1, y1, radii, STROKE), DARK)
    # 橙色圆环：圆心压在右上角那段圆角弧的中点上（和插件里“角上的圆环标记”一致），
    # 圆环一半在板内、一半在切掉角的位置，圆角轮廓本身仍然看得清。
    mx = x1 - r + r / math.sqrt(2.0)
    my = y0 + r - r / math.sqrt(2.0)
    paste_color(img, ring_mask(mx, my, 2.4, 1.75), ORANGE)
    return img


def draw_batch_corner():
    img = Image.new('RGBA', (CANVAS, CANVAS), (0, 0, 0, 0))
    x0 = (GRID - BW) / 2.0
    y0 = (GRID - BH) / 2.0
    x1, y1 = x0 + BW, y0 + BH
    r = 3.3
    radii = (r, r, r, r)
    paste_color(img, outline_band_mask(x0, y0, x1, y1, radii, STROKE), DARK)
    # 四段圆角弧全部用橙色重新盖一遍（直边保持深灰）：所有角都倒圆
    corners = [
        (x0 + r, y0 + r, 180, 270),   # 左上
        (x1 - r, y0 + r, 270, 360),   # 右上
        (x1 - r, y1 - r, 0, 90),      # 右下
        (x0 + r, y1 - r, 90, 180),    # 左下
    ]
    for (cx, cy, a0, a1) in corners:
        paste_color(img, corner_arc_mask(cx, cy, r, STROKE, a0, a1), ORANGE)
    return img


def main():
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out_dir = os.path.join(root, 'board_round_corner', 'icons')
    os.makedirs(out_dir, exist_ok=True)
    icons = {
        'single_corner': draw_single_corner(),
        'batch_corner': draw_batch_corner(),
    }
    for name, img in icons.items():
        for size in (24, 32, 48):
            small = img.resize((size, size), Image.LANCZOS)
            path = os.path.join(out_dir, '%s_%d.png' % (name, size))
            small.save(path)
            print('wrote', path, small.size)

    # 对照预览图（不打包进插件）：上排 8 倍放大看线条，下排 24px 原尺寸再放大看小尺寸可读性
    zoom = 8
    cell = GRID * zoom
    pad = 12
    preview = Image.new('RGBA', (pad + 2 * (cell + pad), pad + 2 * (cell + pad)),
                        (245, 245, 245, 255))
    for i, (name, img) in enumerate(icons.items()):
        big = img.resize((cell, cell), Image.LANCZOS)
        preview.paste(big, (pad + i * (cell + pad), pad), big)
        small24 = img.resize((24, 24), Image.LANCZOS).resize((cell, cell), Image.NEAREST)
        preview.paste(small24, (pad + i * (cell + pad), pad + cell + pad), small24)
    preview_path = os.path.join(root, 'tests', 'icon_preview.png')
    preview.save(preview_path)
    print('preview', preview_path)


if __name__ == '__main__':
    main()
