import 'package:flutter/material.dart';

/// Bottom bar icons, converted from the old app (24 x 24 grid).
Path homeIcon() => Path()
  ..moveTo(4, 11)
  ..lineTo(12, 4)
  ..lineTo(20, 11)
  ..lineTo(20, 20)
  ..lineTo(15, 20)
  ..lineTo(15, 14)
  ..lineTo(9, 14)
  ..lineTo(9, 20)
  ..lineTo(4, 20)
  ..close();

Path liveIcon() => Path()
  ..addOval(Rect.fromCircle(center: const Offset(12, 12), radius: 2.2))
  ..moveTo(7.6, 7.6)
  ..arcToPoint(const Offset(7.6, 16.4), radius: const Radius.elliptical(6.2, 6.2), largeArc: false, clockwise: false)
  ..moveTo(16.4, 7.6)
  ..arcToPoint(const Offset(16.4, 16.4), radius: const Radius.elliptical(6.2, 6.2), largeArc: false, clockwise: true)
  ..moveTo(4.6, 4.6)
  ..arcToPoint(const Offset(4.6, 19.4), radius: const Radius.elliptical(10.4, 10.4), largeArc: false, clockwise: false)
  ..moveTo(19.4, 4.6)
  ..arcToPoint(const Offset(19.4, 19.4), radius: const Radius.elliptical(10.4, 10.4), largeArc: false, clockwise: true);

Path showIcon() => Path()
  ..addRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(2.5, 6.5, 19, 13), const Radius.circular(4)))
  ..moveTo(10.2, 10.2)
  ..lineTo(10.2, 15.8)
  ..lineTo(14.8, 13)
  ..close()
  ..moveTo(19, 1.8)
  ..lineTo(19.6, 3.3)
  ..lineTo(21.1, 3.9)
  ..lineTo(19.6, 4.5)
  ..lineTo(19, 6)
  ..lineTo(18.4, 4.5)
  ..lineTo(16.9, 3.9)
  ..lineTo(18.4, 3.3)
  ..close();

Path sportIcon() => Path()
  ..addOval(Rect.fromCircle(center: const Offset(12, 12), radius: 8.5))
  ..moveTo(12, 7.5)
  ..lineTo(15.8, 10.3)
  ..lineTo(14.4, 14.7)
  ..lineTo(9.6, 14.7)
  ..lineTo(8.2, 10.3)
  ..close()
  ..moveTo(12, 3.5)
  ..lineTo(12, 7.5)
  ..moveTo(19.5, 9.5)
  ..lineTo(15.8, 10.3)
  ..moveTo(17, 18)
  ..lineTo(14.4, 14.7)
  ..moveTo(7, 18)
  ..lineTo(9.6, 14.7)
  ..moveTo(4.5, 9.5)
  ..lineTo(8.2, 10.3);

Path gameIcon() => Path()
  ..moveTo(22, 12.1)
  ..lineTo(17.2, 12)
  ..lineTo(14.6, 16.4)
  ..lineTo(9.8, 16.5)
  ..lineTo(9.8, 17)
  ..lineTo(11.9, 20.6)
  ..lineTo(12.2, 20.8)
  ..lineTo(17.1, 20.8)
  ..lineTo(21.8, 12.7)
  ..close()
  ..moveTo(4.6, 7.6)
  ..lineTo(2.1, 11.6)
  ..lineTo(2, 12.2)
  ..lineTo(6.7, 20.4)
  ..lineTo(7.1, 20.6)
  ..lineTo(9.5, 16.7)
  ..lineTo(7, 12.1)
  ..lineTo(9.2, 8)
  ..lineTo(9.3, 7.6)
  ..close()
  ..moveTo(7.2, 3.2)
  ..lineTo(9.3, 7.6)
  ..lineTo(14.5, 7.6)
  ..lineTo(16.9, 11.6)
  ..lineTo(17.3, 11.6)
  ..lineTo(19.5, 7.9)
  ..lineTo(19.5, 7.4)
  ..lineTo(17.1, 3.2)
  ..close();

Path settingsIcon() => Path()
  ..moveTo(4, 6)
  ..lineTo(12, 6)
  ..moveTo(16, 6)
  ..lineTo(20, 6)
  ..moveTo(4, 12)
  ..lineTo(6, 12)
  ..moveTo(10, 12)
  ..lineTo(20, 12)
  ..moveTo(4, 18)
  ..lineTo(14, 18)
  ..moveTo(18, 18)
  ..lineTo(20, 18)
  ..addOval(Rect.fromCircle(center: const Offset(14, 6), radius: 2))
  ..addOval(Rect.fromCircle(center: const Offset(8, 12), radius: 2))
  ..addOval(Rect.fromCircle(center: const Offset(16, 18), radius: 2));

class NavIcon extends StatelessWidget {
  const NavIcon(this.path, {super.key, required this.color, this.filled = false});
  final Path path;
  final Color color;
  final bool filled;

  @override
  Widget build(BuildContext context) => CustomPaint(
      size: const Size.square(23), painter: _IconPainter(path, color, filled));
}

class _IconPainter extends CustomPainter {
  _IconPainter(this.path, this.color, this.filled);
  final Path path;
  final Color color;
  final bool filled;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 24);
    canvas.drawPath(
        path,
        Paint()
          ..color = color
          ..style = filled ? PaintingStyle.fill : PaintingStyle.stroke
          ..strokeWidth = 1.8
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round);
  }

  @override
  bool shouldRepaint(_IconPainter old) => old.color != color;
}
