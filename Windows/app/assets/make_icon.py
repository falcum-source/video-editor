"""Makes icon.ico (16 to 256 pixels) from the shapes of icon.svg, drawn with Pillow so no SVG renderer is needed.

Run from this folder: python3 make_icon.py. The smallest sizes leave out the timeline strip, which would be a blur.
"""
from PIL import Image, ImageDraw

NAVY, EDGE = (23, 27, 36, 255), (42, 48, 64, 255)
BLUE, STRIP, HEAD = (140, 200, 255, 255), (59, 110, 165, 255), (168, 212, 255, 255)
SIZES = [16, 24, 32, 48, 64, 128, 256]
SCALE = 8  # drawn this many times larger, then shrunk, for smooth edges


def draw(size: int) -> Image.Image:
    big = size * SCALE
    k = big / 256
    img = Image.new("RGBA", (big, big), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    d.rounded_rectangle([8 * k, 8 * k, 248 * k, 248 * k], radius=52 * k, fill=NAVY, outline=EDGE, width=max(1, round(6 * k)))
    small = size < 32
    # Without the strip the triangle sits in the middle.
    dy = 12 if small else 0
    d.polygon([(84 * k, (56 + dy) * k), (198 * k, (123 + dy) * k), (84 * k, (190 + dy) * k)], fill=BLUE)
    if not small:
        d.rounded_rectangle([56 * k, 206 * k, 200 * k, 220 * k], radius=7 * k, fill=STRIP)
        d.rounded_rectangle([122 * k, 198 * k, 132 * k, 228 * k], radius=5 * k, fill=HEAD)
    return img.resize((size, size), Image.LANCZOS)


if __name__ == "__main__":
    images = [draw(s) for s in SIZES]
    images[-1].save("icon.ico", format="ICO", sizes=[(s, s) for s in SIZES], append_images=images[:-1])
    images[-1].save("icon-256.png")
    print("icon.ico:", ", ".join(f"{s}px" for s in SIZES))
