"""Capture an X display to a PNG, and optionally decode QR codes on it.

Usage: grab.py DISPLAY OUT.png [--qr] [--pixel X,Y]

The image comes from the X server, not from Emacs, so it shows what is
on the screen.  With --qr, each QR code found is printed as one line of
base64 of its bytes.  With --pixel, the color at screen position X,Y
is printed as "RED GREEN BLUE", each from 0 to 255.
"""

import base64
import sys

import zxingcpp
from PIL import ImageGrab


def main():
    display, out = sys.argv[1], sys.argv[2]
    image = ImageGrab.grab(xdisplay=display)
    image.save(out)
    if "--pixel" in sys.argv[3:]:
        x, y = sys.argv[sys.argv.index("--pixel") + 1].split(",")
        print(*image.convert("RGB").getpixel((int(x), int(y))))
    if "--qr" in sys.argv[3:]:
        for result in zxingcpp.read_barcodes(image):
            if result.format == zxingcpp.BarcodeFormat.QRCode:
                print(base64.b64encode(result.bytes).decode())


if __name__ == "__main__":
    main()
