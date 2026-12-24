import 'dart:async';
import 'dart:io' show ProcessInfo;
import 'dart:ui' show FontFeature, FrameTiming;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'adult_fetch.dart' show JavCatalogue, slowPage, slowPageAt;
import 'net_image.dart' show DiskImage;

/// Performance overlay (Settings > FPS toggle). Sits above the whole
/// Navigator so it stays visible on pushed pages such as JAV Hub.
class FpsMeter extends StatefulWidget {
  const FpsMeter({super.key});
  @override
  State<FpsMeter> createState() => _FpsMeterState();
}

class _FpsMeterState extends State<FpsMeter> {
  final _up = Stopwatch()..start();
  // (time ms, ui ms, gpu ms) of the last second
  final _recent = <(int, double, double)>[];
  Timer? _tick;
  int _lastTick = 0, _lastDraw = 0, _frames = 0;
  int _slow = 0, _hangs = 0, _hangMs = 0, _hangAt = 0;
  double _fps = 0, _worst = 0, _hz = 60;
  // Compact by default (Part20): the full 8-line panel sat over
  // the header/search/back button on every page. One small chip
  // top-right; tap expands the full panel, tap again collapses.
  bool _open = false;
  String _shown = '';

  void _timings(List<FrameTiming> list) {
    final now = _up.elapsedMilliseconds;
    final budget = 1000 / _hz;
    for (final t in list) {
      final ui = t.buildDuration.inMicroseconds / 1000;
      final gpu = t.rasterDuration.inMicroseconds / 1000;
      _frames++;
      _recent.add((now, ui, gpu));
      final big = ui > gpu ? ui : gpu;
      if (big > budget) _slow++;
      if (big > _worst) _worst = big;
    }
  }

  void _onTick(Timer _) {
    final now = _up.elapsedMilliseconds;
    final gap = now - _lastTick;
    _lastTick = now;
    // A 250ms timer arriving very late = the main thread was
    // blocked. (100ms tick + 500ms repaint made the meter itself
    // a steady source of frame work while measuring hangs.)
    // Gaps over 30s are the app sitting in the background.
    if (gap > 600 && gap < 30000) {
      _hangs++;
      _hangMs = gap - 250;
      _hangAt = now;
    }
    if (now - _lastDraw < 1000) return;
    _fps = _frames * 1000 / (now - _lastDraw);
    _frames = 0;
    _lastDraw = now;
    _recent.removeWhere((e) => now - e.$1 > 1000);
    // Compact chip with the same FPS/HANG text needs no repaint.
    if (!_open &&
        _shown ==
            '${_fps.toStringAsFixed(0)} FPS'
                '${_hangs == 0 ? '' : '  HANG $_hangs'}') {
      return;
    }
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    SchedulerBinding.instance.addTimingsCallback(_timings);
    _tick = Timer.periodic(const Duration(milliseconds: 250), _onTick);
  }

  @override
  void dispose() {
    _tick?.cancel();
    SchedulerBinding.instance.removeTimingsCallback(_timings);
    super.dispose();
  }

  String _avgMax(double Function((int, double, double)) pick) {
    if (_recent.isEmpty) return '-';
    var sum = 0.0, max = 0.0;
    for (final e in _recent) {
      final v = pick(e);
      sum += v;
      if (v > max) max = v;
    }
    return '${(sum / _recent.length).toStringAsFixed(1)} / ${max.toStringAsFixed(0)} ms';
  }

  @override
  Widget build(BuildContext context) {
    final rate = View.of(context).display.refreshRate;
    if (rate > 0) _hz = rate;
    final now = _up.elapsedMilliseconds;
    final cache = PaintingBinding.instance.imageCache;
    final cat = JavCatalogue.instance;
    final full = [
      'T ${now ~/ 1000}s   ${_fps.toStringAsFixed(0)} FPS / ${_hz.toStringAsFixed(0)}Hz',
      'UI  avg/max ${_avgMax((e) => e.$2)}',
      'GPU avg/max ${_avgMax((e) => e.$3)}',
      'SLOW $_slow   WORST ${_worst.toStringAsFixed(0)} ms',
      _hangs == 0
          ? 'HANG 0'
          : 'HANG $_hangs   last ${_hangMs}ms (${(now - _hangAt) ~/ 1000}s ago)',
      'IMG ${DiskImage.loadStats}',
      'IMG RAM ${cache.currentSizeBytes >> 20}MB   APP ${ProcessInfo.currentRss >> 20}MB',
      'CAT ${cat.loaded ? '${cat.items.length} in ${cat.loadMs}ms' : cat.loading ? 'loading...' : '-'}',
      if (slowPage.isNotEmpty)
        'PAGE $slowPage (${DateTime.now().difference(slowPageAt!).inSeconds}s ago)',
    ].join('\n');
    final text = _open
        ? full
        : '${_fps.toStringAsFixed(0)} FPS'
            '${_hangs == 0 ? '' : '  HANG $_hangs'}';
    _shown = text;
    return Positioned(
      top: MediaQuery.paddingOf(context).top + 6,
      right: 8,
      child: RepaintBoundary(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => setState(() => _open = !_open),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: .55),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(text,
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                    height: 1.35,
                    fontFeatures: [FontFeature.tabularFigures()],
                    decoration: TextDecoration.none)),
          ),
        ),
      ),
    );
  }
}
