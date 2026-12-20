from PIL import Image
import os

src = r"C:\Users\12981\.dsh\attachments\v1\objects\17\17cd0ae0d75ed76582cebeab9c5538b2a84081f5c8c5e6c040fb58a701f2c681"
dst = os.path.join(os.path.dirname(os.path.abspath(__file__)), "panel_bg_new.jpg")
im = Image.open(src).convert("RGB")
print(im.size)
im.save(dst, "JPEG", quality=92, optimize=True)
