# iOS: work left

Status on 2026-12-03, at 0.4.0-beta.1 (C ABI v4). Everything below needs a Mac
with Xcode. Android, Linux and Web are rebuilt and tested; iOS is not.

## 1. The shipped xcframeworks are too old to load

`ios/Frameworks/bitnet_bridge.xcframework` and `prism_bridge.xcframework`
date from 2025-08-11. They predate ABI v2: neither exports `bn_abi_version`,
`bn_prompt_slot` or `bn_slot_save`. Since 0.3.0 the Dart side checks the ABI
version when it opens the library (`NativeLibrary.open`), so **on iOS every
model currently fails to load** with `BitNetLibraryLoadException` ("predates
bn ABI v4"). The same is true of the headers inside the xcframeworks.

Rebuild both:

```bash
# bitnet.cpp backend → ios/Frameworks/bitnet_bridge.xcframework (static)
# BITNET_CPP must be the classic-kernel tree that built the Android libs
# (see the header of tool/build_ios.sh), not microsoft/BitNet HEAD.
BITNET_CPP=/path/to/bitnet.cpp ./tool/build_ios.sh

# PrismML backend → ios/Frameworks/prism_bridge.xcframework (dynamic)
PRISM_LLAMA_CPP=/path/to/prism-llama.cpp ./tool/build_ios_prism.sh
```

Then check that both slices of both frameworks export the full ABI v4: 18
`bn_*` symbols, including `bn_slot_save`, `bn_slot_load` and `bn_slot_clear`:

```bash
for f in ios/Frameworks/bitnet_bridge.xcframework/*/libbitnet_bridge.a \
         ios/Frameworks/prism_bridge.xcframework/*/prism_bridge.framework/prism_bridge; do
  echo "$f"; nm -gU "$f" | grep -o '_bn_[a-z_]*' | sort -u | tr '\n' ' '; echo
done
grep BN_ABI_VERSION ios/Frameworks/bitnet_bridge.xcframework/ios-arm64/Headers/bitnet_bridge.h  # 4
```

Already done on the Linux side, so these need no edit, only checking:
- `Sources/bitnet_flutter_ai/bitnet_force_link.m` references the three new
  symbols, so the static library keeps them when the app links.
- `native/prism/prism_exports_apple.txt` exports them from the Prism
  framework.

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
- [ ] PrismML (Bonsai) model on a device. This has never been run anywhere,
      because there was no Bonsai GGUF on the Linux machine.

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
