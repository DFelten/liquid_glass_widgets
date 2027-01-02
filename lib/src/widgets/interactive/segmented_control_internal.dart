// ignore_for_file: public_member_api_docs
// Internal state widget for [GlassSegmentedControl].
//
// Mirrors the [tab_bar_internal.dart] pattern:
//   — keeps [GlassSegmentedControl] as a pure public-API widget file
//   — houses all gesture, animation, and layout state here
//
// NOT part of the public API — do not export from liquid_glass_widgets.dart.
//
// Architecture note: This widget deliberately does NOT use [TabDragGestureMixin]
// because its gesture architecture differs in two key ways:
//   1. Tap handling uses per-segment GestureDetectors (correct for equal-width
//      segments) rather than a single global-position→index mapping.
//   2. Drag-end snapping uses DraggableIndicatorPhysics.computeTargetIndex
//      (floor-based bin selection, consistent with tab_bar_internal.dart),
//      whereas the mixin uses a round-based formula tuned for GlassTabBar.
// Both the tab bar and segmented control already share the right abstractions:
// DraggableIndicatorPhysics, AnimatedGlassIndicator, and GlassSpring.

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';

import '../../../constants/glass_defaults.dart';
import '../../renderer/liquid_glass_renderer.dart';
import '../../types/glass_interaction_behavior.dart';
import '../../utils/scroll_touch_delay.dart';
import '../../../theme/glass_theme.dart';
import '../../../types/glass_quality.dart';
import '../../../types/glass_style.dart';
import '../../../utils/draggable_indicator_physics.dart';
import '../../../utils/glass_spring.dart';
import '../../../utils/indicator_jelly.dart';
import '../../../utils/indicator_lens.dart';
import '../../../widgets/shared/animated_glass_indicator.dart';
import '../../../widgets/surfaces/glass_tab_bar.dart' show GlassSegment;
import '../../../widgets/surfaces/shared/tab_bar_types.dart' show JellyClipper;
import '../../../widgets/shared/glass_focus_region.dart';
import '../surfaces/lens_content_warp.dart';

// =============================================================================
// Widget
// =============================================================================

/// Internal content widget for [GlassSegmentedControl].
///
/// Manages all gesture handling, spring animations, and indicator rendering.
/// Separated to keep [GlassSegmentedControl] a clean public-API-only file.
class SegmentedControlContent extends StatefulWidget {
  const SegmentedControlContent({
    required this.segments,
    required this.selectedIndex,
    required this.onSegmentSelected,
    required this.selectedTextStyle,
    required this.unselectedTextStyle,
    required this.indicatorColor,
    required this.borderRadius,
    this.activeSelectedColor,
    this.selectedIconColor,
    this.unselectedIconColor,
    this.indicatorBorderRadius,
    required this.quality,
    this.direction = Axis.horizontal,
    this.indicatorSettings,
    this.indicatorPinchStrength = 0.4,
    this.indicatorJelly,
    this.indicatorLens,
    this.indicatorExpansion =
        const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    this.indicatorInset = EdgeInsets.zero,
    this.backgroundKey,
    this.interactionBehavior = GlassInteractionBehavior.full,
    this.glowColor,
    this.glowRadius = 1.5,
    this.enabled = true,
    super.key,
  });

  /// List of segments to display. Each [GlassSegment] may have a label, an icon,
  /// or both. Minimum 2 segments required.
  final List<GlassSegment> segments;
  final int selectedIndex;
  final ValueChanged<int> onSegmentSelected;
  final TextStyle? selectedTextStyle;
  final TextStyle? unselectedTextStyle;
  final Color? activeSelectedColor;
  final Color? selectedIconColor;
  final Color? unselectedIconColor;
  final Color? indicatorColor;
  final LiquidGlassSettings? indicatorSettings;

  /// Maximum concave lens pinch strength. Forwarded to [AnimatedGlassIndicator].
  final double indicatorPinchStrength;

  /// Physics of the native iOS jelly that stretches the indicator while it
  /// travels and squishes it when it lands.
  ///
  /// Defaults to [IndicatorJellyPhysics.segmentedControl], measured from UIKit.
  /// Change single values with [IndicatorJellyPhysics.copyWith], or pass
  /// [IndicatorJellyPhysics.disabled] for the classic velocity squash.
  final IndicatorJellyPhysics? indicatorJelly;

  /// Optics of the lifted native lens. Runs when [supportsNativeLens] holds
  /// and [IndicatorLensOptics.enabled] is true.
  final IndicatorLensOptics? indicatorLens;

  /// Test override for [ui.ImageFilter.isShaderFilterSupported].
  @visibleForTesting
  static bool? debugNativeLensSupported;

  /// Whether the two-layer native lens can run for [quality].
  static bool supportsNativeLens({required GlassQuality quality}) {
    if (quality != GlassQuality.premium) return false;
    return debugNativeLensSupported ?? ui.ImageFilter.isShaderFilterSupported;
  }

  /// Expansion padding applied to the pill during drag — mirrors [GlassTabBar.bottom].
  final EdgeInsetsGeometry indicatorExpansion;

  /// Inset of the resting pill inside its segment.
  final EdgeInsets indicatorInset;
  final double borderRadius;
  final double? indicatorBorderRadius;
  final GlassQuality quality;
  final Axis direction;
  final GlobalKey? backgroundKey;
  final GlassInteractionBehavior interactionBehavior;
  final Color? glowColor;
  final double glowRadius;
  final bool enabled;

  @override
  State<SegmentedControlContent> createState() =>
      SegmentedControlContentState();
}

// =============================================================================
// State
// =============================================================================

class SegmentedControlContentState extends State<SegmentedControlContent> {
  // Colours are resolved dynamically in build() based on CupertinoTheme

  // ── Gesture state ─────────────────────────────────────────────────────────
  bool _isDown = false;
  bool _isDragging = false;

  /// Monotonic counter bumped when transitioning between unselected and
  /// selected states so [VelocitySpringBuilder] and [IndicatorJellyBuilder]
  /// snap directly onto the newly selected segment instead of flying in from
  /// a stale alignment.
  int _indicatorEpoch = 0;

  bool get _hasSelection =>
      widget.selectedIndex >= 0 &&
      widget.selectedIndex < widget.segments.length;

  /// Whether the current touch may still scroll the page around the control.
  /// The control then reacts in [_onHoldStart] instead of on touch down.
  bool _isTouchDelayed = false;

  /// Whether [ScrollTouchDelayRecognizer] has claimed the current touch.
  bool _isHeld = false;

  /// Whether the touch started on an unselected enabled segment. The pill then
  /// stays put and the segment under the finger is selected on release.
  bool _tracksSelection = false;

  /// Whether the drag recognizer has claimed a touch that began off the pill.
  bool _isTrackingDrag = false;

  /// Unselected segment under the touch: dimmed now, selected on release.
  int? _pressedSegment;

  /// Segment the touch went down on.
  int? _downSegment;

  /// Current main-axis alignment of the indicator in the range [-1, 1].
  late double _mainAlign =
      _hasSelection ? _computeAlignmentForSegment(widget.selectedIndex) : 0.0;

  /// Animated alignment of the indicator in the last built frame.
  late double _shownAlign = _mainAlign;

  /// Distance of the travel the lens is lifted for, `0` when it isn't.
  double _travelDistance = 0;

  void _travelTo(double alignment) {
    if (alignment == _mainAlign) return;
    _mainAlign = alignment;
    _travelDistance = (alignment - _shownAlign).abs();
  }

  // ── Lifecycle ─────────────────────────────────────────────────────────────

  @override
  void didUpdateWidget(covariant SegmentedControlContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    final hadSelection = oldWidget.selectedIndex >= 0 &&
        oldWidget.selectedIndex < oldWidget.segments.length;
    final hasSelection = _hasSelection;

    if (oldWidget.selectedIndex != widget.selectedIndex ||
        oldWidget.segments.length != widget.segments.length) {
      setState(() {
        _clearTouch();
        if (!hasSelection) {
          _isTrackingDrag = false;
          _isDown = false;
          _isDragging = false;
          if (hadSelection) {
            _indicatorEpoch++;
          }
        } else {
          if (!hadSelection) {
            _indicatorEpoch++;
          }
          _travelTo(_computeAlignmentForSegment(widget.selectedIndex));
        }
      });
    }
    if (oldWidget.enabled && !widget.enabled) {
      _isDown = false;
      _isDragging = false;
      // A removed drag recognizer reports neither end nor cancel.
      _isTrackingDrag = false;
      _clearTouch();
      if (hasSelection) {
        _mainAlign = _computeAlignmentForSegment(widget.selectedIndex);
      }
    }
  }

  /// Settles the indicator back onto the host's [widget.selectedIndex] when
  /// the host declines a dragged selection (e.g. a paywall-gated or locked
  /// segment), matching [TabDragGestureMixin.reconcileWithHost].
  void _reconcileWithHost(int target) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _isDragging || widget.selectedIndex == target) return;
      if (widget.selectedIndex < 0 ||
          widget.selectedIndex >= widget.segments.length) {
        return;
      }
      final expected = _computeAlignmentForSegment(widget.selectedIndex);
      if (_mainAlign == expected) return;
      setState(() => _travelTo(expected));
    });
  }

  // ── Coordinate helpers ────────────────────────────────────────────────────

  /// Converts a segment index to main-axis alignment (-1 to 1).
  double _computeAlignmentForSegment(int segmentIndex) {
    return DraggableIndicatorPhysics.computeAlignment(
      segmentIndex,
      widget.segments.length,
    );
  }

  /// Converts a global drag position to horizontal alignment (-1 to 1).
  double _getAlignmentFromGlobalPosition(Offset globalPosition) {
    return DraggableIndicatorPhysics.getAlignmentFromGlobalPosition(
      globalPosition,
      context,
      widget.segments.length,
      direction: widget.direction,
    );
  }

  /// The segment index under [globalPosition] within [_kReleaseReach], or
  /// `null` if the control is disabled, unlaid out, or out of reach.
  int? _segmentIndexAt(Offset globalPosition) {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    final position = box.globalToLocal(globalPosition);
    final reach = (Offset.zero & box.size).inflate(_kReleaseReach);
    if (!widget.enabled || !reach.contains(position)) return null;

    final isHorizontal = widget.direction == Axis.horizontal;
    final extent = isHorizontal ? box.size.width : box.size.height;
    if (extent <= 0) return null;
    var fraction = isHorizontal
        ? position.dx / box.size.width
        : position.dy / box.size.height;
    if (isHorizontal && Directionality.of(context) == TextDirection.rtl) {
      fraction = 1 - fraction;
    }
    final count = widget.segments.length;
    return (fraction * count).floor().clamp(0, count - 1);
  }

  /// The segment a held touch would select if released at [globalPosition].
  int? _selectableSegmentAt(Offset globalPosition) {
    final index = _segmentIndexAt(globalPosition);
    if (index == null) return null;
    final canSelect =
        index != widget.selectedIndex && widget.segments[index].enabled;
    return canSelect ? index : null;
  }

  // ── Gesture handlers ──────────────────────────────────────────────────────

  void _clearTouch() {
    _pressedSegment = null;
    _isHeld = false;
    _tracksSelection = false;
  }

  /// Lifts the pill if the touch is on it, otherwise dims the touched segment.
  void _beginTouch() {
    final index = _downSegment;
    final onSelected = _hasSelection && index == widget.selectedIndex;
    setState(() {
      _isDown = onSelected;
      _pressedSegment =
          !onSelected && index != null && widget.segments[index].enabled
              ? index
              : null;
      _tracksSelection = _pressedSegment != null;
    });
  }

  void _trackSelection(Offset globalPosition) {
    final segment = _selectableSegmentAt(globalPosition);
    if (segment != _pressedSegment) setState(() => _pressedSegment = segment);
  }

  void _onPointerDown(PointerDownEvent event) {
    if (!mounted || _isDragging || _isTrackingDrag || _isHeld) return;
    _downSegment = _segmentIndexAt(event.position);
    _tracksSelection = false;
    _isTouchDelayed = delaysTouchForScroll(context, event);
    if (!_isTouchDelayed) _beginTouch();
  }

  void _onPointerUp(PointerUpEvent event) {
    if (!mounted || _isDragging) return;
    // A claimed hold or a drag reports its own end.
    final clearsPress = !_isHeld && !_isTrackingDrag && _pressedSegment != null;
    if (!_isDown && !clearsPress) return;
    setState(() {
      _isDown = false;
      if (clearsPress) _pressedSegment = null;
    });
  }

  void _onPointerCancel(PointerCancelEvent event) {
    if (!mounted) return;
    if (_isHeld && _isDragging) {
      // A claimed long press reports no cancel of its own.
      _onDragCancel();
    }
    if (_isDragging) return;
    setState(() {
      _isDown = false;
      _clearTouch();
    });
  }

  void _onHoldStart(LongPressStartDetails details) {
    _isHeld = true;
    _downSegment = _segmentIndexAt(details.globalPosition);
    _beginTouch();
  }

  void _onHoldMoveUpdate(LongPressMoveUpdateDetails details) {
    if (!_hasSelection || !_isDown) {
      if (_tracksSelection) _trackSelection(details.globalPosition);
      return;
    }
    final offset = details.offsetFromOrigin;
    final distance =
        widget.direction == Axis.horizontal ? offset.dx : offset.dy;
    // Same slop as the drag recognizer, so a resting finger doesn't pull the
    // pill off its segment.
    if (!_isDragging && distance.abs() < kTouchSlop) return;
    _onDragUpdate(DragUpdateDetails(globalPosition: details.globalPosition));
  }

  void _onHoldEnd(LongPressEndDetails details) {
    _isHeld = false;
    if (_isDragging) _onDragEnd(DragEndDetails(velocity: details.velocity));
    if (_tracksSelection) {
      _selectTracked(_selectableSegmentAt(details.globalPosition));
    }
  }

  /// Ends a touch that began on an unselected segment.
  void _selectTracked(int? segment) {
    setState(() {
      _pressedSegment = null;
      _tracksSelection = false;
      _isTrackingDrag = false;
    });
    if (segment != null) _onSegmentTap(segment);
  }

  void _onDragStart(DragStartDetails details) {
    if (!widget.enabled || !_hasSelection) return;
    // A swipe can win before the delayed touch has dimmed its segment.
    if (_isTouchDelayed && !_isHeld) _beginTouch();
    _isTrackingDrag = !_isDown;
  }

  void _onDragUpdate(DragUpdateDetails details) {
    if (!widget.enabled || !_hasSelection) return;
    if (_isTrackingDrag) {
      if (_tracksSelection) _trackSelection(details.globalPosition);
      return;
    }
    final nextAlignment =
        _getAlignmentFromGlobalPosition(details.globalPosition);
    setState(() {
      _isDown = true;
      _isDragging = true;
      _mainAlign = nextAlignment;
    });
  }

  void _onDragEnd(DragEndDetails details) {
    if (_isTrackingDrag) {
      _selectTracked(widget.enabled ? _pressedSegment : null);
      return;
    }
    if (!widget.enabled || !_hasSelection) {
      if (_isDragging || _isDown) {
        setState(() {
          _isDragging = false;
          _isDown = false;
        });
      }
      return;
    }
    final box = context.findRenderObject()! as RenderBox;
    final currentRelative = (_mainAlign + 1) / 2;
    final segmentWidth = 1.0 / widget.segments.length;
    final indicatorWidth = 1.0 / widget.segments.length;
    final draggableRange = 1.0 - indicatorWidth;
    final rawMainVelocity = widget.direction == Axis.horizontal
        ? details.velocity.pixelsPerSecond.dx
        : details.velocity.pixelsPerSecond.dy;
    final isRtlHorizontal = widget.direction == Axis.horizontal &&
        Directionality.of(context) == TextDirection.rtl;
    final mainVelocity = isRtlHorizontal ? -rawMainVelocity : rawMainVelocity;
    final mainExtent =
        widget.direction == Axis.horizontal ? box.size.width : box.size.height;
    final velocityX = (mainVelocity / mainExtent) / draggableRange;

    final targetSegmentIndex = DraggableIndicatorPhysics.computeTargetIndex(
      currentRelativeX: currentRelative,
      velocityX: velocityX,
      itemWidth: segmentWidth,
      itemCount: widget.segments.length,
    );

    final canSelect = widget.segments[targetSegmentIndex].enabled;
    final resolvedIndex = canSelect ? targetSegmentIndex : widget.selectedIndex;

    setState(() {
      _isDragging = false;
      _isDown = false;
      _mainAlign = _computeAlignmentForSegment(resolvedIndex);
      _travelDistance = 0;
    });

    if (canSelect && targetSegmentIndex != widget.selectedIndex) {
      try {
        widget.onSegmentSelected(targetSegmentIndex);
      } finally {
        _reconcileWithHost(targetSegmentIndex);
      }
    }
  }

  void _onDragCancel() {
    _isTrackingDrag = false;
    // The arena went to someone else, or to the tap, which carries its index.
    if (!_isHeld) _clearTouch();
    if (!widget.enabled || !_hasSelection) {
      if (_isDragging || _isDown) {
        setState(() {
          _isDragging = false;
          _isDown = false;
        });
      }
      return;
    }
    if (_isDragging) {
      final currentRelative = (_mainAlign + 1) / 2;
      final targetSegmentIndex = DraggableIndicatorPhysics.computeTargetIndex(
        currentRelativeX: currentRelative,
        velocityX: 0,
        itemWidth: 1.0 / widget.segments.length,
        itemCount: widget.segments.length,
      );
      final canSelect = widget.segments[targetSegmentIndex].enabled;
      final resolvedIndex =
          canSelect ? targetSegmentIndex : widget.selectedIndex;
      setState(() {
        _isDragging = false;
        _isDown = false;
        _mainAlign = _computeAlignmentForSegment(resolvedIndex);
        _travelDistance = 0;
      });
      if (canSelect && targetSegmentIndex != widget.selectedIndex) {
        try {
          widget.onSegmentSelected(targetSegmentIndex);
        } finally {
          _reconcileWithHost(targetSegmentIndex);
        }
      }
    } else {
      setState(() {
        _isDown = false;
        _mainAlign = _computeAlignmentForSegment(widget.selectedIndex);
      });
    }
  }

  void _onSegmentTap(int index) {
    if (!widget.enabled || !widget.segments[index].enabled) return;
    if (index != widget.selectedIndex) {
      widget.onSegmentSelected(index);
    }
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  static const double _kMinLensBleed = 24.0;

  /// How far outside the control a held touch may lift and still select.
  static const double _kReleaseReach = 70.0;

  // Springs of `UISegmentedControl`'s lens, fitted to its presentation frames
  // on the iOS 27.3 simulator.
  static final _travelSpring = SpringDescription.withDurationAndBounce(
    duration: const Duration(milliseconds: 385),
    bounce: 0.12,
  );
  static final _liftSpring =
      GlassSpring.smooth(duration: const Duration(milliseconds: 245));
  static final _lowerSpring =
      GlassSpring.smooth(duration: const Duration(milliseconds: 270));
  static final _fillReturnSpring =
      GlassSpring.smooth(duration: const Duration(milliseconds: 410));

  /// Share of the travel left when the lens starts to lower. UIKit lowers it
  /// about 225 ms into every travel, which [_travelSpring] maps to this share
  /// for any distance.
  static const double _kLowerAtRemaining = 0.07;

  /// `GRAD` axis values of the system font in an iOS 27 `UISegmentedControl`
  /// (`.SFUI-MediumG3` / `.SFUI-RegularG3`).
  static const double _kSelectedFontGrade = 448;
  static const double _kUnselectedFontGrade = 466;

  /// The native font grade, or null where the label may not use Apple's system
  /// font at its default weight: other fonts scale this axis differently.
  static List<FontVariation>? _systemFontGrade(
      double grade, TextStyle? override) {
    final isApple = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.macOS);
    if (!isApple ||
        override?.fontFamily != null ||
        override?.fontWeight != null) {
      return null;
    }
    return [FontVariation('GRAD', grade)];
  }

  static const _defaultDarkIndicatorColor =
      Color(0x4DEBEBF5); // rgba(235, 235, 245, 0.30)
  static const _defaultLightIndicatorShadow = [
    BoxShadow(
      color: Color(0x1F000000),
      blurRadius: 4,
      offset: Offset(0, 1),
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final isLight = GlassTheme.brightnessOf(context) == Brightness.light;
    final themeStyle = GlassTheme.maybeOf(context)?.data.style;
    final isIOS27Theme = themeStyle == GlassStyle.ios27;
    final isNativeTheme = isIOS27Theme || themeStyle == GlassStyle.ios26;
    final rawIndicatorColor = widget.indicatorColor ??
        (isLight ? CupertinoColors.white : _defaultDarkIndicatorColor);
    final indicatorColor =
        CupertinoDynamicColor.resolve(rawIndicatorColor, context);
    final effectiveIndicatorColor = widget.enabled
        ? indicatorColor
        : indicatorColor.withValues(alpha: indicatorColor.a * 0.5);
    final restingShadows =
        (!isNativeTheme && isLight && widget.indicatorColor == null)
            ? _defaultLightIndicatorShadow
            : null;
    final effectiveRestingShadows = widget.enabled
        ? restingShadows
        : restingShadows
            ?.map(
              (s) => s.copyWith(
                color: s.color.withValues(alpha: s.color.a * 0.5),
              ),
            )
            .toList(growable: false);
    final contentOpacity = widget.enabled ? 1.0 : 0.5;
    final hasSelection = _hasSelection;
    final canDrag = widget.enabled && hasSelection;

    // Indicator is slightly less rounded than the container to account for
    // the inset padding (2 px), unless explicitly overridden.
    // If the outer container is a perfect capsule (e.g. 9999.0), the indicator
    // is also a perfect capsule.
    final indicatorRadius = widget.indicatorBorderRadius ??
        (widget.borderRadius >= GlassDefaults.capsuleRadius
            ? GlassDefaults.capsuleRadius
            : (widget.borderRadius - 2.0)
                .clamp(0.0, GlassDefaults.capsuleRadius));

    final dynamicLabelColor = CupertinoDynamicColor.resolve(
      CupertinoTheme.of(context).textTheme.textStyle.color ??
          CupertinoColors.label,
      context,
    );

    final baseSelectedTextStyle = TextStyle(
      fontSize: 13,
      fontWeight: isIOS27Theme ? FontWeight.w500 : FontWeight.w600,
      fontVariations: isIOS27Theme
          ? _systemFontGrade(_kSelectedFontGrade, widget.selectedTextStyle)
          : null,
      color: dynamicLabelColor,
    ).merge(widget.selectedTextStyle);
    final restingSelectedTextColor = CupertinoDynamicColor.resolve(
      baseSelectedTextStyle.color ?? dynamicLabelColor,
      context,
    );
    final selectedTextStyle =
        baseSelectedTextStyle.copyWith(color: restingSelectedTextColor);

    final defaultUnselectedColor = isNativeTheme
        ? dynamicLabelColor
        : dynamicLabelColor.withValues(alpha: 0.6);
    final unselectedTextStyle = TextStyle(
      fontSize: 13,
      fontWeight: isNativeTheme ? FontWeight.w400 : FontWeight.w500,
      fontVariations: isIOS27Theme
          ? _systemFontGrade(_kUnselectedFontGrade, widget.unselectedTextStyle)
          : null,
      color: defaultUnselectedColor,
    ).merge(widget.unselectedTextStyle);
    final restingUnselectedTextColor = CupertinoDynamicColor.resolve(
      unselectedTextStyle.color ?? defaultUnselectedColor,
      context,
    );

    final restingSelectedIconColor = CupertinoDynamicColor.resolve(
      widget.selectedIconColor ?? restingSelectedTextColor,
      context,
    );
    final unselectedIconColor = CupertinoDynamicColor.resolve(
      widget.unselectedIconColor ?? restingUnselectedTextColor,
      context,
    );

    // Active-lens foreground contrast: as the solid resting pill dissolves into
    // the clear refractive glass lens (thickness: 0.0 → 0.15), an opaque
    // luminance-inverted pill (dark pill in Light Mode or light pill in Dark
    // Mode) automatically interpolates the selected text/icon color to
    // dynamicLabelColor unless overridden via activeSelectedColor.
    final isIndicatorInverted = widget.indicatorColor != null &&
        indicatorColor.a >= 0.5 &&
        (isLight
            ? indicatorColor.computeLuminance() < 0.5
            : indicatorColor.computeLuminance() > 0.5);
    final isTextColorInverted = isLight
        ? restingSelectedTextColor.computeLuminance() > 0.5
        : restingSelectedTextColor.computeLuminance() < 0.5;
    final isIconColorInverted = isLight
        ? restingSelectedIconColor.computeLuminance() > 0.5
        : restingSelectedIconColor.computeLuminance() < 0.5;
    final resolvedActiveSelectedColor = widget.activeSelectedColor != null
        ? CupertinoDynamicColor.resolve(widget.activeSelectedColor!, context)
        : null;
    final lensSelectedTextColor = resolvedActiveSelectedColor ??
        (isIndicatorInverted && isTextColorInverted
            ? dynamicLabelColor
            : restingSelectedTextColor);
    final lensSelectedIconColor = resolvedActiveSelectedColor ??
        (isIndicatorInverted && isIconColorInverted
            ? dynamicLabelColor
            : restingSelectedIconColor);
    final needsLensColorShift =
        lensSelectedTextColor != restingSelectedTextColor ||
            lensSelectedIconColor != restingSelectedIconColor;

    final configuredLens =
        widget.indicatorLens ?? IndicatorLensOptics.segmentedControl;
    final IndicatorLensOptics? nativeLens = configuredLens.enabled &&
            SegmentedControlContent.supportsNativeLens(quality: widget.quality)
        ? configuredLens
        : null;

    final Widget? unselectedVisuals = nativeLens != null
        ? IgnorePointer(
            child: ExcludeFocus(
              child: ExcludeSemantics(
                child: GlassControlledOpacity(
                  opacity: contentOpacity,
                  child: _buildVisualSegmentsFlex(
                    style: unselectedTextStyle,
                    iconColor: unselectedIconColor,
                  ),
                ),
              ),
            ),
          )
        : null;
    final Widget? restingSelectedVisuals = hasSelection && nativeLens != null
        ? GlassControlledOpacity(
            opacity: contentOpacity,
            child: _buildVisualSegmentsFlex(
              style: selectedTextStyle,
              iconColor: restingSelectedIconColor,
            ),
          )
        : null;

    final control = Listener(
      behavior: HitTestBehavior.opaque,
      // Raw pointer events fire BEFORE gesture recognizers and never compete
      // in the gesture arena, so the press shows on the very first event,
      // unless the touch may still scroll the page.
      onPointerDown: widget.enabled ? _onPointerDown : null,
      onPointerUp: widget.enabled ? _onPointerUp : null,
      onPointerCancel: widget.enabled ? _onPointerCancel : null,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        onHorizontalDragStart: canDrag && widget.direction == Axis.horizontal
            ? _onDragStart
            : null,
        onHorizontalDragUpdate: canDrag && widget.direction == Axis.horizontal
            ? _onDragUpdate
            : null,
        onHorizontalDragEnd:
            canDrag && widget.direction == Axis.horizontal ? _onDragEnd : null,
        onHorizontalDragCancel: canDrag && widget.direction == Axis.horizontal
            ? _onDragCancel
            : null,
        onVerticalDragStart:
            canDrag && widget.direction == Axis.vertical ? _onDragStart : null,
        onVerticalDragUpdate:
            canDrag && widget.direction == Axis.vertical ? _onDragUpdate : null,
        onVerticalDragEnd:
            canDrag && widget.direction == Axis.vertical ? _onDragEnd : null,
        onVerticalDragCancel:
            canDrag && widget.direction == Axis.vertical ? _onDragCancel : null,
        child: VelocitySpringBuilder(
          value: _mainAlign,
          teleportEpoch: _indicatorEpoch,
          springWhenActive: GlassSpring.interactive(),
          springWhenReleased: _travelSpring,
          active: _isDragging,
          builder: (context, value, velocity, _) {
            final alignment = widget.direction == Axis.horizontal
                ? AlignmentDirectional(value, 0)
                : Alignment(0, value);
            _shownAlign = value;
            if ((value - _mainAlign).abs() <=
                _travelDistance * _kLowerAtRemaining) {
              _travelDistance = 0;
            }
            final isLifted = hasSelection && (_isDown || _travelDistance > 0);

            // Native iOS jelly (see IndicatorJellyPhysics). Horizontal only;
            // the lead/trail values are directional, so mirror in RTL.
            final jellyPhysics =
                widget.indicatorJelly ?? IndicatorJellyPhysics.segmentedControl;
            return IndicatorJellyBuilder(
              target: _mainAlign,
              lead: value,
              itemCount: widget.segments.length,
              dragging: _isDragging,
              teleportEpoch: _indicatorEpoch,
              usePointVelocity: widget.direction == Axis.horizontal,
              physics: jellyPhysics,
              child: nativeLens != null
                  ? _buildSegmentsInteractionFlex()
                  : GlassControlledOpacity(
                      opacity: contentOpacity,
                      child: _buildSegmentsFlex(
                        selectedStyle: selectedTextStyle,
                        unselectedStyle: unselectedTextStyle,
                        selectedIconColor: restingSelectedIconColor,
                        unselectedIconColor: unselectedIconColor,
                        animateSelectedTextStyle: true,
                      ),
                    ),
              builder: (context, nativeJelly, segmentsChild) {
                final IndicatorJelly? jelly =
                    jellyPhysics.enabled && widget.direction == Axis.horizontal
                        ? (Directionality.of(context) == TextDirection.rtl
                            ? nativeJelly.mirrored
                            : nativeJelly)
                        : null;
                return _buildLensPhases(
                  isLifted: isLifted,
                  builder: (context, thickness, glassPhase, child) {
                    final isPremiumQuality =
                        widget.quality == GlassQuality.premium;
                    if (nativeLens != null) {
                      if (!hasSelection) {
                        return Stack(
                          clipBehavior: Clip.none,
                          children: [
                            unselectedVisuals!,
                            KeyedSubtree(
                              key: const ValueKey<String>(
                                  'segments_interaction'),
                              child: child!,
                            ),
                          ],
                        );
                      }

                      final isResting = !isLifted &&
                          thickness <= 0.001 &&
                          glassPhase <= 0.001;
                      final clipBehavior = isResting
                          ? Clip.antiAlias
                          : Clip.antiAliasWithSaveLayer;
                      final textDirection = Directionality.of(context);
                      final resolvedAlignment =
                          alignment.resolve(textDirection);
                      final resolvedExpansion =
                          widget.indicatorExpansion.resolve(textDirection);
                      final maxExpansion = math.max(
                        math.max(
                            resolvedExpansion.left, resolvedExpansion.right),
                        math.max(
                            resolvedExpansion.top, resolvedExpansion.bottom),
                      );
                      final lensBleed =
                          math.max(_kMinLensBleed, maxExpansion + 12.0);
                      final classicTransform =
                          DraggableIndicatorPhysics.buildJellyTransform(
                        velocity: widget.direction == Axis.horizontal
                            ? Offset(velocity, 0)
                            : Offset(0, velocity),
                        maxDistortion: 0.8,
                        velocityScale: 10,
                      );
                      final selectedClipper = JellyClipper(
                        itemCount: widget.segments.length,
                        alignment: resolvedAlignment,
                        direction: widget.direction,
                        thickness: thickness,
                        expansion: resolvedExpansion,
                        transform: classicTransform,
                        jelly: jelly,
                        borderRadius: indicatorRadius,
                        indicatorPadding: EdgeInsets.zero,
                        cellInset: widget.indicatorInset,
                      );
                      final inverseClipper = JellyClipper(
                        itemCount: widget.segments.length,
                        alignment: resolvedAlignment,
                        direction: widget.direction,
                        thickness: thickness,
                        expansion: resolvedExpansion,
                        transform: classicTransform,
                        jelly: jelly,
                        borderRadius: indicatorRadius,
                        indicatorPadding: EdgeInsets.zero,
                        cellInset: widget.indicatorInset,
                        inverse: true,
                      );
                      final Widget selectedOverlayChild =
                          (needsLensColorShift && glassPhase > 0.0)
                              ? GlassControlledOpacity(
                                  opacity: contentOpacity,
                                  child: _buildVisualSegmentsFlex(
                                    style: selectedTextStyle.copyWith(
                                      color: Color.lerp(
                                        restingSelectedTextColor,
                                        lensSelectedTextColor,
                                        glassPhase,
                                      ),
                                    ),
                                    iconColor: Color.lerp(
                                      restingSelectedIconColor,
                                      lensSelectedIconColor,
                                      glassPhase,
                                    )!,
                                  ),
                                )
                              : restingSelectedVisuals!;

                      return Stack(
                        clipBehavior: Clip.none,
                        children: [
                          // Pass 1 — solid resting pill below labels.
                          AnimatedGlassIndicator(
                            velocity: velocity,
                            jelly: jelly,
                            itemCount: widget.segments.length,
                            alignment: alignment,
                            direction: widget.direction,
                            thickness: thickness,
                            quality: widget.quality,
                            fillOpacity: 1.0 - glassPhase,
                            cellInset: widget.indicatorInset,
                            indicatorColor: effectiveIndicatorColor,
                            isBackgroundIndicator: false,
                            allowDefaultTabSelection: false,
                            borderRadius: indicatorRadius,
                            paintBackground: true,
                            paintGlass: false,
                            shadows: effectiveRestingShadows,
                            settings: widget.indicatorSettings,
                            pinchStrength: widget.indicatorPinchStrength,
                            expansion: widget.indicatorExpansion,
                            backgroundKey: widget.backgroundKey,
                          ),
                          // Pass 2 — unselected visuals outside the lens
                          // (inverse-clipped, non-interactive so the selected
                          // segment's hit-testing and focus ring are never
                          // punched out by the inverse clip).
                          ClipPath(
                            clipBehavior: Clip.antiAlias,
                            clipper: inverseClipper,
                            child: unselectedVisuals!,
                          ),
                          // Pass 2.5 — unclipped interactive hit-test, keyboard
                          // focus, and semantics layer across all segments.
                          KeyedSubtree(
                            key: const ValueKey<String>('segments_interaction'),
                            child: child!,
                          ),
                          // Pass 3 — glass lens with native backdrop warp
                          // (inner shadow painted above warped content below).
                          AnimatedGlassIndicator(
                            velocity: velocity,
                            jelly: jelly,
                            itemCount: widget.segments.length,
                            alignment: alignment,
                            direction: widget.direction,
                            thickness: thickness,
                            quality: widget.quality,
                            fillOpacity: 1.0 - glassPhase,
                            cellInset: widget.indicatorInset,
                            indicatorColor: indicatorColor,
                            isBackgroundIndicator: false,
                            allowDefaultTabSelection: false,
                            borderRadius: indicatorRadius,
                            paintBackground: false,
                            paintGlass: true,
                            paintInnerShadow: false,
                            lensOptics: nativeLens,
                            settings: widget.indicatorSettings,
                            pinchStrength: widget.indicatorPinchStrength,
                            expansion: widget.indicatorExpansion,
                            backgroundKey: widget.backgroundKey,
                          ),
                          // Pass 4 — selected-style segments warped through
                          // lens_content_warp.frag above the glass.
                          Positioned(
                            left: -lensBleed,
                            top: -lensBleed,
                            right: -lensBleed,
                            bottom: -lensBleed,
                            child: IgnorePointer(
                              child: ExcludeFocus(
                                child: ExcludeSemantics(
                                  child: LensContentWarp(
                                    optics: nativeLens,
                                    lift: glassPhase,
                                    clipBehavior: clipBehavior,
                                    backdrop: isLight
                                        ? const Color(0xFFF5F5F7)
                                        : const Color(0xFF2A2A2C),
                                    lensGeometry: (size) {
                                      final lens = selectedClipper.lensGeometry(
                                        Size(
                                          size.width - 2 * lensBleed,
                                          size.height - 2 * lensBleed,
                                        ),
                                      );
                                      return (
                                        rrect: lens.rrect.shift(
                                          Offset(lensBleed, lensBleed),
                                        ),
                                        transform: Matrix4.translationValues(
                                          lensBleed,
                                          lensBleed,
                                          0,
                                        )
                                          ..multiply(lens.transform)
                                          ..translateByDouble(
                                            -lensBleed,
                                            -lensBleed,
                                            0,
                                            1,
                                          ),
                                      );
                                    },
                                    child: Padding(
                                      padding: EdgeInsets.all(lensBleed),
                                      child: selectedOverlayChild,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          // Pass 5 — lens inner shadow on top of warped content
                          // (only mounted while lifted for zero idle overhead).
                          if (glassPhase > 0.05)
                            AnimatedGlassIndicator(
                              velocity: velocity,
                              jelly: jelly,
                              itemCount: widget.segments.length,
                              alignment: alignment,
                              direction: widget.direction,
                              thickness: thickness,
                              quality: widget.quality,
                              fillOpacity: 1.0 - glassPhase,
                              cellInset: widget.indicatorInset,
                              indicatorColor: indicatorColor,
                              isBackgroundIndicator: false,
                              allowDefaultTabSelection: false,
                              borderRadius: indicatorRadius,
                              paintBackground: false,
                              paintGlass: false,
                              paintInnerShadow: true,
                              settings: widget.indicatorSettings,
                              pinchStrength: widget.indicatorPinchStrength,
                              expansion: widget.indicatorExpansion,
                              backgroundKey: widget.backgroundKey,
                            ),
                        ],
                      );
                    }

                    // The label isn't clipped to the lens here, so it must not
                    // take its resting color before the pill has reached it.
                    final labelGlassPhase =
                        _travelDistance > 0 ? 1.0 : glassPhase;
                    final effectiveSegmentsChild =
                        (needsLensColorShift && labelGlassPhase > 0.0)
                            ? GlassControlledOpacity(
                                opacity: contentOpacity,
                                child: _buildSegmentsFlex(
                                  selectedStyle: selectedTextStyle.copyWith(
                                    color: Color.lerp(
                                      restingSelectedTextColor,
                                      lensSelectedTextColor,
                                      labelGlassPhase,
                                    ),
                                  ),
                                  unselectedStyle: unselectedTextStyle,
                                  selectedIconColor: Color.lerp(
                                    restingSelectedIconColor,
                                    lensSelectedIconColor,
                                    labelGlassPhase,
                                  )!,
                                  unselectedIconColor: unselectedIconColor,
                                  animateSelectedTextStyle: false,
                                ),
                              )
                            : child!;

                    return Stack(
                      clipBehavior: Clip.none,
                      children: [
                        // Pass 1 — solid background pill, always below labels.
                        // For non-premium quality the glass effect is also included
                        // here (single-pass, cheaper path).
                        if (hasSelection)
                          AnimatedGlassIndicator(
                            velocity: velocity,
                            jelly: jelly,
                            itemCount: widget.segments.length,
                            alignment: alignment,
                            direction: widget.direction,
                            thickness: thickness,
                            quality: widget.quality,
                            fillOpacity: 1.0 - glassPhase,
                            cellInset: widget.indicatorInset,
                            indicatorColor: effectiveIndicatorColor,
                            isBackgroundIndicator: false,
                            allowDefaultTabSelection: false,
                            borderRadius: indicatorRadius,
                            paintBackground: true,
                            paintGlass: !isPremiumQuality,
                            shadows: effectiveRestingShadows,
                            settings: widget.indicatorSettings,
                            pinchStrength: widget.indicatorPinchStrength,
                            expansion: widget.indicatorExpansion,
                            backgroundKey: widget.backgroundKey,
                          ),
                        // Segment labels paint between the two indicator passes so
                        // the premium glass layer above can refract them.
                        KeyedSubtree(
                          key: const ValueKey<String>('segments_content'),
                          child: effectiveSegmentsChild,
                        ),
                        // Pass 2 (premium only) — glass-only pass rendered ABOVE
                        // the labels so the shader samples and refracts them,
                        // matching the iOS 26 refraction seen in GlassTabBar.
                        if (hasSelection && isPremiumQuality)
                          AnimatedGlassIndicator(
                            velocity: velocity,
                            jelly: jelly,
                            itemCount: widget.segments.length,
                            alignment: alignment,
                            direction: widget.direction,
                            thickness: thickness,
                            quality: widget.quality,
                            fillOpacity: 1.0 - glassPhase,
                            cellInset: widget.indicatorInset,
                            indicatorColor: indicatorColor,
                            isBackgroundIndicator: false,
                            allowDefaultTabSelection: false,
                            borderRadius: indicatorRadius,
                            paintBackground: false,
                            paintGlass: true,
                            settings: widget.indicatorSettings,
                            pinchStrength: widget.indicatorPinchStrength,
                            expansion: widget.indicatorExpansion,
                            backgroundKey: widget.backgroundKey,
                          ),
                      ],
                    );
                  },
                  child: segmentsChild,
                );
              }, // IndicatorJellyBuilder builder
            ); // IndicatorJellyBuilder
          },
        ),
      ),
    );

    return RawGestureDetector(
      excludeFromSemantics: true,
      gestures: {
        if (widget.enabled)
          ScrollTouchDelayRecognizer:
              GestureRecognizerFactoryWithHandlers<ScrollTouchDelayRecognizer>(
            () =>
                ScrollTouchDelayRecognizer(context: context, debugOwner: this),
            (instance) => instance
              ..onLongPressStart = _onHoldStart
              ..onLongPressMoveUpdate = _onHoldMoveUpdate
              ..onLongPressEnd = _onHoldEnd,
          ),
      },
      child: control,
    );
  }

  /// Animates how far the lens has grown (`thickness`) and how far its fill has
  /// given way to clear glass (`glassPhase`, 0 = solid pill, 1 = clear glass).
  ///
  /// UIKit shrinks the lens faster than it brings the fill back, so the two run
  /// on their own springs.
  Widget _buildLensPhases({
    required bool isLifted,
    required Widget? child,
    required Widget Function(
      BuildContext context,
      double thickness,
      double glassPhase,
      Widget? child,
    ) builder,
  }) {
    final value = isLifted ? 1.0 : 0.0;
    return SpringBuilder(
      spring: isLifted ? _liftSpring : _lowerSpring,
      value: value,
      child: child,
      builder: (context, thickness, child) => SpringBuilder(
        spring: isLifted ? _liftSpring : _fillReturnSpring,
        value: value,
        child: child,
        builder: (context, phase, child) =>
            builder(context, thickness, phase.clamp(0.0, 1.0), child),
      ),
    );
  }

  // ── Segment content builder ───────────────────────────────────────────────

  Widget _buildSegmentsFlex({
    required TextStyle selectedStyle,
    required TextStyle unselectedStyle,
    required Color selectedIconColor,
    required Color unselectedIconColor,
    required bool animateSelectedTextStyle,
  }) {
    return Flex(
      direction: widget.direction,
      children: [
        for (var i = 0; i < widget.segments.length; i++)
          Expanded(
            child: RepaintBoundary(
              child: GestureDetector(
                excludeFromSemantics: true,
                onTap: widget.enabled ? () => _onSegmentTap(i) : null,
                behavior: HitTestBehavior.opaque,
                child: GlassFocusRegion(
                  enabled: widget.enabled && widget.segments[i].enabled,
                  isButton: true,
                  tracksSelection: true,
                  isSelected: widget.selectedIndex == i,
                  semanticLabel: widget.segments[i].semanticLabel ??
                      widget.segments[i].label,
                  onKeyboardActivate:
                      widget.enabled && widget.segments[i].enabled
                          ? () => _onSegmentTap(i)
                          : null,
                  semanticOnTap: widget.enabled && widget.segments[i].enabled
                      ? () => _onSegmentTap(i)
                      : null,
                  shape: const LiquidRoundedRectangle(borderRadius: 8.0),
                  child: Center(
                    child: IgnorePointer(
                      ignoring: !widget.segments[i].enabled,
                      child: Opacity(
                        opacity: widget.segments[i].enabled ? 1.0 : 0.38,
                        child: _dimWhilePressed(
                          i,
                          child: _buildSegmentContent(
                            widget.segments[i],
                            isSelected: widget.selectedIndex == i,
                            selectedStyle: selectedStyle,
                            unselectedStyle: unselectedStyle,
                            selectedIconColor: selectedIconColor,
                            unselectedIconColor: unselectedIconColor,
                            animateStyle: !(widget.selectedIndex == i &&
                                !animateSelectedTextStyle),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// Unclipped interactive hit-test, focus, and semantics layer used when
  /// two-layer [LensContentWarp] paints the segment visuals separately.
  ///
  /// Keeping hit-testing and [GlassFocusRegion] outside the inverse [ClipPath]
  /// ensures pressing directly on the selected segment still triggers pointer
  /// events, drags, hover highlights, focus rings, and VoiceOver hit-testing.
  Widget _buildSegmentsInteractionFlex() {
    return Flex(
      direction: widget.direction,
      children: [
        for (var i = 0; i < widget.segments.length; i++)
          Expanded(
            child: GestureDetector(
              excludeFromSemantics: true,
              onTap: widget.enabled ? () => _onSegmentTap(i) : null,
              behavior: HitTestBehavior.opaque,
              child: GlassFocusRegion(
                enabled: widget.enabled && widget.segments[i].enabled,
                isButton: true,
                tracksSelection: true,
                isSelected: widget.selectedIndex == i,
                semanticLabel: widget.segments[i].semanticLabel ??
                    widget.segments[i].label,
                onKeyboardActivate: widget.enabled && widget.segments[i].enabled
                    ? () => _onSegmentTap(i)
                    : null,
                semanticOnTap: widget.enabled && widget.segments[i].enabled
                    ? () => _onSegmentTap(i)
                    : null,
                shape: const LiquidRoundedRectangle(borderRadius: 8.0),
                child: const SizedBox.expand(),
              ),
            ),
          ),
      ],
    );
  }

  /// Builds a pure visual (non-interactive, non-semantic) segment strip used
  /// for both the inverse-clipped unselected layer and the [LensContentWarp]
  /// selected overlay.
  Widget _buildVisualSegmentsFlex({
    required TextStyle style,
    required Color iconColor,
  }) {
    return Flex(
      direction: widget.direction,
      children: [
        for (var i = 0; i < widget.segments.length; i++)
          Expanded(
            child: Center(
              child: Opacity(
                opacity: widget.segments[i].enabled ? 1.0 : 0.38,
                child: _dimWhilePressed(
                  i,
                  child: _buildSegmentContent(
                    widget.segments[i],
                    isSelected: true,
                    selectedStyle: style,
                    unselectedStyle: style,
                    selectedIconColor: iconColor,
                    unselectedIconColor: iconColor,
                    animateStyle: false,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// Fades the label under a held touch, with the timing of the native control.
  Widget _dimWhilePressed(int index, {required Widget child}) {
    return AnimatedOpacity(
      opacity: _pressedSegment == index ? 0.2 : 1.0,
      duration: const Duration(milliseconds: 350),
      curve: Curves.easeOut,
      child: child,
    );
  }

  /// Builds the content for a single segment — label only, icon only, or both.
  Widget _buildSegmentContent(
    GlassSegment tab, {
    required bool isSelected,
    required TextStyle selectedStyle,
    required TextStyle unselectedStyle,
    required Color selectedIconColor,
    required Color unselectedIconColor,
    required bool animateStyle,
  }) {
    final style = isSelected ? selectedStyle : unselectedStyle;
    final iconColor = isSelected ? selectedIconColor : unselectedIconColor;
    final styleDuration =
        animateStyle ? const Duration(milliseconds: 200) : Duration.zero;
    final hasLabel = tab.label != null && tab.label!.isNotEmpty;
    final hasIcon = tab.icon != null;

    if (hasIcon && hasLabel) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconTheme(
            data: IconThemeData(
              color: iconColor,
              size: 16,
            ),
            child: tab.icon!,
          ),
          const SizedBox(height: 2),
          AnimatedDefaultTextStyle(
            duration: styleDuration,
            style: style,
            child: Text(
              tab.label!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      );
    }

    if (hasIcon) {
      return IconTheme(
        data: IconThemeData(color: iconColor, size: 20),
        child: tab.icon!,
      );
    }

    return AnimatedDefaultTextStyle(
      duration: styleDuration,
      style: style,
      child: Text(
        tab.label ?? '',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}
