import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('Android FCM has one FlutterFire delivery owner', () {
    final manifest = File(
      'android/app/src/main/AndroidManifest.xml',
    ).readAsStringSync();
    final main = File('lib/main.dart').readAsStringSync();
    final handler = File(
      'lib/app/background/android_fcm_background_handler.dart',
    ).readAsStringSync();

    expect(manifest, isNot(contains('com.google.firebase.MESSAGING_EVENT')));
    expect(manifest, isNot(contains('PeerlinkFirebaseMessagingService')));
    expect(
      File(
        'android/app/src/main/kotlin/org/simplegear/peerlinkapp/'
        'PeerlinkFirebaseMessagingService.kt',
      ).existsSync(),
      isFalse,
    );
    final iosHandoff = handler.substring(
      handler.indexOf('if (Platform.isIOS)'),
      handler.indexOf('final payload = FirebasePushPayload'),
    );
    expect(iosHandoff, contains('handleIosBackgroundMessage'));
    expect(
      iosHandoff,
      isNot(contains('backgroundHeadlessMessageRuntimeOwner.use')),
    );
    expect(main, contains('FirebaseMessaging.onBackgroundMessage('));
    expect(main, contains('firebaseBackgroundMessageHandler'));
    expect(
      handler,
      contains("trigger: BackgroundMessageSyncTrigger.pushWakeup"),
    );
  });
}
