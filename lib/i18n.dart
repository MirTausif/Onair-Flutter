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
  'YouTube': ['ইউটিউব', 'YouTube'],
  'Community': ['কমিউনিটি', 'コミュニティ'],
  'Categories': ['ক্যাটাগরি', 'カテゴリ'],
  'Adult': ['অ্যাডাল্ট', 'アダルト'],
  'Manga': ['মাঙ্গা', 'マンガ'],
  'Language': ['ভাষা', '言語'],
  'Appearance': ['চেহারা', '外観'],
  'Theme': ['থিম', 'テーマ'],
  'Style': ['স্টাইল', 'スタイル'],
  'Color theme': ['রঙের থিম', 'カラーテーマ'],
  'Graphics': ['গ্রাফিক্স', 'グラフィックス'],
  'Channels': ['চ্যানেল', 'チャンネル'],
  'Storage': ['স্টোরেজ', 'ストレージ'],
  'App update': ['অ্যাপ আপডেট', 'アプリ更新'],
  'About': ['সম্পর্কে', '情報'],
  'I am above 18': ['আমার বয়স ১৮ বছরের বেশি', '18歳以上です'],
  'Recently watched': ['সাম্প্রতিক দেখা', '最近見たもの'],
  'Favorites': ['পছন্দের', 'お気に入り'],
  'My Shows': ['আমার শো', 'マイショー'],
  'Search channels, movies, series…': [
    'চ্যানেল, সিনেমা, সিরিজ খুঁজুন…',
    'チャンネル・映画・シリーズを検索…'
  ],
  'Clear': ['মুছুন', 'クリア'],
  'Clear history': ['ইতিহাস মুছুন', '履歴を消去'],
  'Nothing found': ['কিছু পাওয়া যায়নি', '見つかりません'],
};

String tr(String s) {
  final w = _words[s];
  if (w == null) return s;
  // Explicit cases: any unexpected value used to fall through to
  // Japanese instead of the English source string.
  return switch (language.value) {
    'bn' => w[0],
    'ja' => w[1],
    _ => s,
  };
}

Future<void> loadLanguage() async {
  // A language picked in Settings before this read lands wins:
  // the restore used to revert it (same race as theme restore).
  final before = language.value;
  try {
    final l = await getPref('lang');
    if (language.value == before && languageNames.containsKey(l)) {
      language.value = l!;
    }
  } catch (_) {
    // A failed lang read must not abort theme restore in main.dart,
    // which awaits this before applying mode/accent/style.
  }
}
