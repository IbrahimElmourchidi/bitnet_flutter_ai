import '../model/bitnet_model_info.dart' show ChatTemplateFamily;
import 'bitnet_session.dart' show ChatRole, ChatTurn;

/// The exact text the model generated for an assistant [ChatTurn], before
/// the session trimmed it for display (set by `BitNetSession`).
///
/// Templates render a past reply from this text when it is known, so the
/// next prompt tokenizes to the same tokens the model produced. The native
/// engine then reuses the whole previous reply from its KV cache instead of
/// prefilling it again. Trimming, or adding a space the model did not
/// generate, changes the tokens at the start of the reply and breaks reuse
/// from that point on.
final Expando<String> generatedText = Expando<String>('generatedText');

/// Assistant [t]'s content as the model generated it, or trimmed when that
/// is not known (a turn the session did not generate).
String _assistantText(ChatTurn t) => generatedText[t] ?? t.content.trim();

/// Resolves a model's [ChatTemplateFamily] to the concrete prompt formatter and
/// end-of-turn stop markers it was fine-tuned on.
///
/// Feeding a model the wrong template produces degenerate output (worst case a
/// runaway stream of a single token — see the BitNet 2B-4T notes in
/// [BitNetSession]), so [BitNetSession] dispatches through [kChatTemplates]
/// keyed by `model.chatTemplate` instead of hardcoding one format.
class ChatTemplateSpec {
  /// Builds the full prompt string (ending on an open assistant cue) from the
  /// running [ChatTurn] history and an optional system prompt.
  final String Function(List<ChatTurn> turns, String? systemPrompt) format;

  /// Literal strings that mark the end of an assistant turn. The native layer
  /// renders special tokens as text, so these arrive on the Dart side as plain
  /// strings and are matched by `TurnStopDetector` even when split across
  /// several BPE pieces.
  final List<String> stopMarkers;

  const ChatTemplateSpec({required this.format, required this.stopMarkers});
}

String _roleTag(ChatRole r) => switch (r) {
  ChatRole.system => 'system',
  ChatRole.user => 'user',
  ChatRole.assistant => 'assistant',
};

// ---------------------------------------------------------------------------
// BitNet b1.58 2B-4T — `Human: ` / `BITNETAssistant:` labels, with every
// COMPLETED turn terminated by the special `<|eot_id|>` token:
//   {bos}Human: {content}<|eot_id|>BITNETAssistant: {content}<|eot_id|>...
//
// CRITICAL — the turn separator must be `<|eot_id|>`, NOT a blank line. Verified
// empirically against the real 2B-4T weights via a host harness on the shipped
// GGUF (native EOS/token dump): with `\n\n` separators the model NEVER emits an
// end-of-turn token — it finishes the answer then rambles indefinitely into
// hashtag/emoji filler (runs to the token cap). With `<|eot_id|>` separators the
// model stops cleanly on `<|eot_id|>` after ~15-25 tokens with no filler. Both
// single-turn and multi-turn conversations were confirmed. This is because the
// model was fine-tuned with `<|eot_id|>` (id 128009) as the turn delimiter; the
// blank-line format is out-of-distribution and leaves the turn "open".
//
// The generation cue ends on `BITNETAssistant:` with NO trailing space. A
// trailing space is a token of its own, while the model writes its first word
// with the space attached (` Start`). With the space in the cue, the next
// turn's prompt (`BITNETAssistant: Start…`) tokenized differently from what
// was in the KV cache, so every previous reply was prefilled again. Without
// it the model generates the space itself, a past reply is rendered exactly
// as generated (see [generatedText]), and the KV cache keeps the whole reply.
// Measured on the 2B-4T GGUF, greedy, 10 questions: answers equally good, all
// stopped on `<|eot_id|>`, and JSON extraction was more accurate.
//
// The system prompt has no dedicated role: it is folded into the first Human
// turn, separated from the user's message by a blank line (that blank line is
// WITHIN a turn and is fine — only the turn DELIMITER must be `<|eot_id|>`).
//
// No `<|begin_of_text|>` literal: the engine passes addBos=true and the GGUF has
// add_bos_token=true, so llama.cpp prepends the BOS (128000). Writing one here
// would double it. `<|eot_id|>` IS written literally because it is a mid-prompt
// delimiter, not the auto-prepended BOS — llama.cpp tokenizes it as the single
// special token 128009 (parse_special=true).
// ---------------------------------------------------------------------------
String _formatBitnetLabeled(List<ChatTurn> turns, String? systemPrompt) {
  const eot = '<|eot_id|>';
  const cue = 'BITNETAssistant:';
  final buf = StringBuffer();
  final sys = systemPrompt?.trim();
  var prependedSystem = false;
  for (final t in turns) {
    switch (t.role) {
      case ChatRole.system:
        // Rare (system turns normally come via systemPrompt); treat as Human.
        buf.write('Human: ${t.content.trim()}$eot');
      case ChatRole.user:
        if (!prependedSystem && sys != null && sys.isNotEmpty) {
          buf.write('Human: $sys\n\n${t.content.trim()}$eot$cue');
          prependedSystem = true;
        } else {
          buf.write('Human: ${t.content.trim()}$eot$cue');
        }
      case ChatRole.assistant:
        // Prior assistant reply in multi-turn history — close its turn. The
        // model's own text already starts with its space; a reply the session
        // did not generate gets the conventional one.
        buf.write('${generatedText[t] ?? ' ${t.content.trim()}'}$eot');
    }
  }
  return buf.toString();
}

// ---------------------------------------------------------------------------
// Falcon3 Instruct — `<|system|>` / `<|user|>` / `<|assistant|>` tags, each on
// its own line, content newline-terminated, open `<|assistant|>\n` cue. No BOS
// literal: the engine passes addBos=true and llama.cpp adds the model's
// configured BOS (add_special) — including a literal here would double it.
// eos/turn-end token: `<|endoftext|>`.
// ---------------------------------------------------------------------------
String _formatFalconTagged(List<ChatTurn> turns, String? systemPrompt) {
  final buf = StringBuffer();
  if (systemPrompt != null && systemPrompt.trim().isNotEmpty) {
    buf.write('<|system|>\n${systemPrompt.trim()}\n');
  }
  for (final t in turns) {
    final body = t.role == ChatRole.assistant
        ? _assistantText(t)
        : t.content.trim();
    buf.write('<|${_roleTag(t.role)}|>\n$body\n');
  }
  buf.write('<|assistant|>\n');
  return buf.toString();
}

// ---------------------------------------------------------------------------
// Standard ChatML (Falcon-E) — `<|im_start|>role\n{content}<|im_end|>\n`, open
// `<|im_start|>assistant\n` cue. No BOS literal (see note above; Falcon-E's BOS
// is the unusual `>>ABSTRACT<<` special token, added by llama.cpp via
// add_special if the GGUF configures it). Turn-end `<|im_end|>`; eos
// `<|end_of_text|>` — both listed as stop markers.
// ---------------------------------------------------------------------------
String _formatChatml(List<ChatTurn> turns, String? systemPrompt) {
  final buf = StringBuffer();
  if (systemPrompt != null && systemPrompt.trim().isNotEmpty) {
    buf.write('<|im_start|>system\n${systemPrompt.trim()}<|im_end|>\n');
  }
  for (final t in turns) {
    final body = t.role == ChatRole.assistant
        ? _assistantText(t)
        : t.content.trim();
    buf.write('<|im_start|>${_roleTag(t.role)}\n$body<|im_end|>\n');
  }
  buf.write('<|im_start|>assistant\n');
  return buf.toString();
}

// ---------------------------------------------------------------------------
// Qwen3-derived ChatML (PrismML Ternary Bonsai) — identical to ChatML but the
// assistant cue prefills an empty `<think></think>` block so the (slow,
// on-device) model skips reasoning and answers directly, matching Qwen3's
// `enable_thinking=false` behaviour.
//
// Past assistant turns are rendered WITHOUT the think block, as Qwen3's own
// chat template does for every reply before the latest user message. The
// cost: the KV cache diverges right after each previous reply's
// `<|im_start|>assistant\n`, so the previous reply is prefilled again on
// the next turn. Rendering it with the empty block would keep the cache but
// feed the model a history format it was not trained on.
// ---------------------------------------------------------------------------
String _formatChatmlQwen3(List<ChatTurn> turns, String? systemPrompt) {
  final buf = StringBuffer();
  if (systemPrompt != null && systemPrompt.trim().isNotEmpty) {
    buf.write('<|im_start|>system\n${systemPrompt.trim()}<|im_end|>\n');
  }
  for (final t in turns) {
    final body = t.role == ChatRole.assistant
        ? _assistantText(t)
        : t.content.trim();
    buf.write('<|im_start|>${_roleTag(t.role)}\n$body<|im_end|>\n');
  }
  buf.write('<|im_start|>assistant\n<think>\n\n</think>\n\n');
  return buf.toString();
}

/// Concrete template + stop markers for every [ChatTemplateFamily].
const Map<ChatTemplateFamily, ChatTemplateSpec> kChatTemplates = {
  ChatTemplateFamily.bitnetLabeled: ChatTemplateSpec(
    format: _formatBitnetLabeled,
    // Assistant turns SHOULD end at the model's EOS (<|end_of_text|>), enforced
    // natively via llama_vocab_is_eog. But this GGUF ends turns with <|eot_id|>
    // while registering only <|end_of_text|> as EOS, so the native stop often
    // never fires and the model rambles on, FABRICATING the next turn — it
    // emits openers it saw in pretraining ("User:", "ANSWER:", "Assistant:")
    // even though we prompt with "Human:"/"BITNETAssistant:". Left unchecked,
    // that hallucinated tail is committed to history and poisons every later
    // turn (see BitNetSession._sanitizeReply).
    //
    // These markers are the text-level safety net. They are LINE-ANCHORED
    // (each starts with a newline, except the special tokens) so a reply that
    // merely mentions "user" or "Human:" mid-sentence is NOT truncated — only a turn-opener at the start of a fresh line/block stops
    // generation. Ordered longest-first is unnecessary (TurnStopDetector picks
    // the earliest match), but grouped by opener for readability.
    stopMarkers: [
      // Special / EOS tokens rendered as literal text by token_to_piece.
      '<|end_of_text|>',
      '<|eot_id|>',
      // The correct opener for THIS template.
      '\n\nHuman:', '\nHuman:',
      '\n\nBITNETAssistant:', '\nBITNETAssistant:',
      // Openers the model hallucinates from other chat formats it saw in
      // pretraining. Line-anchored to avoid false positives.
      '\n\nUser:', '\nUser:',
      '\n\nAssistant:', '\nAssistant:',
      '\n\nANSWER:', '\nANSWER:',
      '\n\nQuestion:', '\nQuestion:',
      '\n\nSystem:', '\nSystem:',
    ],
  ),
  ChatTemplateFamily.falconTagged: ChatTemplateSpec(
    format: _formatFalconTagged,
    stopMarkers: ['<|endoftext|>'],
  ),
  ChatTemplateFamily.chatml: ChatTemplateSpec(
    format: _formatChatml,
    stopMarkers: ['<|im_end|>', '<|end_of_text|>'],
  ),
  ChatTemplateFamily.chatmlQwen3: ChatTemplateSpec(
    format: _formatChatmlQwen3,
    stopMarkers: ['<|im_end|>'],
  ),
};

/// Convenience accessor: the [ChatTemplateSpec] for [family].
ChatTemplateSpec chatTemplateFor(ChatTemplateFamily family) =>
    kChatTemplates[family]!;
