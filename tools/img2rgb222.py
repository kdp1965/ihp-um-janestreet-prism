#!/usr/bin/env python3
"""img2rgb222.py IMAGE [-o OUT] [--no-dither] [--c NAME]

Convert a picture to the VGA chroma's frame buffer format: 160 x 120 pixels,
one byte each, 00RRGGBB (two bits per colour, NuttX FB_FMT_RGB8_222), rows
top to bottom, 19,200 bytes.  The picture is scaled to fill 160 x 120
(cropped at the centre if its shape is not 4:3) and reduced to the four
levels per colour with Floyd-Steinberg error diffusion, serpentine.

Writes OUT.bin (the bytes) and OUT.png (what the monitor will show, four
times enlarged).  With --c NAME also OUT.c, a `const uint8_t NAME[19200]`.
OUT defaults to the image's name without its extension.
"""
import argparse
import os

import numpy as np
from PIL import Image

W, H = 160, 120


def convert(path, dither=True):
    im = Image.open(path).convert('RGB')
    # fill 160 x 120: scale so the picture covers it, crop the centre
    scale = max(W / im.width, H / im.height)
    size = (max(W, round(im.width * scale)), max(H, round(im.height * scale)))
    im = im.resize(size, Image.LANCZOS)
    left, top = (im.width - W) // 2, (im.height - H) // 2
    px = np.asarray(im.crop((left, top, left + W, top + H)), dtype=np.float32)

    out = np.zeros((H, W, 3), dtype=np.uint8)           # levels 0..3
    for y in range(H):
        xs = range(W) if y % 2 == 0 else range(W - 1, -1, -1)
        step = 1 if y % 2 == 0 else -1
        for x in xs:
            old = px[y, x]
            lvl = np.clip(np.rint(old / 85.0), 0, 3)
            out[y, x] = lvl
            if not dither:
                continue
            err = old - lvl * 85.0
            if 0 <= x + step < W:
                px[y, x + step] += err * 7 / 16
            if y + 1 < H:
                if 0 <= x - step < W:
                    px[y + 1, x - step] += err * 3 / 16
                px[y + 1, x] += err * 5 / 16
                if 0 <= x + step < W:
                    px[y + 1, x + step] += err * 1 / 16
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('image')
    ap.add_argument('-o', '--out')
    ap.add_argument('--no-dither', action='store_true')
    ap.add_argument('--c', metavar='NAME')
    a = ap.parse_args()
    base = a.out or os.path.splitext(a.image)[0]

    lv = convert(a.image, not a.no_dither)
    fb = ((lv[:, :, 0] << 4) | (lv[:, :, 1] << 2) | lv[:, :, 2]).astype(np.uint8)
    open(base + '.bin', 'wb').write(fb.tobytes())
    Image.fromarray(lv * 85, 'RGB').resize((W * 4, H * 4), Image.NEAREST).save(base + '.png')
    if a.c:
        with open(base + '.c', 'w') as f:
            f.write('#include <stdint.h>\n\n/* %s: 160 x 120, 00RRGGBB, rows top to bottom */\n\n' % os.path.basename(a.image))
            f.write('const uint8_t %s[%d] =\n{\n' % (a.c, W * H))
            data = fb.tobytes()
            for i in range(0, len(data), 16):
                f.write('  ' + ', '.join('0x%02x' % b for b in data[i:i + 16]) + ',\n')
            f.write('};\n')
    print('%s.bin: %d bytes, %d of 64 colours used; preview %s.png' % (base, fb.size, len(np.unique(fb)), base))


if __name__ == '__main__':
    main()
