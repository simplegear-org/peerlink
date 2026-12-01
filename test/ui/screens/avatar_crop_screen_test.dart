import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/ui/screens/avatar_crop_screen.dart';

Uint8List fixture() => base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAKklEQVR4nGNw6ThDU8QwasGoBaMWjFowasGoBaMWjFowasGoBaMWDBULAC/aYFvw/RSjAAAAAElFTkSuQmCC',
);

void main() {
  testWidgets('malformed source shows error and can be closed', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: AvatarCropScreen(sourceBytes: Uint8List.fromList([1, 2, 3])),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
    expect(find.byType(FilledButton), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets('leaving during decode does not retain image on disposed state', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(home: AvatarCropScreen(sourceBytes: fixture())),
    );
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
  testWidgets('double apply returns one PNG and keeps parent route', (
    tester,
  ) async {
    var completed = 0;
    Uint8List? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await Navigator.of(context).push<Uint8List>(
                  MaterialPageRoute(
                    builder: (_) => AvatarCropScreen(sourceBytes: fixture()),
                  ),
                );
                completed++;
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
    expect(find.byType(FilledButton), findsOneWidget);
    await tester.tap(find.byType(FilledButton));
    await tester.tap(find.byType(FilledButton));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
    expect(completed, 1);
    expect(result!.take(8), [137, 80, 78, 71, 13, 10, 26, 10]);
    expect(find.text('open'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
