import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart' show openExternalChrome;
import 'i18n.dart';

const _ch = MethodChannel('onair');

/// Blocks the app only when the server's minimum version is above this
/// one. If the check fails (no internet), the app opens normally.
class UpdateGate extends StatefulWidget {
  const UpdateGate({super.key});
  @override
  State<UpdateGate> createState() => _UpdateGateState();
}

class _UpdateGateState extends State<UpdateGate> with WidgetsBindingObserver {
  Map? forced;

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
    try {
      final r = await _ch.invokeMethod<Map>('update');
      if (mounted) setState(() => forced = r?['force'] == true ? r : null);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final f = forced;
    if (f == null) return const SizedBox.shrink();
    final bn = language.value == 'bn';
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
