# iOS: work left

Status on 2026-12-22, after 0.4.0-beta.1 (C ABI v4). Android, Linux and Web are
rebuilt and tested; iOS is not.

## 1. The shipped xcframeworks are too old to load

`ios/bitnet_flutter_ai/Frameworks/bitnet_bridge.xcframework` and `prism_bridge.xcframework`
date from 2025-08-11 and predate ABI v2, so **on iOS every model currently
fails to load** with `BitNetLibraryLoadException` ("predates bn ABI v4").

Rebuild both, one of these ways:

**Without a Mac.** Push the branch, then run the "Native libraries" workflow
from the repository's Actions tab (`.github/workflows/native.yml`). Download
its iOS artifact and unpack it into `ios/bitnet_flutter_ai/Frameworks/`. The workflow has not
been run yet.

**On a Mac** with Xcode, cmake and ninja:

```bash
./tool/build_ios.sh          # bitnet_bridge.xcframework (static)
./tool/build_ios_prism.sh    # prism_bridge.xcframework (dynamic)
```

The scripts fetch the pinned sources themselves and print how many `bn_*`
functions each slice exports. It must be 18 for every one. Also check:

```bash
grep BN_ABI_VERSION ios/bitnet_flutter_ai/Frameworks/bitnet_bridge.xcframework/ios-arm64/Headers/bitnet_bridge.h  # 4
```

The device build uses the ARM dot product instructions, so it needs an A13 or
later (iPhone 11, SE 2). On an older iPhone the package throws a clear error
instead of crashing; check that if you have one.

## 2. Run it: simulator, then a physical device

iOS has only ever run in the **simulator**. Run the example app
(`example/`) on both:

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
