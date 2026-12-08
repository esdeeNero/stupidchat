"""Set release metadata before signing the native Mac application."""
import pathlib
import plistlib
import sys
from core import VERSION

app=pathlib.Path(sys.argv[1])
path=app/"Contents/Info.plist"
info=plistlib.loads(path.read_bytes())
if info.get("CFBundleIdentifier")!="app.tiho.privatechat":
    raise SystemExit("Unexpected application identifier")
info["CFBundleShortVersionString"]=VERSION
info["CFBundleVersion"]="17"
info["StupidChatStorage"]="native-login-keychain"
path.write_bytes(plistlib.dumps(info))
