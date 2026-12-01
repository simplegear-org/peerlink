import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'Runner NSLog does not export call identity or push dictionary values',
    () {
      final source = File('ios/Runner/AppDelegate.swift').readAsStringSync();
      final statements = RegExp(
        r'NSLog\([\s\S]*?\)\s*(?:\n|$)',
      ).allMatches(source);
      expect(statements, isNotEmpty);
      for (final statement in statements) {
        expect(
          statement.group(0),
          isNot(
            matches(
              r'callerUserId|callUuid|uuidString|dictionaryPayload|localizedDescription|,\s*(?:callId|peerId)\b',
            ),
          ),
        );
      }
    },
  );
}
