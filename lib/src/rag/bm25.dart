import 'dart:math' as math;

import 'knowledge_source.dart';

/// Tiny, dependency-free BM25 retriever (BM25-Okapi).
///
/// Index time: tokenise each chunk, build inverse-document-frequency
/// weights and document-length statistics. Query time: tokenise the query
/// and score every indexed document with the standard Okapi formula:
///
///     score(D, Q) = Σ idf(qᵢ) · (tf(qᵢ, D) · (k1 + 1)) /
///                   (tf(qᵢ, D) + k1 · (1 - b + b · |D| / avgdl))
///
/// This is good enough for the small (≤ a few thousand chunks) on-device
/// knowledge bases shipped with a Flutter app, and it has zero runtime
/// dependencies. For larger corpora prefer a vector DB.
class Bm25Retriever {
  final double k1;
  final double b;

  /// Build the index from a list of [chunks]. The built-in tokenisation
  /// ([defaultTokenize]) splits text in any script into lowercase words;
  /// supply a custom [tokenize] function for languages written without
  /// spaces (Chinese, Japanese, Thai) or to add stemming.
  Bm25Retriever(
    List<KnowledgeChunk> chunks, {
    this.k1 = 1.5,
    this.b = 0.75,
    List<String> Function(String)? tokenize,
  }) : _tokenize = tokenize ?? defaultTokenize,
       _chunks = List.unmodifiable(chunks) {
    _build();
  }

  final List<String> Function(String) _tokenize;
  final List<KnowledgeChunk> _chunks;

  /// term -> list of (docIndex, termFrequency)
  final Map<String, List<_Posting>> _postings = {};
  late final List<int> _docLengths;
  late final double _avgDocLength;
  late final Map<String, double> _idf;

  void _build() {
    final n = _chunks.length;
    _docLengths = List<int>.filled(n, 0);
    final df = <String, int>{};

    for (var d = 0; d < n; d++) {
      final tokens = _tokenize(_chunks[d].text);
      _docLengths[d] = tokens.length;

      final tf = <String, int>{};
      for (final t in tokens) {
        tf[t] = (tf[t] ?? 0) + 1;
      }
      tf.forEach((term, freq) {
        (_postings[term] ??= <_Posting>[]).add(_Posting(d, freq));
        df[term] = (df[term] ?? 0) + 1;
      });
    }

    _avgDocLength = n == 0 ? 0 : _docLengths.fold<int>(0, (a, b) => a + b) / n;

    _idf = <String, double>{};
    df.forEach((term, dfTerm) {
      // BM25-Okapi IDF (Robertson-Sparck-Jones), capped at 0 to avoid the
      // negative weight that pure Okapi assigns to terms appearing in
      // > 50% of documents.
      final raw = math.log((n - dfTerm + 0.5) / (dfTerm + 0.5) + 1);
      _idf[term] = raw < 0 ? 0 : raw;
    });
  }

  /// Returns the top-[k] chunks ranked by BM25 score, descending.
  /// Chunks with a score of 0 are omitted.
  List<RetrievedChunk> query(String text, {int k = 4}) {
    if (_chunks.isEmpty || k <= 0) return const [];

    final qTokens = _tokenize(text);
    if (qTokens.isEmpty) return const [];

    final scores = List<double>.filled(_chunks.length, 0);
    for (final term in qTokens) {
      final postings = _postings[term];
      if (postings == null) continue;
      final idf = _idf[term] ?? 0;
      if (idf == 0) continue;
      for (final p in postings) {
        final dl = _docLengths[p.docId];
        final norm = 1 - b + b * (_avgDocLength == 0 ? 1 : dl / _avgDocLength);
        final tfPart = (p.tf * (k1 + 1)) / (p.tf + k1 * norm);
        scores[p.docId] += idf * tfPart;
      }
    }

    // Build (docId, score) pairs, drop zeros, sort by score desc.
    final ranked = <_Hit>[];
    for (var d = 0; d < scores.length; d++) {
      if (scores[d] > 0) ranked.add(_Hit(d, scores[d]));
    }
    ranked.sort((a, b) => b.score.compareTo(a.score));
    final top = ranked.take(k);
    return [for (final h in top) RetrievedChunk(_chunks[h.docId], h.score)];
  }

  /// Splits [text] into lowercase words of any script, without common
  /// English and Arabic words.
  ///
  /// Arabic words are normalised, so that a question finds a text that spells
  /// the same word differently: no vowel marks or tatweel, one form of alef
  /// (أ إ آ → ا), ة → ه, ى → ي, and no leading "the" (ال, وال, بال, ...).
  static List<String> defaultTokenize(String text) => [
    for (final m in _word.allMatches(text.toLowerCase()))
      if (_normalise(m[0]!) case final t
          when t.isNotEmpty && !_stopwords.contains(t))
        t,
  ];

  // Letters, digits and combining marks (Arabic vowels, accents); an
  // apostrophe only inside a word ("don't").
  static final RegExp _word = RegExp(
    r"[\p{L}\p{N}][\p{L}\p{N}\p{M}]*(?:'[\p{L}]+)?",
    unicode: true,
  );

  static final RegExp _arabicLetter = RegExp('[\u0620-\u064A]');
  static final RegExp _arabicMarks = RegExp(
    '[\u0610-\u061A\u0640\u064B-\u065F\u0670]',
  );
  static final RegExp _alef = RegExp('[\u0622\u0623\u0625\u0671]');
  // و / ف / ب / ك + ال, or لل, before at least two more letters.
  static final RegExp _arabicArticle = RegExp(
    '^(?:[\u0648\u0641\u0628\u0643]?\u0627\u0644|\u0644\u0644)(?=..)',
  );

  static String _normalise(String word) {
    if (!_arabicLetter.hasMatch(word)) return word;
    return word
        .replaceAll(_arabicMarks, '')
        .replaceAll(_alef, '\u0627')
        .replaceAll('\u0629', '\u0647')
        .replaceAll('\u0649', '\u064A')
        .replaceFirst(_arabicArticle, '');
  }

  /// Common English and Arabic words (Arabic ones as [_normalise] leaves
  /// them). Kept minimal so the retriever stays useful for technical text
  /// where words like "use" / "set" carry meaning.
  static const Set<String> _stopwords = {
    'a',
    'an',
    'and',
    'are',
    'as',
    'at',
    'be',
    'by',
    'for',
    'from',
    'has',
    'have',
    'in',
    'is',
    'it',
    'its',
    'of',
    'on',
    'or',
    'that',
    'the',
    'this',
    'to',
    'was',
    'were',
    'will',
    'with',
    'في',
    'من',
    'علي',
    'الي',
    'عن',
    'مع',
    'او',
    'ثم',
    'ان',
    'هو',
    'هي',
    'هذا',
    'هذه',
    'ذلك',
    'تلك',
    'ما',
    'هل',
    'لا',
    'قد',
    'كان',
    'كانت',
    'ده',
    'دي',
    'اللي',
    'ايه',
    'يا',
  };
}

class _Posting {
  final int docId;
  final int tf;
  const _Posting(this.docId, this.tf);
}

class _Hit {
  final int docId;
  final double score;
  const _Hit(this.docId, this.score);
}
