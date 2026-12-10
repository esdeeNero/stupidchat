#!/usr/bin/env python3
"""Build and install the separate server controller without changing the chat app."""
import pathlib,plistlib,subprocess
root=pathlib.Path(__file__).resolve().parents[1]
app=pathlib.Path.home()/'Applications/StupidChat Server.app'
mac=app/'Contents/MacOS';mac.mkdir(parents=True,exist_ok=True)
subprocess.run(['swiftc',str(root/'server/control/main.swift'),'-o',str(mac/'StupidChatServer'),'-framework','Cocoa','-swift-version','5'],check=True)
(app/'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier':'app.stupidchat.servercontrol','CFBundleName':'StupidChat Server','CFBundleExecutable':'StupidChatServer','CFBundlePackageType':'APPL','CFBundleShortVersionString':'0.1.0','NSHighResolutionCapable':True}))
subprocess.run(['codesign','--force','--sign','-',str(app)],check=True)
print(app)
