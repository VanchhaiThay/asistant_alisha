"""
Studio-quality AI background remover for Alisha hologram images.
Uses rembg (U2Net/ONNX) to cleanly extract people, anime characters, and objects
from complex backgrounds (buildings, skies, gradients, rooms), then tightly crops
to the subject on a pure transparent PNG.
"""
import sys
from io import BytesIO
from pathlib import Path
from PIL import Image
from rembg import remove, new_session


def remove_bg(src_path: str, dst_path: str) -> None:
    src = Path(src_path)
    if not src.exists():
        raise FileNotFoundError(f"Input image not found: {src_path}")

    raw_bytes = src.read_bytes()
    # isnet-anime is super sharp for anime/illustration characters AND handles people cleanly
    # Fall back to default u2net if needed
    model_name = "u2net"
    session = new_session(model_name)
    out_bytes = remove(raw_bytes, session=session, post_process_mask=True)

    img = Image.open(BytesIO(out_bytes)).convert("RGBA")

    # Clean tiny stray specks below alpha 18 and crop tightly to the visible subject
    alpha = img.getchannel("A")
    mask = alpha.point(lambda a: 255 if a > 18 else 0)
    bbox = mask.getbbox()
    if bbox:
        pad = 12
        x0 = max(0, bbox[0] - pad)
        y0 = max(0, bbox[1] - pad)
        x1 = min(img.width, bbox[2] + pad)
        y1 = min(img.height, bbox[3] + pad)
        img = img.crop((x0, y0, x1, y1))

    dst = Path(dst_path)
    dst.parent.mkdir(parents=True, exist_ok=True)
    img.save(str(dst), format="PNG")
    print(f"OK {img.width}x{img.height} -> {dst}")


if __name__ == "__main__":
    if len(sys.argv) < 3:
        print("Usage: remove_bg.py <src_image> <dst_png>", file=sys.stderr)
        sys.exit(1)
    remove_bg(sys.argv[1], sys.argv[2])
