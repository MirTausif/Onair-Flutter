import 'package:flutter/material.dart';
import 'theme.dart';

void main() => runApp(const OnairApp());

class OnairApp extends StatefulWidget {
  const OnairApp({super.key});
  @override
  State<OnairApp> createState() => _OnairAppState();
}

class _OnairAppState extends State<OnairApp> {
  ThemeMode mode = ThemeMode.system;
  String accent = 'mono';

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Onair',
      debugShowCheckedModeBanner: false,
      theme: onairTheme(Brightness.light, accent),
      darkTheme: onairTheme(Brightness.dark, accent),
      themeMode: mode,
      home: Builder(builder: (context) {
        final c = Theme.of(context).colorScheme;
        return Scaffold(
          body: DecoratedBox(
            decoration: BoxDecoration(
              gradient: RadialGradient(
                center: const Alignment(-.8, -.9),
                radius: 1.3,
                colors: [c.primary.withValues(alpha: .18), c.surface],
              ),
            ),
            child: SafeArea(
              child: ListView(
                padding: const EdgeInsets.all(20),
                children: [
                  const Text('Onair',
                      style: TextStyle(fontSize: 36, fontWeight: FontWeight.w800)),
                  Text('Part 3 • Theme test',
                      style: TextStyle(color: c.onSurfaceVariant)),
                  const SizedBox(height: 20),
                  Glass(
                    onTap: () {},
                    child: const Text('Glass card — যেকোনো জায়গায় চাপ দিন'),
                  ),
                  const SizedBox(height: 16),
                  Glass(
                    child: Wrap(spacing: 14, runSpacing: 14, children: [
                      for (final e in accents.entries)
                        GestureDetector(
                          onTap: () => setState(() => accent = e.key),
                          child: CircleAvatar(
                            radius: 21,
                            backgroundColor: accent == e.key
                                ? c.onSurface
                                : Colors.transparent,
                            child: CircleAvatar(
                              radius: 17,
                              backgroundColor: e.value[
                                  c.brightness == Brightness.dark ? 0 : 1],
                            ),
                          ),
                        ),
                    ]),
                  ),
                  const SizedBox(height: 16),
                  SegmentedButton<ThemeMode>(
                    segments: const [
                      ButtonSegment(value: ThemeMode.system, label: Text('System')),
                      ButtonSegment(value: ThemeMode.dark, label: Text('Dark')),
                      ButtonSegment(value: ThemeMode.light, label: Text('Light')),
                    ],
                    selected: {mode},
                    onSelectionChanged: (s) => setState(() => mode = s.first),
                  ),
                ],
              ),
            ),
          ),
        );
      }),
    );
  }
}
