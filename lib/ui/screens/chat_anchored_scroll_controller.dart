// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// Keeps a laid-out message and its pixel offset stable as a reversed list
/// changes. Corrections happen inside viewport layout, before paint, and do not
/// interrupt the user's drag/ballistic activity or emit a navigation command.
class ChatAnchoredScrollController extends ScrollController {
  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) => _AnchoredPosition(
    physics: physics,
    context: context,
    oldPosition: oldPosition,
  );
}

class _AnchoredPosition extends ScrollPositionWithSingleContext {
  _AnchoredPosition({
    required super.physics,
    required super.context,
    super.oldPosition,
  });

  RenderBox? _anchor;
  double? _anchorOffset;
  double _anchorSlack = 0;

  Iterable<RenderSliverList> _lists(RenderObject root) sync* {
    if (root is RenderSliverList) yield root;
    final children = <RenderObject>[];
    root.visitChildren(children.add);
    for (final child in children) {
      yield* _lists(child);
    }
  }

  double? _topCoordinate(RenderBox child) => child.parent is _AnchoredSliverList
      ? (child.parent! as _AnchoredSliverList).topCoordinate(child)
      : null;

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    final anchor = _anchor;
    if (anchor != null &&
        anchor.attached &&
        anchor.parent is RenderSliverList) {
      final offset = _topCoordinate(anchor);
      if (offset != null && _anchorOffset != null) {
        final delta = offset - _anchorOffset!;
        _anchorOffset = offset;
        if (delta.abs() > 0.01) {
          final target = pixels + delta;
          // A short reversed chat cannot represent a growing row's overhang
          // with its ordinary zero max extent. Lease only the missing range,
          // bounded by one viewport, so the same message top stays in place.
          if (target > maxScrollExtent) {
            _anchorSlack = (target - maxScrollExtent).clamp(
              0,
              viewportDimension,
            );
          }
          correctPixels(
            target.clamp(minScrollExtent, maxScrollExtent + _anchorSlack),
          );
          return false;
        }
      }
    }
    _anchorSlack = (pixels - maxScrollExtent).clamp(0, viewportDimension);
    final accepted = super.applyContentDimensions(
      minScrollExtent,
      maxScrollExtent + _anchorSlack,
    );
    if (accepted) {
      _anchor = null;
      _anchorOffset = null;
      final root = context.storageContext.findRenderObject();
      if (root != null) {
        for (final list in _lists(root)) {
          var child = list.firstChild;
          while (child != null) {
            final coordinate = _topCoordinate(child);
            final bottom = list is _AnchoredSliverList
                ? list.bottomCoordinate(child)
                : null;
            if (coordinate != null &&
                bottom != null &&
                bottom < pixels + viewportDimension &&
                coordinate > pixels &&
                (_anchorOffset == null || coordinate > _anchorOffset!)) {
              _anchor = child;
              _anchorOffset = coordinate;
            }
            child = list.childAfter(child);
          }
        }
      }
    }
    return accepted;
  }

  @override
  void jumpTo(double value) {
    _anchor = null;
    _anchorOffset = null;
    super.jumpTo(value);
  }

  @override
  Future<void> animateTo(
    double to, {
    required Duration duration,
    required Curve curve,
  }) {
    _anchor = null;
    _anchorOffset = null;
    return super.animateTo(to, duration: duration, curve: curve);
  }
}

/// Exposes exact row layout geometry within the owning render sliver, without
/// reading RenderBox.size from an unrelated viewport layout callback.
class ChatAnchoredSliverList extends SliverList {
  const ChatAnchoredSliverList({super.key, required super.delegate});

  @override
  RenderSliverList createRenderObject(BuildContext context) =>
      _AnchoredSliverList(
        childManager: context as SliverMultiBoxAdaptorElement,
      );
}

class _AnchoredSliverList extends RenderSliverList {
  _AnchoredSliverList({required super.childManager});
  double? bottomCoordinate(RenderBox child) {
    final data = child.parentData! as SliverMultiBoxAdaptorParentData;
    if (constraints.growthDirection == GrowthDirection.forward) {
      return data.layoutOffset;
    }
    final trailing = _trailingOffset(child);
    return trailing == null ? null : -trailing;
  }

  double? _trailingOffset(RenderBox child) {
    final next = childAfter(child);
    if (next != null) {
      return (next.parentData! as SliverMultiBoxAdaptorParentData).layoutOffset;
    }
    return indexOf(child) == childManager.childCount - 1
        ? geometry?.scrollExtent
        : null;
  }

  double? topCoordinate(RenderBox child) {
    final data = child.parentData! as SliverMultiBoxAdaptorParentData;
    return constraints.growthDirection == GrowthDirection.reverse
        ? (data.layoutOffset == null ? null : -data.layoutOffset!)
        : _trailingOffset(child);
  }
}
