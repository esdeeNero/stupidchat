from pathlib import Path
from PIL import Image

root=Path(__file__).resolve().parents[1]
image=Image.open(root/"branding/stupid-y2k.png").convert("RGBA")
image=image.resize((1024,1024),Image.Resampling.LANCZOS)
image.save(root/"windows/app.ico",sizes=[(16,16),(32,32),(48,48),(64,64),(128,128),(256,256)])
image.save(root/"windows/app.icns")
image.resize((128,128),Image.Resampling.LANCZOS).save(root/"windows/icon.png")
