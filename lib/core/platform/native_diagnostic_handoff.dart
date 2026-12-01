// SPDX-License-Identifier: MPL-2.0
import '../runtime/structured_diagnostic.dart';

/// Narrow adapter for trusted native channels, never push payload maps.
/// Decode fails closed. Export always goes through the existing typed logger.
DiagnosticContext? importNativeDiagnostics(
  DiagnosticLogger logger,
  Object? batch,
) {
  if (batch is! Map || batch.length != 2) return null;
  final context = logger.nativeContext(batch['context']);
  final events = batch['events'];
  if (context == null || events is! List || events.length > 64) return null;
  for (final event in events) {
    logger.nativeEvent(context, event);
  }
  return context;
}
