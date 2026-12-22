import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'bridge.dart';
import 'i18n.dart';

/// Onair AI: a movie, series and app helper using the owner's Gemini key.
class AiScreen extends StatefulWidget {
  const AiScreen({super.key});
  @override
  State<AiScreen> createState() => _AiState();
}

class _AiState extends State<AiScreen> {
  final box = TextEditingController();
  final chat = <Map<String, dynamic>>[];
  String key = '';
  bool busy = false, ready = false;

  @override
  void initState() {
    super.initState();
    getPref('geminiKey').then((k) {
      if (mounted) {
        setState(() {
          key = k ?? '';
          ready = true;
        });
      }
    });
  }

  @override
  void dispose() {
    box.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = box.text.trim();
    if (text.isEmpty || busy || !ready) return;
    box.clear();
    if (key.isEmpty) {
      await setPref('geminiKey', text);
      setState(() => key = text);
      return;
    }
    setState(() {
      chat.add({'role': 'user', 'parts': [{'text': text}]});
      busy = true;
    });
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    String? answer;
    try {
      final req = await client.postUrl(Uri.parse(
          'https://generativelanguage.googleapis.com/v1beta/models/gemini-flash-latest:generateContent'));
      req.headers.set('x-goog-api-key', key);
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode({
        'system_instruction': {
          'parts': [
            {'text': 'You are Onair AI. Help with movies, series, anime, TV, actors and the Onair app. Answer briefly in ${languageNames[language.value]}.'}
          ]
        },
        'contents': chat,
      })));
      final res = await req.close().timeout(const Duration(seconds: 40));
      final body = await res.transform(utf8.decoder).join();
      if (res.statusCode == 200) {
        answer = jsonDecode(body)['candidates'][0]['content']['parts'][0]['text'];
      }
    } catch (e) {
      debugPrint('AI failed: $e');
    } finally {
      client.close();
    }
    if (!mounted) return;
    setState(() {
      busy = false;
      if (answer == null) {
        box.text = chat.removeLast()['parts'][0]['text'];
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('উত্তর আনা গেল না। Internet বা key দেখুন।')));
      } else {
        chat.add({'role': 'model', 'parts': [{'text': answer}]});
      }
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Onair AI'), actions: [
          IconButton(
              tooltip: 'API key বদলান',
              icon: const Icon(Icons.key),
              onPressed: () => setState(() => key = '')),
        ]),
        body: SafeArea(
          child: Column(children: [
            Expanded(
              child: ListView(padding: const EdgeInsets.all(12), children: [
                for (final m in chat)
                  Align(
                    alignment: m['role'] == 'user'
                        ? Alignment.centerRight
                        : Alignment.centerLeft,
                    child: Card(
                        child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: SelectableText('${m['parts'][0]['text']}'))),
                  ),
              ]),
            ),
            if (busy) const LinearProgressIndicator(),
            Padding(
              padding: const EdgeInsets.all(10),
              child: TextField(
                controller: box,
                obscureText: ready && key.isEmpty,
                onSubmitted: (_) => _send(),
                decoration: InputDecoration(
                    hintText: ready && key.isEmpty
                        ? 'আগে Gemini API key দিন'
                        : 'কিছু জিজ্ঞেস করুন',
                    suffixIcon: IconButton(
                        icon: const Icon(Icons.send), onPressed: _send)),
              ),
            ),
          ]),
        ),
      );
}
