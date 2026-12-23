import 'package:flutter/foundation.dart';
import 'bridge.dart';

/// 'en', 'bn' or 'ja'.
final language = ValueNotifier('en');
const languageNames = {'en': 'English', 'bn': 'বাংলা', 'ja': '日本語'};

const _words = <String, List<String>>{
  'Adult PIN locked — enter the PIN from the Adult tab': ['অ্যাডাল্ট PIN লক করা — Adult tab থেকে PIN দিন', 'Adult PINがロックされています — AdultタブからPINを入力'],
  'Not found': ['পাওয়া যায়নি', '見つかりません'],
  'Gallery photos could not be loaded': ['Gallery-র ছবি load হয়নি', 'ギャラリーの写真を読み込めませんでした'],
  'could not be loaded': ['load হয়নি', '読み込めませんでした'],
  'Reel stream not found — try again': ['Reel stream পাওয়া যায়নি — আবার চেষ্টা করুন', 'リールのストリームが見つかりません — 再試行'],
  'No pictures yet — tap the heart in the photo viewer': ['এখনো ছবি নেই — photo viewer-এ heart চাপুন', '写真はまだありません — フォトビューアでハートをタップ'],
  'No photos yet — tap the heart in a gallery': ['এখনো ছবি নেই — gallery-তে heart চাপুন', '写真はまだありません — ギャラリーでハートをタップ'],
  'No saved reels yet — tap bookmark in Wetreel': ['Saved reel নেই — Wetreel-এ bookmark চাপুন', '保存したリールはありません — Wetreelでブックマーク'],
  'Server check failed — tap Refresh': ['Server check ব্যর্থ — Refresh চাপুন', 'サーバー確認に失敗 — 更新をタップ'],
  'Stream not found on this server — try another server / Verify': ['এই server-এ stream পাওয়া যায়নি — অন্য server / Verify চেষ্টা করুন', 'このサーバーでストリームが見つかりません — 別サーバー / Verify'],
  'Stream not found — try Refresh / Verify': ['Stream পাওয়া যায়নি — Refresh / Verify চেষ্টা করুন', 'ストリームが見つかりません — 更新 / Verify'],
  'Studio not found': ['Studio পাওয়া যায়নি', 'スタジオが見つかりません'],
  'searching live…': ['live খোঁজা হচ্ছে…', 'ライブ検索中…'],
  'Loading photos…': ['ছবি load হচ্ছে…', '写真を読み込み中…'],
  'Short stream not found — try again': ['Short stream পাওয়া যায়নি — আবার চেষ্টা করুন', 'ショートのストリームが見つかりません — 再試行'],
  'Nothing matches the filter — widen the duration': ['Filter-এ কিছু নেই — duration বাড়ান', 'フィルターに一致なし — 時間を広げてください'],
  'No list loaded — try a site chip / search again': ['List load হয়নি — site chip / search আবার চেষ্টা করুন', 'リスト未読み込み — サイトチップ / 検索を再試行'],
  'stream is not available right now, try again.': ['stream এখন পাওয়া যাচ্ছে না, আবার চেষ্টা করুন।', 'ストリームは現在利用できません。再試行してください。'],
  'queue is being prepared…': ['queue তৈরি হচ্ছে…', 'キューを準備中…'],
  'SupJav needs Verify — tap Verify below, then tap the channel again.': ['SupJav-এ Verify লাগবে — নিচে Verify চাপুন, তারপর আবার channel চাপুন।', 'SupJavにはVerifyが必要です — 下のVerifyをタップして再度チャンネルをタップ。'],
  'SupJav is OFF — turn it ON in Adult sites, then Verify.': ['SupJav OFF আছে — Adult sites থেকে ON করুন, তারপর Verify করুন।', 'SupJavはOFFです — AdultサイトでONにしてVerify。'],
  'Nothing saved from this source yet': ['এই source থেকে এখনো কিছু save হয়নি', 'このソースから保存されたものはまだありません'],
  'Creators could not be loaded — open the site, Verify, then come back': ['Creators load হয়নি — site খুলে Verify করে আবার আসুন', 'クリエイターを読み込めません — サイトを開いてVerifyして戻ってください'],
  'Video stream not found — try again': ['Video stream পাওয়া যায়নি — আবার চেষ্টা করুন', '動画ストリームが見つかりません — 再試行'],
  'No saved reels — tap bookmark': ['Saved reel নেই — bookmark চাপুন', '保存したリールはありません — ブックマークをタップ'],
  'Reel could not be loaded': ['Reel load হয়নি', 'リールを読み込めませんでした'],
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
  // Settings + Community (screenshot lane A): English source,
  // Bangla only when bn is selected, Japanese when ja.
  'No new update': ['নতুন আপডেট নেই', '新しい更新はありません'],
  'A new update is available': ['নতুন আপডেট আছে', '新しい更新があります'],
  'Later': ['পরে', '後で'],
  'Download': ['ডাউনলোড', 'ダウンロード'],
  'Update check failed — internet or update server problem. This does not mean there is no new update.': ['আপডেট যাচাই করা গেল না — ইন্টারনেট বা আপডেট সার্ভারে সমস্যা। এর মানে নতুন আপডেট নেই, এমন নয়।', '更新確認に失敗しました。インターネットか更新サーバーの問題です。新しい更新がないという意味ではありません。'],
  'Delete all data?': ['সব ডেটা মুছবেন?', '全データを削除しますか？'],
  'Favorites, playlist links, tokens and theme will be deleted.': ['পছন্দের তালিকা, প্লেলিস্ট লিংক, টোকেন ও থিম মুছে যাবে।', 'お気に入り、プレイリストのリンク、トークン、テーマが削除されます。'],
  'Deleted. Close and reopen the app.': ['মুছে ফেলা হয়েছে। অ্যাপ বন্ধ করে আবার খুলুন।', '削除しました。アプリを閉じて開き直してください。'],
  'Enter PIN to clear data': ['ডেটা মুছতে PIN দিন', 'データを削除するにはPINを入力'],
  'Profile': ['প্রোফাইল', 'プロフィール'],
  'Guest': ['অতিথি', 'ゲスト'],
  'Guest · Firebase is not configured, data is saved on this phone': ['অতিথি · Firebase কনফিগার করা নেই, ডেটা এই ফোনেই সংরক্ষিত হচ্ছে', 'ゲスト · Firebase未設定のため、データはこの端末に保存されます'],
  'Not signed in': ['লগইন করা নেই', 'ログインしていません'],
  'Edit name': ['নাম সম্পাদনা করুন', '名前を編集'],
  'Sign out / switch account': ['সাইন আউট / অ্যাকাউন্ট বদলান', 'サインアウト / アカウント切替'],
  'Recently added': ['সম্প্রতি যোগ করা', '最近追加'],
  'Appearance and data': ['চেহারা ও ডেটা', '外観とデータ'],
  'High': ['উচ্চ', '高'],
  'Balanced': ['ভারসাম্য', 'バランス'],
  'Lite': ['হালকা', 'ライト'],
  'System': ['সিস্টেম', 'システム'],
  'Dark': ['গাঢ়', 'ダーク'],
  'Light': ['হালকা', 'ライト'],
  'Mono (black & white)': ['মোনো (কালো ও সাদা)', 'モノ（白黒）'],
  'FPS meter (admin only)': ['FPS মিটার (শুধু অ্যাডমিন)', 'FPSメーター（管理者のみ）'],
  'Channel layout': ['চ্যানেল লেআউট', 'チャンネルレイアウト'],
  'Grid': ['গ্রিড', 'グリッド'],
  'Data saver (no logos, cap auto quality at 480p)': ['ডেটা সেভার (লোগো নেই, অটো কোয়ালিটি সর্বোচ্চ 480p)', 'データセーバー（ロゴなし、自動画質は最大480p）'],
  'Content': ['কনটেন্ট', 'コンテンツ'],
  'Adult section is ON': ['অ্যাডাল্ট বিভাগ চালু আছে', 'アダルトセクションはオンです'],
  'Adult section is hidden everywhere': ['অ্যাডাল্ট বিভাগ সব জায়গায় লুকানো আছে', 'アダルトセクションはすべて非表示です'],
  'Enter PIN to enable 18+': ['18+ চালু করতে PIN দিন', '18+を有効にするにはPINを入力'],
  'Ticking this adds the Adult category to Categories. A 4-digit PIN is needed.': ['এটি চালু করলে ক্যাটাগরিতে অ্যাডাল্ট বিভাগ যোগ হবে। ৪ সংখ্যার PIN লাগবে।', 'オンにするとカテゴリにアダルトが追加されます。4桁のPINが必要です。'],
  'Set PIN with recovery question': ['রিকভারি প্রশ্নসহ PIN সেট করুন', '復旧質問付きでPINを設定'],
  'PIN is set · can be changed with the recovery question': ['PIN সেট আছে · রিকভারি প্রশ্ন দিয়ে বদলানো যাবে', 'PIN設定済み · 復旧質問で変更できます'],
  'Set a PIN and recovery question': ['PIN ও রিকভারি প্রশ্ন সেট করুন', 'PINと復旧質問を設定'],
  'Forgot PIN?': ['PIN ভুলে গেছেন?', 'PINを忘れましたか？'],
  'Answer the recovery question to set a new PIN': ['রিকভারি প্রশ্নের উত্তর দিয়ে নতুন PIN সেট করুন', '復旧質問に答えて新しいPINを設定'],
  'Enter current PIN': ['বর্তমান PIN দিন', '現在のPINを入力'],
  'New PIN': ['নতুন PIN', '新しいPIN'],
  'Repeat PIN': ['PIN আবার দিন', 'PINを再入力'],
  'Recovery question': ['রিকভারি প্রশ্ন', '復旧質問'],
  'Answer (case-insensitive)': ['উত্তর (বড়-ছোট হাতের অক্ষর একই)', '回答（大文字小文字は区別なし）'],
  'PIN must be at least 4 digits': ['PIN কমপক্ষে ৪ সংখ্যার হতে হবে', 'PINは4桁以上にしてください'],
  'Repeat PIN does not match': ['আবার দেওয়া PIN মেলেনি', '再入力したPINが一致しません'],
  'Enter a recovery answer': ['রিকভারি উত্তর দিন', '復旧の回答を入力してください'],
  'PIN and recovery question saved': ['PIN ও রিকভারি প্রশ্ন সংরক্ষিত হয়েছে', 'PINと復旧質問を保存しました'],
  'No PIN is set': ['PIN সেট করা নেই', 'PINは設定されていません'],
  'No recovery question is set': ['রিকভারি প্রশ্ন সেট করা নেই', '復旧質問は設定されていません'],
  'No recovery question was set for this PIN, so the PIN cannot be changed by answering. If you do not remember the PIN, the only way is Storage > Clear all local data (all local data will be deleted).': ['এই PIN-এর জন্য রিকভারি প্রশ্ন সেট করা হয়নি, তাই উত্তর দিয়ে PIN বদলানো যাবে না। PIN মনে না থাকলে Storage > Clear all local data ছাড়া উপায় নেই (সব লোকাল ডেটা মুছবে)।', 'このPINには復旧質問が設定されていないため、回答ではPINを変更できません。PINを思い出せない場合、Storage > Clear all local data しか方法がありません（ローカルデータはすべて削除されます）。'],
  'Check': ['যাচাই করুন', '確認'],
  'Answer does not match': ['উত্তর মেলেনি', '回答が一致しません'],
  'Set a new PIN': ['নতুন PIN দিন', '新しいPINを設定'],
  'New PIN saved': ['নতুন PIN সংরক্ষিত হয়েছে', '新しいPINを保存しました'],
  'What is your favorite car?': ['আপনার প্রিয় গাড়ি কোনটি?', '好きな車は何ですか？'],
  'What is your favorite toy?': ['আপনার প্রিয় খেলনা কোনটি?', '好きなおもちゃは何ですか？'],
  'What is your favorite song?': ['আপনার প্রিয় গান কোনটি?', '好きな歌は何ですか？'],
  'What is your school name?': ['আপনার স্কুলের নাম কী?', '学校名は何ですか？'],
  'What is your favorite food?': ['আপনার প্রিয় খাবার কোনটি?', '好きな食べ物は何ですか？'],
  'What is your childhood nickname?': ['ছোটবেলায় আপনার ডাকনাম কী ছিল?', '子供の頃のあだ名は何ですか？'],
  'Change / remove Adult PIN': ['অ্যাডাল্ট PIN বদলান / মুছুন', 'アダルトPINの変更 / 削除'],
  'Set Adult PIN': ['অ্যাডাল্ট PIN সেট করুন', 'アダルトPINを設定'],
  'Asked before Adult opens': ['অ্যাডাল্ট খোলার আগে চাওয়া হয়', 'アダルトを開く前に求められます'],
  'Adult websites ON/OFF': ['অ্যাডাল্ট ওয়েবসাইট চালু/বন্ধ', 'アダルトサイトのオン/オフ'],
  'Adult PIN': ['অ্যাডাল্ট PIN', 'アダルトPIN'],
  'New PIN (empty = remove)': ['নতুন PIN (খালি = মুছে ফেলুন)', '新しいPIN（空 = 削除）'],
  'Could not calculate storage': ['স্টোরেজ হিসাব করা গেল না', 'ストレージを計算できませんでした'],
  'Calculating…': ['হিসাব করা হচ্ছে…', '計算中…'],
  'App data': ['অ্যাপ ডেটা', 'アプリデータ'],
  'Refresh storage size': ['স্টোরেজের আকার রিফ্রেশ করুন', 'ストレージ容量を更新'],
  'Clear all local data': ['সব লোকাল ডেটা মুছুন', 'ローカルデータをすべて削除'],
  'App Update': ['অ্যাপ আপডেট', 'アプリ更新'],
  'Update now': ['এখন আপডেট করুন', '今すぐ更新'],
  'Admin gate: Firebase is not configured, so admin status cannot be verified. The tools below are local — nothing goes to a server.': ['অ্যাডমিন গেট: Firebase কনফিগার করা নেই, তাই অ্যাডমিন কিনা যাচাই হয় না। নিচের টুলগুলো লোকাল — সার্ভারে কিছু যায় না।', '管理者ゲート：Firebase未設定のため管理者確認はできません。以下のツールはローカルのみで、サーバーには何も送られません。'],
  'Upload update link (admins only)': ['আপডেট লিংক আপলোড (শুধু অ্যাডমিন)', '更新リンクのアップロード（管理者のみ）'],
  'The build link will be saved on this phone and copied (publishing is off)': ['বিল্ড লিংক এই ফোনে সংরক্ষিত ও কপি হবে (পাবলিশ এখন বন্ধ)', 'ビルドリンクはこの端末に保存・コピーされます（公開は現在オフ）'],
  'App statistics (admins only)': ['অ্যাপ পরিসংখ্যান (শুধু অ্যাডমিন)', 'アプリ統計（管理者のみ）'],
  'Collect mode (admins only): running (pause)': ['কালেক্ট মোড (শুধু অ্যাডমিন): চলছে (বিরতি)', '収集モード（管理者のみ）：実行中（一時停止）'],
  'Collect mode (admins only): stopped (start)': ['কালেক্ট মোড (শুধু অ্যাডমিন): বন্ধ (শুরু)', '収集モード（管理者のみ）：停止中（開始）'],
  'Admin collect — title pages are collected after Verify': ['অ্যাডমিন কালেক্ট — Verify-এর পর টাইটেল পেজ জমা হয়', '管理者収集 — Verify後にタイトルページが収集されます'],
  'Collect verify (admins only)': ['কালেক্ট Verify (শুধু অ্যাডমিন)', '収集Verify（管理者のみ）'],
  'Opens Cloudflare site Verify and the collect page': ['Cloudflare সাইট Verify ও কালেক্ট পেজ খুলবে', 'CloudflareサイトのVerifyと収集ページを開きます'],
  'Collect export (admins only)': ['কালেক্ট এক্সপোর্ট (শুধু অ্যাডমিন)', '収集エクスポート（管理者のみ）'],
  'Copies collected entries to the clipboard': ['জমা এন্ট্রি ক্লিপবোর্ডে কপি করে', '収集エントリをクリップボードにコピー'],
  'Onair\nThe first app of Mir Tausif\nGuest mode: Firebase is not configured, data stays on this phone.': ['Onair\nMir Tausif-এর প্রথম অ্যাপ\nঅতিথি মোড: Firebase কনফিগার করা নেই, ডেটা এই ফোনেই থাকে।', 'Onair\nMir Tausifの最初のアプリ\nゲストモード：Firebase未設定のため、データはこの端末に残ります。'],
  'Report a problem': ['সমস্যা জানান', '問題を報告'],
  'Channels (merged library)': ['চ্যানেল (মার্জ করা লাইব্রেরি)', 'チャンネル（統合ライブラリ）'],
  'loading': ['লোড হচ্ছে', '読み込み中'],
  'My Shows (local)': ['আমার শো (লোকাল)', 'マイショー（ローカル）'],
  'Collect entries': ['কালেক্ট এন্ট্রি', '収集エントリ'],
  'Problem reports (local)': ['সমস্যার রিপোর্ট (লোকাল)', '問題報告（ローカル）'],
  'unknown': ['জানা যায়নি', '不明'],
  'Account': ['অ্যাকাউন্ট', 'アカウント'],
  'Firebase is not configured': ['Firebase কনফিগার করা নেই', 'Firebase未設定'],
  'Copy': ['কপি করুন', 'コピー'],
  'Close': ['বন্ধ করুন', '閉じる'],
  'Collect mode started': ['কালেক্ট মোড শুরু হয়েছে', '収集モードを開始しました'],
  'Collect mode paused': ['কালেক্ট মোড বিরতি দেওয়া হয়েছে', '収集モードを一時停止しました'],
  'Collect verify needs 18+ ON and PIN unlock (from the Adult section)': ['কালেক্ট Verify-এর জন্য 18+ চালু ও PIN আনলক লাগবে (অ্যাডাল্ট বিভাগ থেকে)', '収集Verifyには18+オンとPIN解除が必要です（アダルトセクションから）'],
  'No collect entries': ['কালেক্টে কোনো এন্ট্রি নেই', '収集エントリがありません'],
  '{n} collect entries copied': ['{n}টি কালেক্ট এন্ট্রি কপি হয়েছে', '{n}件の収集エントリをコピーしました'],
  'Firebase is not configured, so the link will not be published to a server — it will only be saved on this phone and copied.': ['Firebase কনফিগার করা নেই, তাই লিংক সার্ভারে পাবলিশ হবে না — শুধু এই ফোনে সংরক্ষিত ও কপি হবে।', 'Firebase未設定のため、リンクはサーバーに公開されず、この端末に保存・コピーされるだけです。'],
  'Save + copy': ['সংরক্ষণ + কপি', '保存 + コピー'],
  'Enter a valid https link': ['সঠিক https লিংক দিন', '正しいhttpsリンクを入力してください'],
  'Update link deleted (local)': ['আপডেট লিংক মুছে ফেলা হয়েছে (লোকাল)', '更新リンクを削除しました（ローカル）'],
  'Link saved locally and copied, not published': ['লিংক লোকালে সংরক্ষিত ও কপি হয়েছে, পাবলিশ হয়নি', 'リンクをローカル保存・コピーしました。公開はされていません'],
  'Server reports are off (Firebase is not configured). The report will be saved on this phone and copied to the clipboard.': ['সার্ভার রিপোর্ট এখন বন্ধ (Firebase কনফিগার করা নেই)। রিপোর্ট এই ফোনে সংরক্ষিত ও ক্লিপবোর্ডে কপি হবে।', 'サーバー報告は現在オフです（Firebase未設定）。報告はこの端末に保存され、クリップボードにコピーされます。'],
  'What is the problem?': ['কী সমস্যা হচ্ছে?', 'どんな問題ですか？'],
  'Save report': ['রিপোর্ট সংরক্ষণ করুন', '報告を保存'],
  'Report saved on this phone and copied ({n})': ['রিপোর্ট এই ফোনে সংরক্ষিত ও কপি হয়েছে ({n}টি)', '報告をこの端末に保存・コピーしました（{n}件）'],
  'Recent members': ['সাম্প্রতিক সদস্য', '最近のメンバー'],
  'From recent messages': ['সাম্প্রতিক মেসেজ থেকে', '最近のメッセージから'],
  'Send a GIF link': ['GIF লিংক পাঠান', 'GIFリンクを送信'],
  'Send an image link': ['ছবির লিংক পাঠান', '画像リンクを送信'],
  'Send': ['পাঠান', '送信'],
  'Link is too long, give a shorter link': ['লিংক অনেক লম্বা, ছোট লিংক দিন', 'リンクが長すぎます。短いリンクを入力してください'],
  'Only GIPHY / Cloudinary links work': ['শুধু GIPHY / Cloudinary লিংক চলবে', 'GIPHY / Cloudinaryのリンクのみ使えます'],
  'Could not pick an image, try again': ['ছবি বাছা গেল না, আবার চেষ্টা করুন', '画像を選べませんでした。再試行してください'],
  'Image must be within 8 MB': ['ছবি 8 MB-এর মধ্যে হতে হবে', '画像は8MB以内にしてください'],
  'Only JPG / PNG / WebP / GIF images work': ['শুধু JPG / PNG / WebP / GIF ছবি চলবে', 'JPG / PNG / WebP / GIF画像のみ使えます'],
  'Send this image?': ['এই ছবি পাঠাবেন?', 'この画像を送信しますか？'],
  'Image preview failed': ['ছবির প্রিভিউ হলো না', '画像プレビューに失敗しました'],
  'Image upload route is not live yet. You can send an image link instead.': ['ছবি আপলোডের রুট এখনো চালু হয়নি। ছবির লিংক দিয়ে পাঠানো যাবে।', '画像アップロード経路はまだ有効ではありません。代わりに画像リンクを送信できます。'],
  'Sign in to upload images.': ['ছবি আপলোডের জন্য সাইন ইন লাগবে।', '画像をアップロードするにはサインインが必要です。'],
  'Upload limit reached. Try again later.': ['আপলোড সীমা শেষ। একটু পরে চেষ্টা করুন।', 'アップロード上限に達しました。後でもう一度お試しください。'],
  'Image upload failed. Try again.': ['ছবি আপলোড হলো না। আবার চেষ্টা করুন।', '画像アップロードに失敗しました。再試行してください。'],
  'Photo or video': ['ছবি বা ভিডিও', '写真または動画'],
  'Image link': ['ছবির লিংক', '画像リンク'],
  'Sticker': ['স্টিকার', 'スタンプ'],
  'Poll': ['পোল', '投票'],
  'GIF link': ['GIF লিংক', 'GIFリンク'],
  'Google sign-in is needed to send (Firebase is not configured yet). Message was not sent.': ['পাঠাতে Google সাইন-ইন লাগবে (Firebase এখনো কনফিগার করা নেই)। মেসেজ পাঠানো হয়নি।', '送信にはGoogleサインインが必要です（Firebase未設定）。メッセージは送信されませんでした。'],
  'Keep the message within 500 characters': ['মেসেজ 500 অক্ষরের মধ্যে রাখুন', 'メッセージは500文字以内にしてください'],
  'Message could not be sent, try again': ['মেসেজ পাঠানো গেল না, আবার চেষ্টা করুন', 'メッセージを送信できませんでした。再試行してください'],
  'Delete this message?': ['মেসেজ মুছবেন?', 'このメッセージを削除しますか？'],
  'Could not load image': ['ছবি আনা গেল না', '画像を読み込めませんでした'],
  'Voting is not available yet, vote was not counted.': ['ভোট এখন চালু নেই, ভোট গোনা হয়নি।', '投票はまだ利用できません。投票は数えられていません。'],
  'Question': ['প্রশ্ন', '質問'],
  'Add option': ['অপশন যোগ করুন', '選択肢を追加'],
  'Preview — not posted. Posting needs sign-in/admin and Firebase configuration.': ['প্রিভিউ — পোস্ট হয়নি। পোস্ট করতে সাইন-ইন/অ্যাডমিন ও Firebase কনফিগার লাগবে।', 'プレビュー — 投稿されていません。投稿にはサインイン/管理者とFirebase設定が必要です。'],
  'Add a question and at least 2 options.': ['একটি প্রশ্ন ও কমপক্ষে ২টি অপশন দিন।', '質問と2つ以上の選択肢を追加してください。'],
  'Post': ['পোস্ট', '投稿'],
  'Search GIPHY': ['GIPHY খুঁজুন', 'GIPHYを検索'],
  'Trending': ['ট্রেন্ডিং', 'トレンド'],
  'Search': ['খুঁজুন', '検索'],
  'GIF search is not available yet (Worker route is not live). GIF/sticker preview from the feed is below.': ['GIF সার্চ এখনো চালু হয়নি (Worker রুট চালু নেই)। নিচে ফিডের GIF/স্টিকার প্রিভিউ।', 'GIF検索はまだ利用できません（Worker経路未有効）。以下はフィードのGIF/スタンププレビューです。'],
  'No GIFs found.': ['কোনো GIF পাওয়া যায়নি।', 'GIFが見つかりません。'],
  'Could not send, try again': ['পাঠানো গেল না, আবার চেষ্টা করুন', '送信できませんでした。再試行してください'],
  'Announcement': ['ঘোষণা', 'お知らせ'],
  'Video': ['ভিডিও', '動画'],
  'Message deleted': ['মেসেজ মুছে ফেলা হয়েছে', 'メッセージは削除されました'],
  'Back': ['পেছনে', '戻る'],
  'Members': ['সদস্য', 'メンバー'],
  'Sign in': ['সাইন ইন', 'サインイン'],
  'Onair community': ['Onair কমিউনিটি', 'Onairコミュニティ'],
  'Onair Community': ['Onair কমিউনিটি', 'Onairコミュニティ'],
  'Sign in with Google to chat with other Onair users.': ['অন্য Onair ব্যবহারকারীদের সঙ্গে চ্যাট করতে Google দিয়ে সাইন ইন করুন।', '他のOnairユーザーとチャットするにはGoogleでサインインしてください。'],
  'Showing previously saved messages below.': ['নিচে আগের সংরক্ষিত মেসেজ দেখাচ্ছে।', '以下に以前保存されたメッセージを表示しています。'],
  'Search in chat': ['চ্যাটে খুঁজুন', 'チャット内を検索'],
  'Today': ['আজ', '今日'],
  'No messages found.': ['কোনো মেসেজ পাওয়া যায়নি।', 'メッセージが見つかりません。'],
  'No messages yet. Say hello!': ['এখনো কোনো মেসেজ নেই। হ্যালো বলুন!', 'まだメッセージがありません。挨拶しましょう！'],
  'Send image': ['ছবি পাঠান', '画像を送信'],
  'Write a message': ['মেসেজ লিখুন', 'メッセージを入力'],
  'Community is not available yet (Firebase is not configured).': ['কমিউনিটি এখনো চালু হয়নি (Firebase কনফিগার করা নেই)।', 'コミュニティはまだ利用できません（Firebase未設定）。'],
  'Loading…': ['লোড হচ্ছে…', '読み込み中…'],
  '{n} votes': ['{n}টি ভোট', '{n}票'],
  'Option {n}': ['অপশন {n}', '選択肢 {n}'],
  // Cast (old nf-cast / nf-person) — every label, bn + ja.
  'Cast': ['কাস্ট', 'キャスト'],
  'Search actors': ['অভিনেতা খুঁজুন', '俳優を検索'],
  'No people found.': ['কাউকে পাওয়া যায়নি।', '見つかりませんでした。'],
  'Could not load.': ['লোড করা যায়নি।', '読み込めませんでした。'],
  'Try again': ['আবার চেষ্টা করুন', '再試行'],
  'Showing saved cast — could not refresh. Check your internet and try again.': ['সংরক্ষিত কাস্ট দেখানো হচ্ছে — refresh হয়নি। Internet দেখে আবার চেষ্টা করুন।', '保存済みキャストを表示中 — 更新できませんでした。'],
  'Known for': ['পরিচিত', '代表作'],
  'Known Credits': ['মোট কাজ', '出演・制作数'],
  'Gender': ['লিঙ্গ', '性別'],
  'Female': ['নারী', '女性'],
  'Male': ['পুরুষ', '男性'],
  'Non-binary': ['নন-বাইনারি', 'ノンバイナリー'],
  'Born': ['জন্ম', '生年月日'],
  'Died': ['মৃত্যু', '没年月日'],
  'Birthplace': ['জন্মস্থান', '出生地'],
  'Biography': ['জীবনী', '伝記'],
  'Photos': ['ছবি', '写真'],
  'Also known as': ['অন্য নাম', '別名'],
  'Acting': ['অভিনয়', '出演'],
  'Directing': ['পরিচালনা', '監督'],
  'Writing': ['লেখা', '脚本'],
  'Production': ['প্রযোজনা', '制作'],
  'Crew': ['ক্রু', 'クルー'],
  'Sound': ['সাউন্ড', '音響'],
  'Camera': ['ক্যামেরা', '撮影'],
  'Editing': ['এডিটিং', '編集'],
  'Art': ['আর্ট', '美術'],
  'Visual Effects': ['ভিজ্যুয়াল ইফেক্টস', '視覚効果'],
  'Costume & Make-Up': ['কস্টিউম ও মেকআপ', '衣装・メイク'],
  'Lighting': ['লাইটিং', '照明'],
  'Creator': ['নির্মাতা', 'クリエイター'],
  'Show more': ['আরও দেখুন', 'もっと見る'],
  'as': ['চরিত্র', '役'],
  'episodes': ['পর্ব', 'エピソード'],
  'No works found.': ['কোনো কাজ পাওয়া যায়নি।', '作品が見つかりません。'],
  'Stars': ['স্টারস', 'スターズ'],
  'Open Stars page and videos': ['Stars পেজ ও ভিডিও খুলুন', 'Starsページと動画を開く'],
  'Website': ['ওয়েবসাইট', 'ウェブサイト'],
  'Adult is locked. Turn on “I am above 18” in Settings.': ['অ্যাডাল্ট লক করা। Settings থেকে “I am above 18” চালু করুন।', 'アダルトはロックされています。設定で「I am above 18」をオンにしてください。'],
  'Could not open the link': ['লিংক খোলা যায়নি', 'リンクを開けませんでした'],
  'Unique videos': ['আলাদা ভিডিও', '動画数'],
  'Videos on source': ['সোর্সে ভিডিও', 'ソースの動画'],
  'Age': ['বয়স', '年齢'],
  'Eyes': ['চোখ', '目'],
  'Ethnicity': ['জাতি', '民族'],
  'Weight': ['ওজন', '体重'],
  'Hair length': ['চুলের দৈর্ঘ্য', '髪の長さ'],
  'Body type': ['শরীরের ধরন', '体型'],
  'Breasts': ['বুক', 'バスト'],
  'Butt': ['নিতম্ব', 'ヒップ'],
  'Tattoos': ['ট্যাটু', 'タトゥー'],
  'Piercings': ['পিয়ার্সিং', 'ピアス'],
  'Star sign': ['রাশি', '星座'],
  'Blood type': ['রক্তের গ্রুপ', '血液型'],
  'Shoe size': ['জুতার মাপ', '靴のサイズ'],
  'Orientation': ['ঝোঁক', '指向'],
  'Career started': ['ক্যারিয়ার শুরু', '活動開始'],
  'Studios': ['স্টুডিও', 'スタジオ'],
  'Hobbies': ['শখ', '趣味'],
  'Instagram followers': ['Instagram ফলোয়ার', 'Instagramフォロワー'],
  'Yes': ['হ্যাঁ', 'はい'],
  'Watch in Onair': ['Onair-এ দেখুন', 'Onairで見る'],
  'No description available for this title.': ['এই title-এর বিবরণ নেই।', '説明がありません。'],
  'min': ['মিনিট', '分'],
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
