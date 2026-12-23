import 'dart:convert';

import 'package:flutter/material.dart';

import 'bridge.dart';
import 'i18n.dart';
import 'show.dart';
import 'show_fetch.dart';
import 'theme.dart' show PosterSemantics, fontGrow, pushOnce;

/// Show AI (part 28): answers come from the owner's Worker
/// (kShowWorkerBase in show_fetch.dart). No API key is asked for, stored,
/// or baked into the app. Recommendation cards are verified against the
/// bundled catalogue before they are shown.
class AiScreen extends StatefulWidget {
  const AiScreen({super.key});
  @override
  State<AiScreen> createState() => _AiState();
}

class _AiState extends State<AiScreen> {
  final box = TextEditingController();
  final scroll = ScrollController();
  final chat = <Map<String, String>>[];
  List<ShowItem> cards = [];
  bool busy = false;

  @override
  void initState() {
    super.initState();
    // Local history (28): leaving Show AI lost the whole chat.
    // Restored only if nothing sent yet; cards are re-verified per
    // question, never restored stale.
    getPref('showAiHistory').then((String? raw) {
      // A corrupt/huge pref must not be decoded whole on open
      // (40 turns x 4000 runes is the real ceiling).
      if (!mounted || raw == null || raw.isEmpty || raw.length > 262144) {
        return;
      }
      try {
        final list = jsonDecode(raw) as List<dynamic>;
        setState(() {
          // Sent before the restore landed: history goes BEFORE the
          // new messages. Dropping it here let _persist overwrite
          // the saved history with only the new exchange.
          final restored = <Map<String, String>>[
            for (final e in list.take(40))
              if (e is Map && e['text'] is String &&
                  (e['text'] as String).trim().isNotEmpty)
                {
                  // Junk roles became extra user turns at the Worker;
                  // unbounded restored text blew its 64 KB body cap.
                  'role': e['role'] == 'user' ? 'user' : 'model',
                  'text': String.fromCharCodes(
                      (e['text'] as String).runes.take(4000)),
                  if (e['err'] == '1') 'err': '1',
                }
          ];
          chat.insertAll(0, restored);
        });
        _toEnd();
      } catch (_) {}
    });
  }

  void _persist() {
    final keep = chat.length > 40 ? chat.sublist(chat.length - 40) : chat;
    setPref('showAiHistory', jsonEncode(keep));
  }

  @override
  void dispose() {
    box.dispose();
    scroll.dispose();
    super.dispose();
  }

  /// Catalogue titles matching words in the question, sent to the Worker
  /// as the only titles it may recommend, and shown as verified cards.
  Future<List<ShowItem>> _verified(String question) async {
    try {
      final cat = await ShowCatalogue.load();
      // Deduped + capped: a long question ran one catalogue search
      // per repeated word.
      final words = showNorm(question)
          .split(' ')
          .where((w) => w.length > 3)
          .toSet()
          .take(8)
          .toList();
      final seen = <String>{};
      final out = <ShowItem>[];
      for (final w in words) {
        for (final item in cat.search(w, limit: 6)) {
          if (seen.add(item.id)) out.add(item);
          if (out.length >= 6) return out;
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  Future<void> _send() async {
    final text = box.text.trim();
    if (text.isEmpty || busy) return;
    box.clear();
    // Mark busy + show the question BEFORE the catalogue wait, or a
    // second tap/submit during it starts a racing duplicate send.
    setState(() {
      chat.add({'role': 'user', 'text': text});
      busy = true;
      cards = []; // previous question's cards must not sit under this one
    });
    _toEnd();
    try {
      await _sendInner(text);
    } catch (e) {
      debugPrint('Show AI send failed: $e');
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _sendInner(String text) async {
    final verified = await _verified(text);
    if (!mounted) return;
    setState(() => cards = verified);
    String? answer;
    String? failure;
    if (workerReady) {
      try {
        // Last 20 messages only: the whole chat was re-sent (and
      // re-billed) on every send, growing without bound.
      // Failure notices are UI, not assistant turns: sending them
      // back polluted the Worker's context on the next question.
      final turns = [
        for (final m in chat)
          if (m['err'] != '1') m
      ];
      answer = await askShowAi(
          turns.length > 20 ? turns.sublist(turns.length - 20) : turns,
            verifiedTitles: [for (final v in verified) v.title],
            language: languageNames[language.value] ?? 'English');
      } catch (e) {
        debugPrint('Show AI failed: $e');
        final s = '$e';
        // Route not deployed yet (404) is not an internet problem: say
        // which one it is, catalogue cards below still work either way.
        failure = s.contains('HTTP 404')
            ? 'Show AI Worker route এখনো live হয়নি। '
                'নিচে catalogue থেকে verified title দিলাম।'
            : s.contains('TimeoutException')
                ? 'Show AI উত্তর দিতে দেরি করছে। আবার চেষ্টা করুন — '
                    'নিচে verified title রইল।'
                : s.contains('HTTP 429')
                    ? 'Show AI এখন ব্যস্ত। একটু পরে আবার চেষ্টা করুন।'
                    : 'উত্তর আনা গেল না। Internet দেখে আবার চেষ্টা করুন।';
      }
    }
    if (!mounted) return;
    setState(() {
      busy = false;
      chat.add({
        'role': 'model',
        if (answer == null) 'err': '1',
        // Cap a runaway Worker answer: it is rendered whole and
        // persisted whole on every later send.
        'text': (answer == null
                ? null
                : String.fromCharCodes(answer.runes.take(8000))) ??
            (workerReady
                ? (failure ?? 'উত্তর আনা গেল না। Internet দেখে আবার চেষ্টা করুন।')
                : 'Show AI Worker এখনো সেট হয়নি। '
                    'নিচে catalogue থেকে verified title দিলাম — '
                    'Worker চালু হলে AI উত্তরও আসবে।'),
      });
    });
    _persist();
    _toEnd();
  }

  void _toEnd() {
    // Two frames: with a builder list the first jump lands on the
    // estimated extent, the second on the real end.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // Screen can close before the frame: touching the disposed
      // controller then is a debug assert / dead jump.
      if (!mounted) return;
      if (scroll.hasClients) {
        scroll.jumpTo(scroll.position.maxScrollExtent);
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && scroll.hasClients) {
          scroll.jumpTo(scroll.position.maxScrollExtent);
        }
      });
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Show AI'), actions: [
          if (chat.isNotEmpty)
            IconButton(
              tooltip: 'Chat মুছুন',
              icon: const Icon(Icons.delete_outline),
              onPressed: busy
                  ? null
                  : () {
                      setState(() {
                        chat.clear();
                        cards = [];
                      });
                      _persist();
                    },
            ),
        ]),
        body: SafeArea(
          child: Column(children: [
            Expanded(
              // Builder, not children: a long chat rebuilt every
              // bubble (SelectableText included) on each send/scroll.
              child: ListView.builder(
                controller: scroll,
                padding: const EdgeInsets.all(12),
                itemCount: (chat.isEmpty ? 1 : chat.length) +
                    (cards.isNotEmpty ? 1 : 0),
                itemBuilder: (context, i) {
                  if (chat.isEmpty && i == 0) {
                    return const Padding(
                      padding: EdgeInsets.all(12),
                      child: Text(
                          'কী দেখবেন বুঝতে পারছেন না? Movie, series বা anime-এর '
                          'নাম/ধরন লিখুন — catalogue-এ আছে এমন title-ই সাজেস্ট করব।'),
                    );
                  }
                  if (i < chat.length) {
                    final m = chat[i];
                    return Align(
                      alignment: m['role'] == 'user'
                          ? Alignment.centerRight
                          : Alignment.centerLeft,
                      child: Card(
                          child: Padding(
                              padding: const EdgeInsets.all(12),
                              child: SelectableText(m['text'] ?? ''))),
                    );
                  }
                  return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Padding(
                          padding: EdgeInsets.fromLTRB(4, 14, 4, 8),
                          child: Text('Catalogue-এ verified',
                              style: TextStyle(fontWeight: FontWeight.w700)),
                        ),
                  SizedBox(
                    // 140 poster + 6 gap + 2 title lines: fixed 190
                    // overflowed the card column at 1.3 font.
                    height: 190 + 34 * (fontGrow(context) - 1),
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: cards.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 10),
                      itemBuilder: (_, i) {
                        final item = cards[i];
                        void open() => pushOnce(context,
                            MaterialPageRoute<void>(
                                builder: (_) => ShowDetail(item)));
                        return PosterSemantics(
                          label: '${item.title}'
                              '${item.year.isEmpty ? '' : ', ${item.year}'}',
                          onTap: open,
                          child: GestureDetector(
                          onTap: open,
                          child: SizedBox(
                            width: 104,
                            child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(14),
                                    child: item.poster.startsWith('http')
                                        ? Image.network(item.poster,
                                            width: 104,
                                            height: 140,
                                            cacheWidth: 342,
                                            fit: BoxFit.cover,
                                            errorBuilder: (_, __, ___) =>
                                                const SizedBox(
                                                    width: 104,
                                                    height: 140,
                                                    child: Icon(
                                                        Icons.movie_outlined)))
                                        : const SizedBox(
                                            width: 104,
                                            height: 140,
                                            child:
                                                Icon(Icons.movie_outlined)),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(item.title,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 12)),
                                ]),
                          ),
                          ),
                        );
                      },
                    ),
                  ),
                      ]);
                },
              ),
            ),
            if (busy) const LinearProgressIndicator(),
            if (chat.isEmpty && !busy)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 4),
                child: Wrap(spacing: 8, children: [
                  for (final q in const [
                    'ভালো anime সাজেস্ট করুন',
                    'Bangla movie দেখতে চাই',
                    'Korean drama সাজেস্ট করুন',
                  ])
                    ActionChip(
                      label: Text(q),
                      onPressed: () {
                        box.text = q;
                        _send();
                      },
                    ),
                ]),
              ),
            Padding(
              padding: const EdgeInsets.all(10),
              child: TextField(
                controller: box,
                // Worker slices a turn at 2000 chars; typing past it
                // silently lost the end of the question.
                maxLength: 2000,
                onSubmitted: (_) => _send(),
                decoration: InputDecoration(
                    hintText: 'কিছু জিজ্ঞেস করুন',
                    suffixIcon: IconButton(
                        icon: const Icon(Icons.send), onPressed: _send)),
              ),
            ),
          ]),
        ),
      );
}
