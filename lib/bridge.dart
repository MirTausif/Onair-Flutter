import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Dart side of the Kotlin bridge (MainActivity.kt).
const _ch = MethodChannel('onair');

final favorites = ValueNotifier<Set<String>>({});

Future<void> loadFavorites() async {
  try {
    final s = await _ch.invokeMethod<String>('get', {'key': 'fav'});
    if (s != null) favorites.value = Set<String>.from(jsonDecode(s) as List);
  } catch (e) {
    debugPrint('Favorites load failed: $e');
  }
}

Future<void> toggleFavorite(String url) async {
  final next = {...favorites.value};
  if (!next.remove(url)) next.add(url);
  favorites.value = next;
  await _ch.invokeMethod('set', {'key': 'fav', 'value': jsonEncode(next.toList())});
}

Future<String> netType() async =>
    await _ch.invokeMethod<String>('netType') ?? 'Offline';

/// Opens the in-app browser.
Future<void> browse(String url) => _ch.invokeMethod('browse', {'url': url});

/// Opens the native player; next/previous move through this list.
Future<void> play(List<String> urls, List<String> names, int index) =>
    _ch.invokeMethod('play', {'urls': urls, 'names': names, 'index': index});

Future<String?> getPref(String key) =>
    _ch.invokeMethod<String>('get', {'key': key});
Future<void> setPref(String key, String value) =>
    _ch.invokeMethod('set', {'key': key, 'value': value});
