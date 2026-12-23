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
  // Login (shell.dart) + profile login dialogs (settings.dart).
  // English is the source string: English mode must never show
  // Bangla/Banglish UI text.
  'Welcome to Onair': ['Onair-এ স্বাগতম', 'Onairへようこそ'],
  'Live TV, movies, series and much more — all in one app.': [
    'লাইভ টিভি, সিনেমা, সিরিজ আর আরও অনেক কিছু — এক অ্যাপেই।',
    'ライブTV、映画、シリーズなど、すべて1つのアプリで。'
  ],
  'Continue with Google': ['Google দিয়ে চালিয়ে যান', 'Googleで続ける'],
  'Continue as guest': ['অতিথি হিসেবে চালিয়ে যান', 'ゲストとして続ける'],
  'As a guest, everything works without login. Favorites, playlists '
          'and My Shows are saved on this phone only — they will not '
          'sync to another phone, because Firebase is not configured yet.':
      [
    'অতিথি হিসেবে লগইন ছাড়াই সব চলবে। পছন্দের তালিকা, প্লেলিস্ট আর '
        'আমার শো শুধু এই ফোনেই সংরক্ষিত থাকবে — অন্য ফোনে সিঙ্ক হবে না, '
        'কারণ এখনো Firebase কনফিগার করা হয়নি।',
    'ゲストのまま、ログインなしで全て使えます。お気に入り、プレイリスト、'
        'マイショーはこの端末にのみ保存され、Firebaseが未設定のため'
        '他の端末とは同期されません。'
  ],
  'Google login is not available yet': [
    'Google লগইন এখনো চালু হয়নি',
    'Googleログインはまだ利用できません'
  ],
  'Firebase is not configured in this build, so Google login is not '
          'available. Continue as a guest — favorites, playlists and '
          'My Shows will be saved on this phone. Google login will '
          'work once Firebase is configured.':
      [
    'এই বিল্ডে Firebase কনফিগার করা নেই, তাই Google দিয়ে লগইন করা '
        'যাবে না। অতিথি হিসেবে চালিয়ে যান — পছন্দের তালিকা, প্লেলিস্ট '
        'আর আমার শো এই ফোনেই সংরক্ষিত থাকবে। Firebase কনফিগার হলে '
        'Google লগইন চালু হবে।',
    'このビルドではFirebaseが未設定のため、Googleログインは使えません。'
        'ゲストとして続けてください。お気に入り、プレイリスト、マイショーは'
        'この端末に保存されます。Firebaseが設定されればGoogleログインが'
        '使えるようになります。'
  ],
  'Firebase is not configured in this build, so Google login is not '
          'available. Stay in guest mode — your data is being saved '
          'on this phone. Google login will work once Firebase is '
          'configured.':
      [
    'এই বিল্ডে Firebase কনফিগার করা নেই, তাই Google দিয়ে লগইন করা '
        'যাবে না। অতিথি মোডেই থাকুন — আপনার ডেটা এই ফোনেই সংরক্ষিত '
        'হচ্ছে। Firebase কনফিগার হলে Google লগইন চালু হবে।',
    'このビルドではFirebaseが未設定のため、Googleログインは使えません。'
        'ゲストモードのままお使いください。データはこの端末に保存されて'
        'います。Firebaseが設定されればGoogleログインが使えるように'
        'なります。'
  ],
  'Got it': ['বুঝলাম', 'わかりました'],
  'Sign out / switch account?': [
    'সাইন আউট / অ্যাকাউন্ট বদলাবেন?',
    'サインアウト / アカウントを切り替えますか？'
  ],
  'You will return to the login screen. Favorites, playlists and '
          'My Shows will stay on this phone and will not be deleted.':
      [
    'লগইন স্ক্রিনে ফিরে যাবেন। পছন্দের তালিকা, প্লেলিস্ট আর আমার শো '
        'এই ফোনেই থাকবে, মুছে যাবে না।',
    'ログイン画面に戻ります。お気に入り、プレイリスト、マイショーは'
        'この端末に残り、削除されません。'
  ],
  'No': ['না', 'いいえ'],
  'Sign out': ['সাইন আউট', 'サインアウト'],
  'Profile name': ['প্রোফাইলের নাম', 'プロフィール名'],
  'Name (saved on this phone)': [
    'নাম (এই ফোনেই সংরক্ষিত হবে)',
    '名前（この端末に保存されます）'
  ],
  // My Shows (shows.dart).
  'Search my shows': ['আমার শো খুঁজুন', 'マイショーを検索'],
  'Import shows (JSON)': ['শো ইমপোর্ট করুন (JSON)', 'ショーをインポート (JSON)'],
  'List': ['তালিকা', 'リスト'],
  'Tiers': ['টিয়ার', 'ティア'],
  'Stats': ['পরিসংখ্যান', '統計'],
  'All': ['সব', 'すべて'],
  'Rated': ['রেটিং দেওয়া', '評価済み'],
  'Waiting': ['অপেক্ষমাণ', '未評価'],
  'Wait': ['অপেক্ষা', '未評価'],
  '{n} shows · {r} rated': ['{n}টি শো · {r}টি রেটিং দেওয়া', '{n}作品 · {r}評価済み'],
  'Sync off — no login needed. Your list, tiers and stats are saved '
          'on this phone; sync will start once Firebase is enabled.':
      [
    'সিঙ্ক বন্ধ — লগইন লাগবে না। আপনার তালিকা, টিয়ার আর পরিসংখ্যান '
        'এই ফোনেই সংরক্ষিত হচ্ছে; Firebase চালু হলে সিঙ্ক হবে।',
    '同期オフ — ログインは不要です。リスト、ティア、統計はこの端末に'
        '保存されています。Firebaseが有効になると同期が始まります。'
  ],
  'Retry': ['আবার চেষ্টা করুন', '再試行'],
  'No shows yet': ['এখনো কোনো শো নেই', 'まだショーがありません'],
  'Add shows you have watched and rate them — List, Tiers and Stats '
          'will appear here.':
      [
    'নিজের দেখা শো যোগ করুন, রেটিং দিন — তালিকা, টিয়ার আর '
        'পরিসংখ্যান এখানেই দেখাবে।',
    '見たショーを追加して評価しましょう。リスト、ティア、統計が'
        'ここに表示されます。'
  ],
  'Add show': ['শো যোগ করুন', 'ショーを追加'],
  'Edit show': ['শো সম্পাদনা করুন', 'ショーを編集'],
  'Nothing in this search/filter': [
    'এই সার্চ/ফিল্টারে কিছু নেই',
    'この検索/フィルターには何もありません'
  ],
  'Not found in the catalogue': [
    'ক্যাটালগে পাওয়া যায়নি',
    'カタログに見つかりません'
  ],
  'Catalogue could not be loaded': [
    'ক্যাটালগ লোড হয়নি',
    'カタログを読み込めませんでした'
  ],
  'Name': ['নাম', '名前'],
  'Rating 0-10': ['রেটিং 0-10', '評価 0-10'],
  'Poster URL (optional)': ['পোস্টার URL (ঐচ্ছিক)', 'ポスターURL（任意）'],
  'Series': ['সিরিজ', 'シリーズ'],
  'Movie': ['সিনেমা', '映画'],
  'Delete': ['মুছুন', '削除'],
  'Save': ['সংরক্ষণ করুন', '保存'],
  'Cancel': ['বাতিল', 'キャンセル'],
  'Delete "{t}"?': ['"{t}" মুছবেন?', '「{t}」を削除しますか？'],
  'Rating must be a number (0-10)': [
    'রেটিং সংখ্যা হতে হবে (0-10)',
    '評価は数値で入力してください (0-10)'
  ],
  'Import shows': ['শো ইমপোর্ট করুন', 'ショーをインポート'],
  'Paste a JSON list — [{"t":"Name","r":9.5}]': [
    'JSON তালিকা পেস্ট করুন — [{"t":"Name","r":9.5}]',
    'JSONリストを貼り付け — [{"t":"Name","r":9.5}]'
  ],
  'Import': ['ইমপোর্ট', 'インポート'],
  'Import done — {n} shows now': [
    'ইমপোর্ট শেষ — এখন {n}টি শো',
    'インポート完了 — 現在{n}作品'
  ],
  'Could not read that JSON — nothing changed': [
    'JSON পড়া গেল না, কিছু বদলায়নি',
    'JSONを読み取れませんでした。何も変更されていません'
  ],
  'Total': ['মোট', '合計'],
  'Average': ['গড়', '平均'],
  'Rated %': ['রেটিং দেওয়া %', '評価済み %'],
  'Median': ['মধ্যমা', '中央値'],
  'Highest': ['সর্বোচ্চ', '最高'],
  'Lowest': ['সর্বনিম্ন', '最低'],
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
