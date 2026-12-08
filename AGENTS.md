# stupidchat development

The installed Mac app has one canonical path: ~/Applications/StupidChat.app.
After building a signed Mac Catalyst app, run scripts/install_mac.py with the build product path.
Launch the canonical installed app for manual verification and updates.
Keep the bundle identifier app.tiho.privatechat so Keychain and encrypted history remain associated with the same application.
Mac signing requires Mac.entitlements, a valid Apple identity and a matching provisioning profile.
Verify Keychain initialization and encrypted storage across a restart when changing signing or storage.
Public packaging uses scripts/release.sh with Developer ID signing; keep local connection credentials and device-specific profiles private.
Authentication UI validates fields when the user presses the action button and displays the reason for invalid input.
