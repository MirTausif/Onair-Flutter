import 'package:flutter/material.dart';

void main() => runApp(const OnairApp());

class OnairApp extends StatelessWidget {
  const OnairApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Onair',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true)
          .copyWith(scaffoldBackgroundColor: const Color(0xFF0B0B0C)),
      home: const Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Onair',
                  style: TextStyle(
                      fontSize: 40,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFFF2F0EA))),
              SizedBox(height: 8),
              Text('Flutter beta • Part 2'),
              SizedBox(height: 24),
              CircularProgressIndicator(color: Color(0xFFF2F0EA)),
            ],
          ),
        ),
      ),
    );
  }
}
