// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import 'dart:io';
import 'server_runtime_utils.dart';

/// Pure endpoint normalization independent from runtime owners.
class ServerEndpointNormalizer {
  static const _defaultRelayPort = 444;
  static const _defaultTurnPort = 3478;
  static String normalizeBootstrap(String input) {
    final raw = input.trim();
    if (raw.isEmpty) {
      return '';
    }

    final candidate = raw.contains('://') ? raw : '//$raw';
    final uri = Uri.tryParse(candidate);
    if (uri == null) {
      return '';
    }

    final host = uri.host.trim();
    if (host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        uri.query.isNotEmpty ||
        uri.fragment.isNotEmpty) {
      return '';
    }

    final scheme = _shouldUseSecureScheme(host) ? 'wss' : 'ws';
    final buffer = StringBuffer()..write('$scheme://');
    ServerRuntimeUtils.writeUriHost(buffer, host);
    if (uri.hasPort) {
      buffer.write(':${uri.port}');
    }
    return buffer.toString();
  }

  static bool _shouldUseSecureScheme(String host) {
    if (host.isEmpty) {
      return true;
    }
    if (host.toLowerCase() == 'localhost') {
      return false;
    }

    final address = InternetAddress.tryParse(host);
    if (address == null) {
      return true;
    }

    if (address.type == InternetAddressType.IPv4) {
      final octets = address.rawAddress;
      if (octets.length == 4) {
        final first = octets[0];
        final second = octets[1];
        if (first == 10 ||
            first == 127 ||
            (first == 172 && second >= 16 && second <= 31) ||
            (first == 192 && second == 168) ||
            (first == 169 && second == 254)) {
          return false;
        }
      }
      return true;
    }

    final normalized = address.address.toLowerCase();
    if (normalized == '::1' ||
        normalized.startsWith('fc') ||
        normalized.startsWith('fd') ||
        normalized.startsWith('fe80:')) {
      return false;
    }
    return true;
  }

  static String normalizeRelay(String input) {
    final raw = input.trim();
    if (raw.isEmpty) {
      return '';
    }

    final withAuthority = _relayUriCandidate(raw);
    final uri = Uri.tryParse(withAuthority);
    if (uri == null) {
      return '';
    }

    final host = uri.host.trim();
    if (host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        uri.query.isNotEmpty ||
        uri.fragment.isNotEmpty) {
      return '';
    }

    if (!ServerRuntimeUtils.isSafeHost(host)) {
      return '';
    }

    final buffer = StringBuffer()..write('https://');
    ServerRuntimeUtils.writeUriHost(buffer, host);
    buffer.write(':${uri.hasPort ? uri.port : _defaultRelayPort}');
    return buffer.toString();
  }

  static String _relayUriCandidate(String raw) {
    final lower = raw.toLowerCase();
    if (lower.startsWith('https://') || lower.startsWith('http://')) {
      return raw;
    }
    if (raw.contains('://')) {
      final hostPort = raw.substring(raw.indexOf('://') + 3);
      return '//$hostPort';
    }
    return '//$raw';
  }

  static String? normalizeTurn(String input) {
    final raw = input.trim();
    if (raw.isEmpty) {
      return null;
    }
    if (raw.contains(';')) {
      return null;
    }

    final candidate = _turnUriCandidate(raw);
    final uri = Uri.tryParse(candidate);
    if (uri == null) {
      return null;
    }

    final host = uri.host.trim();
    if (host.isEmpty || uri.userInfo.isNotEmpty || uri.fragment.isNotEmpty) {
      return null;
    }

    if (!ServerRuntimeUtils.isSafeHost(host)) {
      return null;
    }

    final scheme = raw.toLowerCase().startsWith('turns:') ? 'turns' : 'turn';
    final buffer = StringBuffer()..write('$scheme:');
    ServerRuntimeUtils.writeUriHost(buffer, host);
    final defaultPort = scheme == 'turns' ? 5349 : _defaultTurnPort;
    final normalizedPort = uri.hasPort ? uri.port : defaultPort;
    final transport = _normalizeTurnTransport(uri.queryParameters['transport']);
    buffer.write(':$normalizedPort');
    buffer.write('?transport=$transport');
    return buffer.toString();
  }

  static String _normalizeTurnTransport(String? raw) {
    final value = (raw ?? '').trim().toLowerCase();
    if (value == 'udp') {
      return 'udp';
    }
    return 'tcp';
  }

  static String _turnUriCandidate(String raw) {
    final lower = raw.toLowerCase();
    if (lower.startsWith('turns:')) {
      final rest = raw.substring('turns:'.length);
      return '//$rest';
    }
    if (lower.startsWith('turn:')) {
      final rest = raw.substring('turn:'.length);
      return '//$rest';
    }
    if (raw.contains('://')) {
      final hostPort = raw.substring(raw.indexOf('://') + 3);
      return '//$hostPort';
    }
    return '//$raw';
  }
}
