import 'dart:async';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

/// Tests explicitly provide a platform store; production never falls back to
/// files or in-memory secrets when a plugin is absent.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues(<String, String>{});
  });
  await testMain();
}
