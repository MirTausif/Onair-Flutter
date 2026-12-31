import 'dart:convert';

import 'net_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import 'bridge.dart';
import 'i18n.dart';
import 'show.dart';
import 'show_fetch.dart';
import 'theme.dart' show PosterSemantics, fontGrow, pushOnce;
import 'voice_input.dart';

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
                  (e['text'] as String).trim().isNotEmpty &&
                  // Old adult suggestions in saved history polluted
                  // later answers; never restore them into Show AI.
                  !(e['role'] != 'user' &&
                      showAiAdultText(e['text'] as String)))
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
          // Adult lane rows must never become Show AI cards/titles.
          if (!showItemAdult(item) && seen.add(item.id)) out.add(item);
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
    await _sendText(text);
  }

  Future<void> _sendText(String text) async {
    if (text.trim().isEmpty || busy) return;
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
    // Greeting is answered locally: it must never wait on (or fail
    // with) the Worker, and it invites a question, nothing more.
    if (RegExp(r'^(hi|hello|hey|হাই|হ্যালো|আসসালামু|কেমন আছো)[\s!.]*$',
            caseSensitive: false)
        .hasMatch(text.trim())) {
      if (!mounted) return;
      setState(() {
        busy = false;
        chat.add({
          'role': 'model',
          'text': tr('Hi! Ask me about a movie, series or anime — '
              'or tell me what kind of thing you want to watch.'),
        });
      });
      _persist();
      _toEnd();
      return;
    }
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
          if (m['err'] != '1' &&
              !(m['role'] == 'model' &&
                  showAiAdultText(m['text'] ?? '')))
            m
      ];
      final r = await askShowAiWithCards(
          turns.length > 20 ? turns.sublist(turns.length - 20) : turns,
            verifiedTitles: [for (final v in verified) v.title],
            language: languageNames[language.value] ?? 'English');
      answer = r.$1;
      // Seat exactly the catalogue cards behind the answer
      // (whole-catalogue evidence), not the word-match guess.
      if (r.$2.isNotEmpty && mounted) {
        setState(() => cards = r.$2.take(12).toList());
      }
      } catch (e) {
        debugPrint('Show AI failed: $e');
        final s = '$e';
        // Route not deployed yet (404) is not an internet problem: say
        // which one it is, catalogue cards below still work either way.
        failure = s.contains('HTTP 404')
            ? tr('The Show AI Worker route is not live yet. Here are verified titles from the catalogue below.')
            : s.contains('TimeoutException')
                ? tr('Show AI is taking too long to answer. Try again — verified titles are below.')
                : s.contains('HTTP 429')
                    ? tr('Show AI is busy right now. Try again in a little while.')
                    : tr('Could not get an answer. Check your internet and try again.');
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
                ? (failure ?? tr('Could not get an answer. Check your internet and try again.'))
                : tr('The Show AI Worker is not set up yet. Here are verified titles from the catalogue below — AI answers will come once the Worker is live.')),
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

  void _historySheet() {
    final firstUser = chat.firstWhere((m) => m['role'] == 'user',
        orElse: () => const {'text': ''});
    showModalBottomSheet<void>(
      context: context,
      builder: (sheet) => Padding(
        padding: const EdgeInsets.all(16),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Align(
            alignment: Alignment.centerLeft,
            child: Text('Chat history',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
          ),
          const SizedBox(height: 12),
          if (chat.isEmpty)
            Align(
                alignment: Alignment.centerLeft,
                child: Text(tr('No chats')))
          else
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(firstUser['text'] ?? '',
                  maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: Text('${chat.length} messages'),
              trailing: IconButton(
                tooltip: tr('Delete chat'),
                icon: const Icon(Icons.delete_outline),
                onPressed: busy
                    ? null
                    : () {
                        setState(() {
                          chat.clear();
                          cards = [];
                        });
                        _persist();
                        Navigator.pop(sheet);
                      },
              ),
              onTap: () => Navigator.pop(sheet),
            ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        // Old Onair AI header: title + subtitle, history and new-chat.
        appBar: AppBar(
          automaticallyImplyLeading: false,
          title: const Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Onair AI'),
                Text('Movies, series, anime, TV, actors…',
                    style: TextStyle(fontSize: 11)),
              ]),
          actions: [
            IconButton(
              tooltip: 'Chat history',
              icon: const Icon(Icons.history),
              onPressed: _historySheet,
            ),
            IconButton(
              tooltip: 'New chat',
              icon: const Icon(Icons.add),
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
          ],
        ),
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
                      child: Column(children: [
                        SizedBox(height: 40),
                        Text('Hi! I am Onair AI',
                            style: TextStyle(
                                fontSize: 20, fontWeight: FontWeight.w800)),
                        SizedBox(height: 8),
                        Text(
                            'Ask me about movies, series, anime, cartoons, TV '
                            'channels, actors, OTT platforms or how to use Onair.',
                            textAlign: TextAlign.center),
                      ]),
                    );
                  }
                  if (i < chat.length) {
                    final m = chat[i];
                    final isUser = m['role'] == 'user';
                    return Align(
                      alignment: isUser
                          ? Alignment.centerRight
                          : Alignment.centerLeft,
                      child: Column(
                        crossAxisAlignment: isUser
                            ? CrossAxisAlignment.end
                            : CrossAxisAlignment.start,
                        children: [
                          Card(
                              child: Padding(
                                  padding: const EdgeInsets.all(12),
                                  child: SelectableText(m['text'] ?? ''))),
                          Row(mainAxisSize: MainAxisSize.min, children: [
                            TextButton.icon(
                              icon: const Icon(Icons.copy, size: 14),
                              label: const Text('Copy'),
                              onPressed: () => Clipboard.setData(
                                  ClipboardData(text: m['text'] ?? '')),
                            ),
                            if (isUser)
                              TextButton.icon(
                                icon: const Icon(Icons.edit_outlined, size: 14),
                                label: const Text('Edit'),
                                onPressed: () => box.text = m['text'] ?? '',
                              )
                            else if (i == chat.length - 1 && !busy)
                              TextButton.icon(
                                icon: const Icon(Icons.refresh, size: 14),
                                label: const Text('Regenerate'),
                                onPressed: () {
                                  final lastUser = chat.lastWhere(
                                      (x) => x['role'] == 'user',
                                      orElse: () => const {'text': ''});
                                  if ((lastUser['text'] ?? '').isNotEmpty) {
                                    // Replace, not duplicate: drop the
                                    // old answer and its question first.
                                    setState(() {
                                      chat.removeLast();
                                      if (chat.isNotEmpty &&
                                          chat.last['role'] == 'user') {
                                        chat.removeLast();
                                      }
                                    });
                                    _sendText(lastUser['text']!);
                                  }
                                },
                              ),
                          ]),
                        ],
                      ),
                    );
                  }
                  return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(4, 14, 4, 8),
                          child: Text(tr('Verified in catalogue'),
                              style: const TextStyle(fontWeight: FontWeight.w700)),
                        ),
                  SizedBox(
                    // 140 poster + 6 gap + 2 title lines: fixed 190
                    // overflowed the card column at 1.3 font.
                    height: 190 + 34 * (fontGrow(context) - 1),
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      clipBehavior: Clip.none,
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
                                        ? CachedImage(item.poster,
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
            if (busy)
              const Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: EdgeInsets.fromLTRB(12, 4, 12, 4),
                  child: Card(
                    child: Padding(
                      padding:
                          EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      child: _ShowTypingDots(),
                    ),
                  ),
                ),
              ),
            if (chat.isEmpty && !busy)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 4),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      for (final q in const [
                        'Suggest a good anime to start with',
                        'Which OTT platform is best for series?',
                        'What can I do in the Onair app?',
                        'Latest movie news',
                      ])
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: ActionChip(
                            label: Text(q),
                            onPressed: () => _sendText(q),
                          ),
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
                    hintText: 'Ask about movies, series, anime…',
                    border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(999)),
                    suffixIcon: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          VoiceMicButton(controller: box),
                          IconButton.filled(
                              icon: const Icon(Icons.arrow_upward),
                              onPressed: _send),
                        ])),
              ),
            ),
          ]),
        ),
      );
}


/// Animated typing indicator while the Worker LLM answers, so the
/// wait reads as thinking, not a frozen/canned reply.
class _ShowTypingDots extends StatefulWidget {
  const _ShowTypingDots();
  @override
  State<_ShowTypingDots> createState() => _ShowTypingDotsState();
}

class _ShowTypingDotsState extends State<_ShowTypingDots>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1200))
    ..repeat();
  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: _c,
        builder: (context, _) {
          final lit = (_c.value * 3).floor() % 3;
          return Text('Thinking${'.' * (lit + 1)}',
              style: const TextStyle(fontStyle: FontStyle.italic));
        },
      );
}
