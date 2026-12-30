import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart' show getPref, openExternalChrome, setPref;
import 'i18n.dart';

const _ch = MethodChannel('onair');

/// Startup update check (Ruposh 2026-12-30): forced only when the
/// server minimum is above this version; otherwise a dismissible
/// prompt once per published version. Check failure (offline)
/// opens the app normally — fail-open, never a lockout.
class UpdateGate extends StatefulWidget {
  const UpdateGate({super.key});
  @override
  State<UpdateGate> createState() => _UpdateGateState();
}

class _UpdateGateState extends State<UpdateGate> with WidgetsBindingObserver {
  Map? forced;
  Map? optional;
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _check();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _check();
  }

  Future<void> _check() async {
    if (_checking) return;
    _checking = true;
    try {
      final r = await _ch.invokeMethod<Map>('update');
      if (!mounted || r == null) return;
      if (r['force'] == true) {
        setState(() {
          forced = r;
          optional = null;
        });
        return;
      }
      setState(() => forced = null);
      if (r['newer'] == true && '${r['url'] ?? ''}'.isNotEmpty) {
        final code = '${(r['code'] as num?)?.toInt() ?? 0}';
        if (await getPref('updateDismissedCode') != code && mounted) {
          setState(() => optional = r);
        }
      } else if (optional != null) {
        setState(() => optional = null);
      }
    } catch (_) {
      // Offline / server down: app opens normally.
    } finally {
      _checking = false;
    }
  }

  Future<void> _later() async {
    final code = '${(optional?['code'] as num?)?.toInt() ?? 0}';
    if (mounted) setState(() => optional = null);
    await setPref('updateDismissedCode', code);
  }

  @override
  Widget build(BuildContext context) {
    final bn = language.value == 'bn';
    final o = optional;
    if (forced == null && o != null) {
      return Align(
        alignment: Alignment.bottomCenter,
        child: SafeArea(
          child: Card(
            margin: const EdgeInsets.all(16),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Text(bn ? 'নতুন আপডেট আছে' : 'A new update is available',
                    style: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.w800)),
                if ('${o['name'] ?? ''}'.isNotEmpty)
                  Text('${o['name']}'),
                if ('${o['note'] ?? ''}'.isNotEmpty)
                  Text('${o['note']}', textAlign: TextAlign.center),
                const SizedBox(height: 12),
                Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                  TextButton(
                      onPressed: _later,
                      child: Text(bn ? 'পরে' : 'Later')),
                  FilledButton(
                      onPressed: () => openExternalChrome('${o['url']}'),
                      child: Text(bn ? 'ডাউনলোড' : 'Download')),
                ]),
              ]),
            ),
          ),
        ),
      );
    }
    final f = forced;
    if (f == null) return const SizedBox.shrink();
    return Material(
      color: Theme.of(context).colorScheme.surface,
      child: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(28),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.system_update, size: 56),
              const SizedBox(height: 16),
              Text(bn ? 'আপডেট করতে হবে' : 'Update required',
                  style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
              const SizedBox(height: 8),
              Text(
                  bn
                      ? 'অ্যাপ চালাতে নতুন ভার্সন ইনস্টল করুন।'
                      : 'Install the new version to keep using the app.',
                  textAlign: TextAlign.center),
              const SizedBox(height: 8),
              Text('${f['note'] ?? ''}', textAlign: TextAlign.center),
              const SizedBox(height: 20),
              FilledButton(
                  onPressed: () => openExternalChrome('${f['url']}'),
                  child: Text(bn ? 'ডাউনলোড' : 'Download')),
            ]),
          ),
        ),
      ),
    );
  }
}
