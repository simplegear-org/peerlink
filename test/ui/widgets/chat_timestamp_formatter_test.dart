import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/ui/widgets/chat_timestamp_formatter.dart';

void main() {
  final now = DateTime(2026, 10, 15, 18, 20);
  test('same local calendar day shows time', () {
    expect(
      formatChatTimestamp(DateTime(2026, 10, 15, 11, 45), now: now),
      '11:45',
    );
  });
  test('yesterday and other days of current year show day.month', () {
    expect(
      formatChatTimestamp(DateTime(2026, 10, 14, 23, 59), now: now),
      '14.10',
    );
    expect(formatChatTimestamp(DateTime(2026, 1, 1), now: now), '01.01');
  });
  test('previous year uses four digit year and dots', () {
    expect(formatChatTimestamp(DateTime(2025, 10, 14), now: now), '14.10.2025');
  });
  test('new year boundary uses previous year', () {
    expect(
      formatChatTimestamp(
        DateTime(2025, 12, 31, 23, 59),
        now: DateTime(2026, 1, 1),
      ),
      '31.12.2025',
    );
  });
}
