import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerlink/ui/screens/chat_anchored_scroll_controller.dart';
import 'package:peerlink/ui/screens/chat_anchored_message_viewport.dart';

void main() {
  testWidgets(
    'newer side, explicit scroll, active drag and reordered history retain anchor',
    (tester) async {
      final controller = ChatAnchoredScrollController();
      addTearDown(controller.dispose);
      final keys = <String, GlobalKey>{};
      var ids = List.generate(100, (i) => '$i');
      late StateSetter update;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (_, setState) {
              update = setState;
              return ChatAnchoredMessageViewport(
                controller: controller,
                messageIds: ids,
                itemBuilder: (_, id) => SizedBox(
                  key: keys.putIfAbsent(id, GlobalKey.new),
                  height: 60,
                  child: Text(id),
                ),
              );
            },
          ),
        ),
      );
      update(() => ids = [...ids, ...List.generate(20, (i) => 'new-$i')]);
      await tester.pump();
      // Explicit jump can enter the newer (negative) side of the centered list.
      controller.jumpTo(-1000);
      await tester.pump();
      final visible =
          keys.entries.where((entry) {
            if (find.byKey(entry.value).evaluate().isEmpty) return false;
            final rect = tester.getRect(find.byKey(entry.value));
            return rect.top < 600 && rect.bottom > 0;
          }).toList()..sort(
            (a, b) => tester
                .getTopLeft(find.byKey(a.value))
                .dy
                .compareTo(tester.getTopLeft(find.byKey(b.value)).dy),
          );
      final anchor = visible.first;
      final before = tester.getTopLeft(find.byKey(anchor.value));
      update(() => ids = [...ids, 'another']);
      await tester.pump();
      expect(tester.getTopLeft(find.byKey(anchor.value)), before);
      controller.jumpTo(1000);
      await tester.pump();
      final gesture = await tester.startGesture(const Offset(200, 300));
      await gesture.moveBy(const Offset(0, 40));
      await tester.pump();
      final active = keys.entries.firstWhere(
        (entry) =>
            find.byKey(entry.value).evaluate().isNotEmpty &&
            tester.getRect(find.byKey(entry.value)).top >= 0 &&
            tester.getRect(find.byKey(entry.value)).bottom <= 600,
      );
      final dragged = tester.getTopLeft(find.byKey(active.value));
      update(() => ids = [...ids, 'while-dragging']);
      await tester.pump();
      expect(tester.getTopLeft(find.byKey(active.value)), dragged);
      await gesture.up();
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('a single short message can grow without moving its top', (
    tester,
  ) async {
    final controller = ChatAnchoredScrollController();
    addTearDown(controller.dispose);
    final key = GlobalKey();
    var height = 60.0;
    late StateSetter update;
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (_, setState) {
            update = setState;
            return ChatAnchoredMessageViewport(
              controller: controller,
              messageIds: const ['single'],
              itemBuilder: (_, id) =>
                  SizedBox(key: key, height: height, child: Text(id)),
            );
          },
        ),
      ),
    );
    final before = tester.getTopLeft(find.byKey(key));
    update(() => height = 100);
    await tester.pump();
    expect(tester.getTopLeft(find.byKey(key)), before);
    controller.jumpTo(controller.position.minScrollExtent);
    await tester.pump();
    expect(tester.getTopLeft(find.byKey(key)), isNot(before));
    await tester.pumpWidget(const SizedBox());
  });

  for (final count in [1, 100, 10000]) {
    for (final offset in count == 1 ? [0.0] : [0.0, 40.0, 1000.0]) {
      testWidgets('keeps first visible message: $count rows, offset $offset', (
        tester,
      ) async {
        final controller = ChatAnchoredScrollController();
        addTearDown(controller.dispose);
        final keys = <String, GlobalKey>{};
        var ids = List.generate(count, (i) => '$i');
        var height = 60.0;
        late StateSetter update;
        await tester.pumpWidget(
          MaterialApp(
            home: StatefulBuilder(
              builder: (context, setState) {
                update = setState;
                return ChatAnchoredMessageViewport(
                  controller: controller,
                  messageIds: ids,
                  itemBuilder: (_, id) => SizedBox(
                    key: keys.putIfAbsent(id, GlobalKey.new),
                    height: height,
                    child: Text(id),
                  ),
                );
              },
            ),
          ),
        );
        if (offset > 0) {
          controller.jumpTo(offset);
          await tester.pump();
        }
        final visible =
            keys.entries.where((entry) {
              if (find.byKey(entry.value).evaluate().isEmpty) return false;
              final rect = tester.getRect(find.byKey(entry.value));
              return rect.top < 600 && rect.bottom > 0;
            }).toList()..sort(
              (a, b) => tester
                  .getTopLeft(find.byKey(a.value))
                  .dy
                  .compareTo(tester.getTopLeft(find.byKey(b.value)).dy),
            );
        final anchor = visible.first;
        final before = tester.getTopLeft(find.byKey(anchor.value));
        for (var delivery = 0; delivery < 3; delivery++) {
          update(() => ids = [...ids, 'arrival-$delivery']);
          await tester.pump();
          expect(tester.getTopLeft(find.byKey(anchor.value)), before);
        }
        update(() => ids = ['older-2', 'older-1', ...ids]);
        await tester.pump();
        expect(tester.getTopLeft(find.byKey(anchor.value)), before);
        // Pagination can fill previously blank space in a short chat; capture
        // the first message visible immediately before the subsequent resize.
        final resizeVisible =
            keys.entries.where((entry) {
              if (find.byKey(entry.value).evaluate().isEmpty) return false;
              final rect = tester.getRect(find.byKey(entry.value));
              return rect.top < 600 && rect.bottom > 0;
            }).toList()..sort(
              (a, b) => tester
                  .getTopLeft(find.byKey(a.value))
                  .dy
                  .compareTo(tester.getTopLeft(find.byKey(b.value)).dy),
            );
        final resizeAnchor = resizeVisible.first;
        final beforeResize = tester.getTopLeft(find.byKey(resizeAnchor.value));
        {
          update(() => height = 80);
          await tester.pump();
          expect(
            tester.getTopLeft(find.byKey(resizeAnchor.value)).dy,
            closeTo(beforeResize.dy, 0.1),
          );
        }
        await tester.pumpWidget(const SizedBox());
      });
    }
  }
}
