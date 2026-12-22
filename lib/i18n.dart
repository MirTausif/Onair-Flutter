import 'package:flutter/foundation.dart';
import 'bridge.dart';

/// 'en', 'bn' or 'ja'.
final language = ValueNotifier('en');
const languageNames = {'en': 'English', 'bn': 'বাংলা', 'ja': '日本語'};

const _words = <String, List<String>>{
  'Home': ['হোম', 'ホーム'],
  'Live TV': ['লাইভ টিভি', 'ライブTV'],
  'Show': ['শো', '作品'],
  'Sports': ['খেলা', 'スポーツ'],
  'Gaming Arena': ['গেমিং', 'ゲーム'],
  'Settings': ['সেটিংস', '設定'],
  'Playlist': ['প্লেলিস্ট', 'プレイリスト'],
  'Player': ['প্লেয়ার', 'プレーヤー'],
  'Channel scanner': ['চ্যানেল স্ক্যানার', 'チャンネル検査'],
  'Program guide (EPG)': ['অনুষ্ঠান সূচি (EPG)', '番組表'],
  'Subtitles': ['সাবটাইটেল', '字幕'],
};

String tr(String s) {
  final w = _words[s];
  if (w == null || language.value == 'en') return s;
  return w[language.value == 'bn' ? 0 : 1];
}

Future<void> loadLanguage() async {
  final l = await getPref('lang');
  if (languageNames.containsKey(l)) language.value = l!;
}
