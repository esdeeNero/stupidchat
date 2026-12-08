# stupidchat development

The installed Mac app has one canonical path: ~/Applications/StupidChat.app.
After building a signed Mac Catalyst app, run scripts/install_mac.py with the build product path.
Launch the canonical installed app for manual verification and updates.
Keep the bundle identifier app.tiho.privatechat so Keychain and encrypted history remain associated with the same application.
Swift Mac Catalyst signing requires Mac.entitlements, a valid Apple identity and a matching provisioning profile.
The packaged Python desktop Mac client uses the native login Keychain and the signed StupidChatStorage=native-login-keychain metadata instead. Its bundle ID and installed path stay the same.
Verify Keychain initialization and encrypted storage across a restart when changing signing or storage.
Public packaging uses scripts/release.sh with Developer ID signing; keep local connection credentials and device-specific profiles private.
Authentication UI validates fields when the user presses the action button and displays the reason for invalid input.
