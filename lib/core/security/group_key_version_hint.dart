// SPDX-License-Identifier: MPL-2.0

/// Wire-compatible optional routing hint, not a key or membership authority.
int? parseGroupKeyVersionHint(Object? value) {
  final int? version;
  if (value is int) {
    version = value;
  } else if (value is String &&
      RegExp(r'^[1-9][0-9]{0,15}$').hasMatch(value)) {
    version = int.tryParse(value);
  } else {
    return null;
  }
  return version != null && version > 0 && version <= 9007199254740991
      ? version
      : null;
}
