# iOS: work left

Working notes for the next session on a Mac. Status on 2026-12-22, at
0.5.0-beta.1 (C ABI v4).

## 1. Where it stands

- The xcframeworks in `ios/bitnet_flutter_ai/Frameworks/` are built by the
  "Native libraries" workflow (`.github/workflows/native.yml`) for C ABI v4.
  Each slice exports 18 `bn_*` functions.
- The "iOS simulator test" workflow (`.github/workflows/ios_test.yml`) builds
  the example app with Swift Package Manager and with CocoaPods, and downloads,
  loads and chats with a model of both backends. It also checks that a release
  build for a real iPhone keeps all 18 functions of both libraries. Both passed
  on 2026-12-22 (commit 90ff327). See the Actions tab for the latest run.
- The simulator does not report available RAM, so `availableRamBytes` is null
  there. Check on a device that it is not.
- Nothing has run on a physical iPhone.

To repeat the workflow's test on a Mac, with a simulator booted:

```bash
cd example
flutter test integration_test/download_and_chat_test.dart -d <simulator id>
```

To rebuild the frameworks on a Mac with Xcode, cmake and ninja:

```bash
./tool/build_ios.sh          # bitnet_bridge.xcframework (static)
./tool/build_ios_prism.sh    # prism_bridge.xcframework (dynamic)
```

The scripts fetch the pinned sources themselves and print how many `bn_*`
functions each slice exports. It must be 18 for every one.

The device build uses the ARM dot product instructions, so it needs an A13 or
later (iPhone 11, SE 2). On an older iPhone the package throws a clear error
instead of crashing; check that if you have one.

## 2. Run it: simulator, then a physical device

Run the example app (`example/`) on both:

- [ ] A model loads (the ABI check passes) and chat works.
- [ ] **Restart:** chat a few turns, send the app to the background, kill it
      from the app switcher, reopen. The transcript is back, and the log shows
      `snapshot restored: N tokens`. The first reply's `PromptStats` shows
      almost the whole prompt reused.
- [ ] **Model switch:** load another model mid-chat. The conversation
      continues, and switching back restores that model's snapshot.
- [ ] **Clear chat** empties everything, and it stays empty after a restart.
- [ ] Extract, Summarise and Ask (RAG) still work.
- [ ] PrismML (Bonsai) model on a device. It works on Linux.
- [ ] `measureSpeed()` on a device, compared with the estimate
      (`expectedSpeed()` before it). The estimate is not calibrated for
      iPhones.

## 3. iOS-specific persistence checks

- **Background time.** iOS gives an app a few seconds after it is backgrounded.
  The snapshot is written then (`watchAppLifecycle`, on `hidden`/`paused`).
  On Linux, 38 MB (a 500-token chat) took under 50 ms. A full window is about
  300 MB, so measure it on a phone. If a reply is still being generated when
  the app is backgrounded, the snapshot waits for it to finish, and iOS may
  suspend the app first. That costs only a slow first reply next launch, not
  the chat: the text is saved after every turn. If it happens often, either
  stop the reply on `paused` or wrap the write in
  `UIApplication.beginBackgroundTask` (that needs a few lines of native code
  in the plugin).
- **Backup.** The chat text lives in `<Application Support>/bitnet_chat` and
  is meant to be in iCloud backup (it is small). The snapshot lives in
  `<Application Support>/bitnet_chat_cache`, which
  `ChatStore.platformDefault()` flags with `NSURLIsExcludedFromBackupKey`
  (`AppleDevice.excludeFromBackup`, the same helper the model cache uses).
  Check that the flag is really set on a device. For example, in Xcode:
  Devices → download the app container, or log
  `URLResourceValues.isExcludedFromBackup` for that folder.
- **Disk.** A snapshot is up to ~300 MB (BitNet 2B-4T, 77 KB per token, 4K
  context) on top of the ~1.1 GB model. `session.clear()` deletes it.

## 4. Not for iOS

The command-line chat (`bin/bitnet_chat.dart`, `tool/chat_cli.sh`) is a
desktop testing tool. It does not run on iOS.
