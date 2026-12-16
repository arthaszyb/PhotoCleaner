import sys
from PIL import Image, ImageDraw, ImageFilter
S = 4096                      # draw large, scale down
K = S / 1024
def k(v): return int(v * K)

def squircle_mask(size, box, radius):
    m = Image.new("L", (size, size), 0)
    ImageDraw.Draw(m).rounded_rectangle(box, radius=radius, fill=255)
    return m

def gradient(size, top, bottom):
    g = Image.new("RGB", (1, size))
    for y in range(size):
        t = y / (size - 1)
        g.putpixel((0, y), tuple(int(a + (b - a) * t) for a, b in zip(top, bottom)))
    return g.resize((size, size))

img = Image.new("RGBA", (S, S), (0, 0, 0, 0))
# macOS icon grid: 824x824 body centred in 1024, corner radius ~185
body = (k(100), k(100), k(924), k(924))
shadow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
ImageDraw.Draw(shadow).rounded_rectangle((k(100), k(118), k(924), k(942)), radius=k(185), fill=(0, 0, 0, 90))
shadow = shadow.filter(ImageFilter.GaussianBlur(k(18)))
img.alpha_composite(shadow)
bg = gradient(S, (64, 120, 255), (24, 186, 170)).convert("RGBA")
img.paste(bg, (0, 0), squircle_mask(S, body, k(185)))

def card(angle, dx, dy, fill, photo):
    w, h = k(470), k(370)
    pad = k(26)
    layer = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    c = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    d = ImageDraw.Draw(c)
    d.rounded_rectangle((0, 0, w - 1, h - 1), radius=k(34), fill=fill)
    if photo:
        inner = (pad, pad, w - pad, h - pad)
        sky = gradient(inner[3] - inner[1], (255, 214, 140), (255, 160, 120)).resize((inner[2] - inner[0], inner[3] - inner[1]))
        m = squircle_mask(max(sky.size), (0, 0, sky.size[0] - 1, sky.size[1] - 1), k(18)).crop((0, 0) + sky.size)
        c.paste(sky, inner[:2], m)
        iw, ih = inner[2] - inner[0], inner[3] - inner[1]
        ox, oy = inner[0], inner[1]
        d.ellipse((ox + iw * 0.62, oy + ih * 0.16, ox + iw * 0.82, oy + ih * 0.16 + iw * 0.20), fill=(255, 250, 230))
        d.polygon([(ox, oy + ih), (ox + iw * 0.36, oy + ih * 0.42), (ox + iw * 0.62, oy + ih), ], fill=(64, 120, 200))
        d.polygon([(ox + iw * 0.38, oy + ih), (ox + iw * 0.70, oy + ih * 0.55), (ox + iw, oy + ih * 0.88), (ox + iw, oy + ih)], fill=(40, 90, 170))
    c = c.rotate(angle, resample=Image.BICUBIC, expand=True)
    sh = Image.new("RGBA", c.size, (0, 0, 0, 0))
    sh.putalpha(c.getchannel("A").point(lambda a: a * 0.35))
    sh = sh.filter(ImageFilter.GaussianBlur(k(14)))
    cx, cy = S // 2 + dx - c.size[0] // 2, S // 2 + dy - c.size[1] // 2
    layer.alpha_composite(sh, (cx, cy + k(14)))
    layer.alpha_composite(c, (cx, cy))
    return layer

img.alpha_composite(card(11, k(48), k(-56), (255, 255, 255, 120), False))
img.alpha_composite(card(-6, k(-34), k(30), (255, 255, 255, 255), True))

# badge: tidy-up checkmark
bx, by, br = k(700), k(694), k(118)
badge = Image.new("RGBA", (S, S), (0, 0, 0, 0))
bd = ImageDraw.Draw(badge)
bd.ellipse((bx - br, by - br + k(10), bx + br, by + br + k(10)), fill=(0, 0, 0, 70))
badge = badge.filter(ImageFilter.GaussianBlur(k(10)))
bd = ImageDraw.Draw(badge)
bd.ellipse((bx - br - k(12), by - br - k(12), bx + br + k(12), by + br + k(12)), fill=(255, 255, 255, 255))
bd.ellipse((bx - br, by - br, bx + br, by + br), fill=(52, 199, 89, 255))
bd.line([(bx - k(54), by + k(2)), (bx - k(14), by + k(44)), (bx + k(60), by - k(44))],
        fill=(255, 255, 255, 255), width=k(30), joint="curve")
for (x, y) in [(bx - k(54), by + k(2)), (bx + k(60), by - k(44))]:
    bd.ellipse((x - k(15), y - k(15), x + k(15), y + k(15)), fill=(255, 255, 255, 255))
img.alpha_composite(badge)

out = img.resize((1024, 1024), Image.LANCZOS)
out.save(sys.argv[1] + "/icon_1024.png")
out.save(sys.argv[1] + "/AppIcon.icns", sizes=[(16,16),(32,32),(64,64),(128,128),(256,256),(512,512),(1024,1024)])
out.resize((128, 128), Image.LANCZOS).save(sys.argv[1] + "/icon_128.png")
