import 'dart:convert';

import 'package:bitnet_flutter_ai/bitnet_flutter_ai.dart';
import 'package:flutter_test/flutter_test.dart';

const _gb = 1024 * 1024 * 1024;

void main() {
  test('isBitNet and isTernary tell the families apart', () {
    for (final m in BitNetCatalog.all) {
      expect(m.isBitNet, m.family != 'Ternary Bonsai', reason: m.id);
      expect(m.isTernary, isTrue, reason: m.id);
    }
    expect(BitNetCatalog.defaultModel.isBitNet, isTrue);
    expect(BitNetCatalog.bitNetModels, hasLength(7));
    const other = BitNetModelInfo.custom(
      id: 'x',
      displayName: 'x',
      paramsBillion: 1,
      ggufFileName: 'x',
      ggufSizeBytes: 1,
      ggufDownloadUrl: 'x',
      quantization: BitNetQuantization.q4km,
    );
    expect(other.isBitNet || other.isTernary, isFalse);
  });

  test('catalog downloads are pinned to a commit', () {
    for (final m in BitNetCatalog.all) {
      expect(
        m.ggufDownloadUrl,
        matches(r'/resolve/[0-9a-f]{40}/'),
        reason: m.id,
      );
    }
  });

  test('a phone counts as having the RAM it is sold with', () {
    // What "3 / 4 GB" phones report, after the kernel's share.
    expect(BitNetCatalog.bitnet2B4T.fitsRam((2.75 * _gb).round()), isTrue);
    expect(
      BitNetCatalog.bitnet2B4T.fitsRamComfortably((3.6 * _gb).round()),
      isTrue,
    );
    expect(BitNetCatalog.bitnet2B4T.fitsRam(2 * _gb), isFalse);
    expect(BitNetCatalog.bitnet2B4T.fitsRamComfortably(3 * _gb), isFalse);
  });

  test('only models that fit in a browser support the web', () {
    expect(
      BitNetCatalog.all.where((m) => m.supportsWeb),
      unorderedEquals([
        BitNetCatalog.bitnet2B4T,
        BitNetCatalog.falconE_1bInstruct,
        BitNetCatalog.falconE_3bInstruct,
        BitNetCatalog.falcon3_1bInstruct,
      ]),
    );
  });

  group('custom models', () {
    test('need only the essentials', () {
      const m = BitNetModelInfo.custom(
        id: 'me/mine',
        displayName: 'Mine',
        paramsBillion: 2,
        ggufFileName: 'mine.gguf',
        ggufSizeBytes: _gb,
        ggufDownloadUrl: 'https://example.com/mine.gguf',
      );
      expect(m.isBitNet, isTrue);
      expect(m.hasPinnedHash, isFalse);
      expect(m.minimumRamBytes, greaterThan(_gb));
      expect(m.recommendedRamBytes, greaterThan(m.minimumRamBytes));
    });

    test('survive JSON', () {
      for (final m in BitNetCatalog.all) {
        final json = jsonDecode(jsonEncode(m)) as Map<String, Object?>;
        final back = BitNetModelInfo.fromJson(json);
        expect(back.toJson(), m.toJson(), reason: m.id);
        expect(back.engineBackend, m.engineBackend);
        expect(back.chatTemplate, m.chatTemplate);
      }
    });

    test('from JSON: a missing or unknown value says which', () {
      final json = BitNetCatalog.defaultModel.toJson();
      expect(
        () => BitNetModelInfo.fromJson({...json}..remove('ggufDownloadUrl')),
        throwsA(
          isFormatException.having(
            (e) => e.message,
            'message',
            contains('ggufDownloadUrl'),
          ),
        ),
      );
      expect(
        () => BitNetModelInfo.fromJson({...json, 'quantization': 'nope'}),
        throwsA(
          isFormatException.having(
            (e) => e.message,
            'message',
            contains('nope'),
          ),
        ),
      );
    });
  });
}
