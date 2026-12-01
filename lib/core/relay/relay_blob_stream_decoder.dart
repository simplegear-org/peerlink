// SPDX-License-Identifier: MPL-2.0
import 'dart:convert';
import 'dart:io';

/// Strict flat JSON parser for the existing blob response. Only payload is
/// streamed; metadata/token storage is capped at 16 KiB. No JSON/base64 object
/// sized buffer, escaped payload, duplicate keys, nesting or trailing data.
class RelayBlobStreamDecoder {
  RelayBlobStreamDecoder(this.output, this.maxBytes);
  final RandomAccessFile output;
  final int maxBytes;
  final fields = <String, dynamic>{};
  int bytes = 0;
  int _metadataBytes = 0;
  int _state = 0; // object, key, colon, value, separator, done
  String? _key;
  bool _string = false;
  bool _escaped = false;
  bool _payload = false;
  bool _padded = false;
  bool _afterComma = false;
  final _token = <int>[];
  final _base64 = <int>[];

  Never _invalid() => throw const FormatException('Invalid blob response');

  Future<void> _flushPayload({bool last = false}) async {
    if (_base64.isEmpty) return;
    final count = last ? _base64.length : (_base64.length ~/ 4) * 4;
    if (count == 0) return;
    if (count % 4 != 0) _invalid();
    final value = String.fromCharCodes(_base64.take(count));
    final decoded = base64Decode(value);
    if (base64Encode(decoded) != value || decoded.length > maxBytes - bytes) {
      _invalid();
    }
    await output.writeFrom(decoded);
    bytes += decoded.length;
    _base64.removeRange(0, count);
  }

  Future<void> add(List<int> chunk) async {
    for (final c in chunk) {
      if (_payload) {
        if (c == 34) {
          await _flushPayload(last: true);
          fields[_key!] = true;
          _payload = false;
          _state = 4;
        } else {
          if (!((c >= 65 && c <= 90) ||
              (c >= 97 && c <= 122) ||
              (c >= 48 && c <= 57) ||
              c == 43 ||
              c == 47 ||
              c == 61)) {
            _invalid();
          }
          if (_padded && c != 61) _invalid();
          if (c == 61) _padded = true;
          _base64.add(c);
          if (_base64.length >= 16384 && !_padded) await _flushPayload();
          if (_base64.length > 16388) _invalid();
        }
        continue;
      }
      if (++_metadataBytes > 16384) _invalid();
      if (_string) {
        _token.add(c);
        if (c == 34 && !_escaped) {
          final value = jsonDecode(utf8.decode(_token));
          _token.clear();
          _string = false;
          if (_state == 1) {
            _key = value as String;
            if (fields.containsKey(_key)) _invalid();
            _state = 2;
          } else {
            fields[_key!] = value;
            _state = 4;
          }
        } else {
          _escaped = c == 92 && !_escaped;
        }
        continue;
      }
      // Unquoted scalar ends on whitespace/comma/closing brace.
      if (_state == 3 &&
          _token.isNotEmpty &&
          (c == 44 || c == 125 || c == 32 || c == 10 || c == 13 || c == 9)) {
        fields[_key!] = jsonDecode(ascii.decode(_token));
        _token.clear();
        _state = 4;
      }
      if (c == 32 || c == 10 || c == 13 || c == 9) continue;
      switch (_state) {
        case 0:
          if (c != 123) _invalid();
          _state = 1;
        case 1:
          if (c == 125 && !_afterComma) {
            _state = 5;
            break;
          }
          if (c != 34) _invalid();
          _string = true;
          _token.add(c);
        case 2:
          if (c != 58) _invalid();
          _state = 3;
        case 3:
          if (c == 34 && _token.isEmpty) {
            if (_key == 'payload') {
              _payload = true;
            } else {
              _string = true;
              _token.add(c);
            }
          } else {
            if (c == 123 || c == 91 || c == 34 || c == 125 || c == 44) {
              _invalid();
            }
            _token.add(c);
          }
        case 4:
          if (c == 44) {
            _state = 1;
            _afterComma = true;
          } else if (c == 125) {
            _state = 5;
          } else {
            _invalid();
          }
        default:
          _invalid();
      }
    }
    // Backpressure: at most one bounded decoded write per input slice.
    if (_payload && !_padded) await _flushPayload();
  }

  Future<int> finish(String blobId) async {
    if (_state != 5 ||
        _string ||
        _payload ||
        fields['id'] != blobId ||
        fields['payload'] != true ||
        fields['sizeBytes'] is! int ||
        fields['sizeBytes'] != bytes ||
        bytes == 0) {
      _invalid();
    }
    await output.flush();
    return bytes;
  }
}
