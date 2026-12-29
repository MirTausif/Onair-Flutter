import 'package:flutter/material.dart';
import 'i18n.dart';

/// Contact address shown in both documents. Change it here only.
const supportEmail = 'onair.app.support@gmail.com';

const _privacyBn = '''
সর্বশেষ আপডেট: ৩০ ডিসেম্বর ২০২৬

আমরা কী তথ্য রাখি
• Google দিয়ে লগইন করলে: আপনার নাম, ইমেইল ও প্রোফাইল ছবি।
• কমিউনিটি: আপনার মেসেজ, ছবি ও রিপোর্ট। মেসেজ মুছলেও অ্যাডমিন দেখার জন্য একটি কপি থাকে।
• অ্যাপ ব্যবহারের হিসাব: একটি র‍্যান্ডম আইডি, কতবার ও কতক্ষণ অ্যাপ চালানো হয়েছে।
• ১৮+ লক: PIN-এর এনক্রিপ্টেড রূপ (hash) ও রিকভারি প্রশ্ন।
• AI, সাবটাইটেল বা মাঙ্গা অনুবাদ ব্যবহার করলে আপনার লেখা বা ছবি আমাদের সার্ভার হয়ে AI সেবায় যায়।
• অতিরিক্ত অনুরোধ ঠেকাতে সার্ভার আপনার IP ঠিকানা থেকে তৈরি একটি চিহ্ন ব্যবহার করে।

কোথায় থাকে
Google Firebase, Cloudflare ও Cloudinary (ছবি)। আপনার প্লেলিস্ট ও সেটিংস সাধারণত ফোনেই থাকে। আমরা আপনার তথ্য বিক্রি করি না।

অন্য ওয়েবসাইট
ভিডিও, চ্যানেল বা সাইট খুললে সেই সেবাগুলো আপনার IP ঠিকানা দেখতে পারে। তাদের নিজস্ব নিয়ম প্রযোজ্য।

তথ্য মোছা
কমিউনিটি প্রোফাইল থেকে "অ্যাকাউন্ট মুছুন" চাপলে অ্যাকাউন্ট ও মেসেজ মুছে যায়। আপলোড করা ছবি, পিন করা মেসেজ ও ভোট থেকে যেতে পারে; সেগুলো মোছাতে আমাদের ইমেইল করুন।

যোগাযোগ: $supportEmail''';

const _privacyEn = '''
Last updated: 30 December 2026

What we keep
• Google sign-in: your name, email and profile photo.
• Community: your messages, images and reports. A deleted message keeps a copy that admins can see.
• Usage: a random ID, how often and how long the app is used.
• 18+ lock: a hash of your PIN and your recovery question.
• AI, subtitle and manga translation: your text or images go through our server to AI services.
• To stop abuse, the server uses a mark made from your IP address.

Where it is kept
Google Firebase, Cloudflare and Cloudinary (images). Playlists and settings usually stay on your phone. We do not sell your data.

Other websites
Videos, channels and sites you open can see your IP address. Their own rules apply.

Deleting data
"Delete account" in your Community profile removes your account and messages. Uploaded images, pinned messages and votes may remain; email us to remove them.

Contact: $supportEmail''';

const _termsBn = '''
সর্বশেষ আপডেট: ৩০ ডিসেম্বর ২০২৬

• Onair একটি প্লেয়ার ও ব্রাউজার। অন্যদের চ্যানেল, ভিডিও ও সাইটের মালিক আমরা নই।
• যে কনটেন্ট দেখার বা যোগ করার অধিকার আপনার আছে, শুধু সেটাই ব্যবহার করুন। নিজের যোগ করা প্লেলিস্টের দায় আপনার।
• কমিউনিটিতে গালি, হয়রানি, স্প্যাম, বেআইনি বা অশ্লীল কিছু দেওয়া যাবে না। শিশুদের ক্ষতি করে এমন কিছু সম্পূর্ণ নিষিদ্ধ।
• নিয়ম ভাঙলে মেসেজ মোছা বা অ্যাকাউন্ট ব্লক করা হতে পারে।
• ১৮+ অংশ শুধু প্রাপ্তবয়স্কদের জন্য। নিজের দেশের আইন মেনে চলুন।
• অ্যাপটি যেমন আছে তেমন দেওয়া হয়; সব চ্যানেল বা সেবা সবসময় চলবে এমন নিশ্চয়তা নেই।

অভিযোগ বা কনটেন্ট সরানোর অনুরোধ: $supportEmail''';

const _termsEn = '''
Last updated: 30 December 2026

• Onair is a player and browser. We do not own other people's channels, videos or sites.
• Only use content you have the right to watch or add. You are responsible for playlists you add.
• No abuse, harassment, spam, illegal or obscene posts in Community. Anything that harms children is strictly banned.
• Breaking the rules can get messages removed or your account blocked.
• The 18+ section is for adults only. Follow your country's law.
• The app is provided as is; we do not promise every channel or service will always work.

Complaints or content removal: $supportEmail''';

void openLegal(BuildContext context, {required bool terms}) {
  final bn = language.value == 'bn';
  Navigator.of(context).push(MaterialPageRoute<void>(
    builder: (_) => Scaffold(
      appBar: AppBar(title: Text(terms ? 'Terms of Use' : 'Privacy Policy')),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(18),
          child: SelectableText(
              terms ? (bn ? _termsBn : _termsEn) : (bn ? _privacyBn : _privacyEn),
              style: const TextStyle(fontSize: 15, height: 1.6)),
        ),
      ),
    ),
  ));
}
