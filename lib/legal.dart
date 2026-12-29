import 'package:flutter/material.dart';
import 'i18n.dart';

/// Contact address shown in both documents. Change it here only.
const supportEmail = 'onair.app.support@gmail.com';

const _privacyEn = '''
Last updated: 30 December 2026

1. What Onair is
Onair is a media discovery, browser and player app. Movies, series, anime, live channels, manga, images and other media shown in Onair generally come from third-party websites and services. Onair may index or cache catalogue information such as titles, descriptions, posters, episode information and source links on its servers so search and playback can work quickly. Indexing or caching information does not mean Onair owns the underlying content.

2. Information we process
• Google sign-in: if you sign in, we process your name, email address, profile photo and account identifier.
• Community: messages, images, reactions, reports and profile information you submit. If a message is deleted, a copy may be retained for administrators for safety and moderation.
• App usage: a random installation identifier, session count, first/last use time and, where recorded, approximate usage duration.
• Adult-content lock: a salted hash of your PIN, your recovery question and a salted hash of its answer. We do not store the plain PIN.
• AI, subtitles and manga translation: text, prompts, subtitle lines or images you submit may pass through Onair servers to AI or translation providers so the requested feature can work.
• Security and abuse prevention: our servers may use your IP address, or a value derived from it, to apply rate limits and prevent misuse.
• On your device: playlists, favourites, settings, history, downloads and similar preferences are generally stored locally unless a feature clearly syncs them to your account.

3. Where information is processed
Account, community and related records may be processed using Google Firebase. Onair servers and caches may run on Cloudflare. Community images may be stored or delivered through Cloudinary. AI and translation requests may be processed by the providers used for those features.

4. Third-party websites and services
When you open, search or play third-party content, that website or service may receive your IP address, device/browser information and request details, and may use cookies or similar technologies under its own privacy policy. Onair does not control third-party websites, streams, advertisements, availability or data practices.

5. How information is used
Information is used to provide sign-in, community, search, playback, translation and AI features; maintain security; prevent abuse; moderate Community; diagnose failures; and improve reliability. We do not sell personal data.

6. Deleting your account and data
You can use “Delete account” in your Community profile. This is designed to delete your Onair account, Community messages and specified account records. Some material may remain where it is not controlled by that deletion flow, such as uploaded images, pinned content, votes, reports, backups or records we must retain for safety or legal reasons. Contact us to request help with remaining data. Local data can also be removed through the app's storage controls or by clearing the app's data in Android settings.

7. Children and adult content
Adult sections are intended only for people who are legally adults in their location. Parents and guardians should supervise children's use of the app and device.

8. Changes and contact
We may update this policy when Onair's features or data practices change. The date above shows the latest version.

Privacy questions or data requests: $supportEmail
''';

const _privacyBn = '''
সর্বশেষ আপডেট: ৩০ ডিসেম্বর ২০২৬

১. Onair কী
Onair একটি media discovery, browser ও player app। এখানে দেখানো movie, series, anime, live channel, manga, ছবি ও অন্যান্য media সাধারণত third-party website ও service থেকে আসে। দ্রুত search ও playback-এর জন্য title, বিবরণ, poster, episode তথ্য ও source link-এর মতো catalogue তথ্য Onair server-এ index বা cache করা হতে পারে। Index/cache করা মানেই মূল content-এর মালিক Onair নয়।

২. আমরা যেসব তথ্য process করি
• Google sign-in: sign in করলে নাম, email, profile photo ও account identifier।
• Community: আপনার পাঠানো message, ছবি, reaction, report ও profile তথ্য। Message মুছলেও safety ও moderation-এর জন্য admin-দের কাছে একটি copy থাকতে পারে।
• App usage: random installation ID, session সংখ্যা, প্রথম/শেষ ব্যবহারের সময় এবং যেখানে recorded হয়, আনুমানিক ব্যবহারের সময়কাল।
• Adult-content lock: PIN-এর salted hash, recovery question ও উত্তরের salted hash। আসল PIN সংরক্ষণ করা হয় না।
• AI, subtitle ও manga translation: আপনার দেওয়া text, prompt, subtitle line বা ছবি feature চালানোর জন্য Onair server হয়ে AI/translation provider-এর কাছে যেতে পারে।
• Security ও abuse prevention: rate limit ও অপব্যবহার ঠেকাতে server আপনার IP address বা তা থেকে তৈরি মান ব্যবহার করতে পারে।
• আপনার device-এ: playlist, favourite, settings, history, download ও একই ধরনের preference সাধারণত local-এ থাকে, যদি না কোনো feature স্পষ্টভাবে account-এ sync করে।

৩. তথ্য কোথায় process হয়
Account, Community ও সংশ্লিষ্ট record Google Firebase-এ process হতে পারে। Onair server ও cache Cloudflare-এ চলতে পারে। Community ছবি Cloudinary দিয়ে সংরক্ষণ বা deliver হতে পারে। AI ও translation request সংশ্লিষ্ট provider process করতে পারে।

৪. Third-party website ও service
Third-party content খুললে, search করলে বা play করলে সেই website/service আপনার IP address, device/browser তথ্য ও request-এর বিবরণ পেতে পারে এবং নিজের privacy policy অনুযায়ী cookie বা একই ধরনের প্রযুক্তি ব্যবহার করতে পারে। Third-party website, stream, বিজ্ঞাপন, availability বা data practice Onair নিয়ন্ত্রণ করে না।

৫. তথ্য কীভাবে ব্যবহার হয়
Sign-in, Community, search, playback, translation ও AI feature দেওয়া; security বজায় রাখা; অপব্যবহার ঠেকানো; Community moderation; সমস্যা নির্ণয় এবং নির্ভরযোগ্যতা বাড়াতে তথ্য ব্যবহার হয়। আমরা personal data বিক্রি করি না।

৬. Account ও data মোছা
Community profile-এর “Delete account” ব্যবহার করা যাবে। এটি Onair account, Community message ও নির্দিষ্ট account record মোছার জন্য তৈরি। Upload করা ছবি, pinned content, vote, report, backup অথবা safety/legal কারণে রাখা record থেকে যেতে পারে। বাকি data-র জন্য আমাদের সঙ্গে যোগাযোগ করুন। App-এর storage control বা Android settings থেকে app data clear করেও local data মোছা যায়।

৭. শিশু ও adult content
Adult section শুধু নিজের এলাকার আইনে প্রাপ্তবয়স্কদের জন্য। শিশুদের app ও device ব্যবহারে অভিভাবকের নজরদারি থাকা উচিত।

৮. পরিবর্তন ও যোগাযোগ
Feature বা data practice বদলালে এই policy update করা হতে পারে। উপরের তারিখই সর্বশেষ version বোঝায়।

Privacy বা data সংক্রান্ত অনুরোধ: $supportEmail
''';

const _privacyJa = '''
最終更新日：2026年12月30日

1. Onairについて
Onairはメディア検索・ブラウザ・プレーヤーアプリです。映画、シリーズ、アニメ、ライブチャンネル、漫画、画像などは、通常サードパーティのウェブサイトやサービスから提供されます。検索と再生を高速化するため、タイトル、説明、ポスター、エピソード情報、ソースリンクなどのカタログ情報をOnairのサーバーでインデックスまたはキャッシュする場合があります。これによりOnairがコンテンツの所有者になるわけではありません。

2. 処理する情報
• Googleログイン：氏名、メールアドレス、プロフィール写真、アカウント識別子。
• コミュニティ：投稿したメッセージ、画像、リアクション、報告、プロフィール情報。削除されたメッセージは、安全管理とモデレーションのため管理者向けに保持される場合があります。
• 利用状況：ランダムなインストールID、セッション数、初回・最終利用時刻、記録される場合はおおよその利用時間。
• 成人向けロック：PINのソルト付きハッシュ、復旧質問、その回答のソルト付きハッシュ。平文のPINは保存しません。
• AI・字幕・漫画翻訳：送信したテキスト、プロンプト、字幕、画像が、機能提供のためOnairサーバーを経由してAI・翻訳事業者へ送られる場合があります。
• セキュリティ：レート制限と不正利用防止のため、IPアドレスまたはそこから生成した値を使用する場合があります。
• 端末内：プレイリスト、お気に入り、設定、履歴、ダウンロードなどは、明示的に同期される機能を除き、通常端末内に保存されます。

3. 処理場所
アカウントやコミュニティの記録はGoogle Firebaseで処理される場合があります。OnairのサーバーとキャッシュはCloudflare上で動作する場合があります。コミュニティ画像はCloudinaryで保存・配信される場合があります。

4. サードパーティ
サードパーティのコンテンツを開く、検索する、再生すると、その事業者がIPアドレス、端末・ブラウザ情報、リクエスト詳細を受け取り、独自のポリシーに基づきCookie等を使用する場合があります。Onairはサードパーティのサイト、配信、広告、可用性、データ取扱いを管理しません。

5. 利用目的
ログイン、コミュニティ、検索、再生、翻訳、AI機能の提供、セキュリティ、不正利用防止、モデレーション、障害診断、信頼性向上のために使用します。個人データを販売しません。

6. アカウントとデータの削除
コミュニティプロフィールの「Delete account」から、Onairアカウント、コミュニティメッセージ、指定されたアカウント記録の削除を申請できます。アップロード画像、固定投稿、投票、報告、バックアップ、安全・法的理由で保持する記録が残る場合があります。残りのデータについてはお問い合わせください。

7. 子どもと成人向けコンテンツ
成人向けセクションは、所在地の法律で成人とされる方のみを対象としています。

8. 変更と連絡先
機能やデータ取扱いが変わる場合、このポリシーを更新することがあります。

プライバシー・データに関する連絡先：$supportEmail
''';

const _termsEn = '''
Last updated: 30 December 2026

1. The service
Onair is a third-party media discovery, browser and player application. It helps users find and play or open content made available by external websites and services, including movies, series, anime, live channels, manga, images, subtitles and related metadata. Onair may maintain an index or cache of titles, descriptions, posters, episode information and source links to make search and playback faster.

2. Third-party content and copyright
Onair does not claim ownership of third-party channels, videos, manga, images, websites or other copyrighted material merely because they can be discovered, indexed, cached, linked to or played through the app. All rights in third-party content remain with their respective owners. Availability, quality, legality, licensing and continued access are controlled by the external source and may change or end without notice.

You must only access, add, upload, download or share content when you have the right to do so and when doing so is lawful where you are. You are responsible for playlists, links, files and other material you add. Onair does not authorise copyright infringement or the bypassing of paywalls, access controls, DRM or other technical restrictions.

3. Copyright complaints and removal requests
If you are a rights holder or authorised representative and believe material indexed or linked through Onair infringes your rights, contact $supportEmail with enough information to identify the work, the specific Onair listing or link, your contact details and the basis of your claim. We may remove or disable access to listings or links and may restrict repeat infringers where appropriate. Removing an Onair listing does not remove material from the third-party source.

4. Accounts and Community
You are responsible for activity under your account and for content you post. Do not post or share abuse, harassment, threats, spam, scams, illegal material, obscene material where prohibited, or content that exploits or harms children. Child sexual abuse material and any sexual content involving minors are strictly prohibited and may be reported to the appropriate authorities.

We may remove content, limit features, suspend or block accounts, and retain moderation records where reasonably necessary for safety, abuse prevention or legal compliance.

5. Adult content
Adult sections are only for users who are legally adults in their location and who may lawfully access such material there. You are responsible for complying with local law and for preventing minors from using your device or account to access adult content.

6. Acceptable use
Do not misuse Onair, interfere with its servers, evade rate limits or security controls, scrape or overload the service, impersonate others, distribute malware, or use the app to violate another person's rights or any applicable law.

7. Availability and disclaimer
Onair is provided “as is” and “as available”. We do not promise that every title, channel, website, stream, subtitle, AI answer or other service will be accurate, lawful, uninterrupted or always available. Third-party sources may be slow, unavailable, changed or removed. To the extent permitted by law, Onair is not responsible for third-party content, websites, advertisements, downloads or services.

8. Changes and contact
We may update these Terms when the service changes. Continued use after an update means you accept the updated Terms.

Questions, complaints or content-removal requests: $supportEmail
''';

const _termsBn = '''
সর্বশেষ আপডেট: ৩০ ডিসেম্বর ২০২৬

১. Service
Onair একটি third-party media discovery, browser ও player application। বাইরের website ও service-এর দেওয়া movie, series, anime, live channel, manga, ছবি, subtitle ও সংশ্লিষ্ট metadata খুঁজে play বা open করতে এটি সাহায্য করে। দ্রুত search ও playback-এর জন্য title, বিবরণ, poster, episode তথ্য ও source link-এর index/cache Onair রাখতে পারে।

২. Third-party content ও copyright
কোনো channel, video, manga, ছবি, website বা অন্য copyrighted material Onair দিয়ে খুঁজে পাওয়া, index/cache করা, link করা বা play করা যায় বলেই Onair তার মালিকানা দাবি করে না। Third-party content-এর সব অধিকার সংশ্লিষ্ট মালিকের। Availability, quality, বৈধতা, licensing ও access বাইরের source নিয়ন্ত্রণ করে এবং notice ছাড়াই বদলাতে বা বন্ধ হতে পারে।

যে content access, add, upload, download বা share করার অধিকার আপনার আছে এবং নিজের এলাকায় যা বৈধ, শুধু সেটাই ব্যবহার করবেন। নিজের যোগ করা playlist, link, file ও অন্য material-এর দায় আপনার। Onair copyright infringement অথবা paywall, access control, DRM বা অন্য technical restriction bypass করার অনুমতি দেয় না।

৩. Copyright অভিযোগ ও removal request
আপনি rights holder বা authorised representative হলে এবং Onair-এ index/link করা material আপনার অধিকার লঙ্ঘন করছে মনে করলে $supportEmail-এ যোগাযোগ করুন। কাজটি, নির্দিষ্ট Onair listing/link, আপনার contact details ও দাবির ভিত্তি শনাক্ত করার মতো তথ্য দিন। প্রয়োজনে listing/link remove বা disable করা এবং repeat infringer-এর access সীমিত করা হতে পারে। Onair listing সরালে third-party source থেকে material মুছে যায় না।

৪. Account ও Community
নিজের account-এর activity ও post করা content-এর দায় আপনার। গালি, হয়রানি, হুমকি, spam, scam, বেআইনি material, নিষিদ্ধ অশ্লীল material অথবা শিশুদের শোষণ/ক্ষতি করে এমন content দেওয়া যাবে না। Child sexual abuse material এবং অপ্রাপ্তবয়স্কদের নিয়ে যেকোনো sexual content সম্পূর্ণ নিষিদ্ধ এবং উপযুক্ত কর্তৃপক্ষকে জানানো হতে পারে।

Safety, abuse prevention বা legal compliance-এর জন্য যুক্তিসঙ্গতভাবে দরকার হলে content remove, feature সীমিত, account suspend/block এবং moderation record সংরক্ষণ করা হতে পারে।

৫. Adult content
Adult section শুধু নিজের এলাকার আইনে প্রাপ্তবয়স্ক এবং সেখানে বৈধভাবে এমন material access করতে পারেন এমন user-এর জন্য। স্থানীয় আইন মানা এবং অপ্রাপ্তবয়স্করা যেন আপনার device/account দিয়ে adult content access করতে না পারে, তা নিশ্চিত করার দায় আপনার।

৬. গ্রহণযোগ্য ব্যবহার
Onair-এর অপব্যবহার, server-এ হস্তক্ষেপ, rate limit/security control এড়ানো, service scrape/overload করা, অন্যের পরিচয় ধারণ, malware ছড়ানো অথবা অন্যের অধিকার বা প্রযোজ্য আইন লঙ্ঘনে app ব্যবহার করা যাবে না।

৭. Availability ও disclaimer
Onair “as is” ও “as available” ভিত্তিতে দেওয়া হয়। প্রতিটি title, channel, website, stream, subtitle, AI answer বা অন্য service সঠিক, বৈধ, নিরবচ্ছিন্ন বা সবসময় available থাকবে এমন নিশ্চয়তা নেই। Third-party source ধীর, unavailable, পরিবর্তিত বা remove হতে পারে। আইন যতটা অনুমতি দেয়, third-party content, website, বিজ্ঞাপন, download বা service-এর জন্য Onair দায়ী নয়।

৮. পরিবর্তন ও যোগাযোগ
Service বদলালে এই Terms update করা হতে পারে। Update-এর পর ব্যবহার চালিয়ে গেলে updated Terms গ্রহণ করেছেন বলে ধরা হবে।

প্রশ্ন, অভিযোগ বা content-removal request: $supportEmail
''';

const _termsJa = '''
最終更新日：2026年12月30日

1. サービス
Onairはサードパーティのメディア検索・ブラウザ・プレーヤーアプリです。外部のウェブサイトやサービスが提供する映画、シリーズ、アニメ、ライブチャンネル、漫画、画像、字幕、関連メタデータの検索、再生、表示を支援します。検索と再生を高速化するため、タイトル、説明、ポスター、エピソード情報、ソースリンクのインデックスやキャッシュを保持する場合があります。

2. サードパーティコンテンツと著作権
Onairを通じて発見、インデックス、キャッシュ、リンク、再生できることだけを理由に、Onairがサードパーティのチャンネル、動画、漫画、画像、ウェブサイトその他の著作物の所有権を主張することはありません。権利は各権利者に帰属します。可用性、品質、適法性、ライセンス、継続的なアクセスは外部ソースが管理し、予告なく変更・終了する場合があります。

アクセス、追加、アップロード、ダウンロード、共有する権利があり、所在地で適法な場合にのみコンテンツを利用してください。追加したプレイリスト、リンク、ファイル等の責任は利用者にあります。Onairは著作権侵害や、ペイウォール、アクセス制御、DRMその他の技術的制限の回避を許可しません。

3. 著作権に関する申立て・削除依頼
権利者または正当な代理人であり、Onairでインデックスまたはリンクされた素材が権利を侵害していると考える場合は、$supportEmail へご連絡ください。対象作品、具体的なOnairの掲載・リンク、連絡先、申立ての根拠を特定できる情報をお知らせください。必要に応じて掲載やリンクを削除・無効化し、繰り返し侵害する利用者のアクセスを制限する場合があります。Onairの掲載を削除しても、サードパーティ側の素材は削除されません。

4. アカウントとコミュニティ
アカウントでの活動と投稿内容の責任は利用者にあります。暴言、嫌がらせ、脅迫、スパム、詐欺、違法素材、禁止されるわいせつ素材、子どもを搾取・害するコンテンツを投稿してはなりません。児童性的虐待素材および未成年者に関する性的コンテンツは厳禁であり、関係当局へ通報する場合があります。

安全、不正利用防止、法令遵守のために合理的に必要な場合、コンテンツ削除、機能制限、アカウント停止・ブロック、モデレーション記録の保持を行うことがあります。

5. 成人向けコンテンツ
成人向けセクションは、所在地の法律で成人であり、適法にアクセスできる利用者のみを対象とします。現地法の遵守と、未成年者が端末やアカウントを使ってアクセスしないようにする責任は利用者にあります。

6. 適正利用
Onairの不正利用、サーバーへの干渉、レート制限・セキュリティ回避、スクレイピングや過負荷、なりすまし、マルウェア配布、他者の権利や適用法令を侵害する利用は禁止します。

7. 可用性と免責
Onairは「現状有姿」かつ「利用可能な範囲」で提供されます。すべてのタイトル、チャンネル、ウェブサイト、配信、字幕、AI回答その他のサービスが正確、適法、中断なく、常に利用可能であることを保証しません。法律で認められる範囲で、サードパーティのコンテンツ、ウェブサイト、広告、ダウンロード、サービスについてOnairは責任を負いません。

8. 変更と連絡先
サービスの変更に伴い本規約を更新する場合があります。更新後も利用を続けた場合、更新後の規約に同意したものとみなします。

質問、申立て、コンテンツ削除依頼：$supportEmail
''';

void openLegal(BuildContext context, {required bool terms}) {
  final String lang = language.value;
  final String title = terms
      ? (lang == 'bn'
          ? 'ব্যবহারের শর্তাবলি'
          : lang == 'ja'
              ? '利用規約'
              : 'Terms of Use')
      : (lang == 'bn'
          ? 'গোপনীয়তা নীতি'
          : lang == 'ja'
              ? 'プライバシーポリシー'
              : 'Privacy Policy');
  final String body = terms
      ? (lang == 'bn' ? _termsBn : lang == 'ja' ? _termsJa : _termsEn)
      : (lang == 'bn' ? _privacyBn : lang == 'ja' ? _privacyJa : _privacyEn);
  Navigator.of(context).push(MaterialPageRoute<void>(
    builder: (_) => Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        title: Text(title),
      ),
      body: SafeArea(
        top: false,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 64),
          children: <Widget>[
            Text(
              body.trim(),
              style: const TextStyle(fontSize: 15.5, height: 1.65),
            ),
          ],
        ),
      ),
    ),
  ));
}
