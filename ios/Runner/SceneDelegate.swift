// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  #if PEERLINK_SHARED_STORAGE_FOUNDATION
    private var sharedStorageChannel: SharedStorageChannel?
  #endif
  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    #if PEERLINK_SHARED_STORAGE_FOUNDATION
      if let controller = window?.rootViewController as? FlutterViewController {
        sharedStorageChannel = SharedStorageChannel(messenger: controller.binaryMessenger)
      }
    #else
    // With UIScene, AppDelegate's window may still be nil during launch.
    AccessControlChannel.shared.configure(rootViewController: window?.rootViewController)
    MediaThumbnailChannel.shared.configure(rootViewController: window?.rootViewController)
    MediaAudioChannel.shared.configure(rootViewController: window?.rootViewController)
    DeepLinkChannel.shared.configure(rootViewController: window?.rootViewController)
    VoipCallBridge.shared.configure(rootViewController: window?.rootViewController)
    MediaGalleryChannel.shared.configure(rootViewController: window?.rootViewController)
    if let urlContext = connectionOptions.urlContexts.first {
      _ = DeepLinkChannel.shared.handle(url: urlContext.url)
    }
    if let activity = connectionOptions.userActivities.first,
       activity.activityType == NSUserActivityTypeBrowsingWeb,
       let url = activity.webpageURL {
      _ = DeepLinkChannel.shared.handle(url: url)
    }
    #endif
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    DeepLinkChannel.shared.configure(rootViewController: window?.rootViewController)
    VoipCallBridge.shared.configure(rootViewController: window?.rootViewController)
    MediaGalleryChannel.shared.configure(rootViewController: window?.rootViewController)
    for context in URLContexts {
      if DeepLinkChannel.shared.handle(url: context.url) {
        return
      }
    }
    super.scene(scene, openURLContexts: URLContexts)
  }

  override func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
    DeepLinkChannel.shared.configure(rootViewController: window?.rootViewController)
    VoipCallBridge.shared.configure(rootViewController: window?.rootViewController)
    MediaGalleryChannel.shared.configure(rootViewController: window?.rootViewController)
    if userActivity.activityType == NSUserActivityTypeBrowsingWeb,
       let url = userActivity.webpageURL,
       DeepLinkChannel.shared.handle(url: url) {
      return
    }
    super.scene(scene, continue: userActivity)
  }
}
