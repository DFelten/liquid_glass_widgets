import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:liquid_glass_widgets/src/widgets/interactive/segmented_control_internal.dart';
import 'package:liquid_glass_widgets/src/widgets/surfaces/lens_content_warp.dart';

const _labels = ['One', 'Two', 'Three', 'Four', 'Five'];
const _width = 370.0;
const _frame = Duration(milliseconds: 10);

class _Host extends StatefulWidget {
  const _Host({
    this.count = 3,
    this.inScrollView = false,
    this.padding = const EdgeInsets.all(2),
    this.style,
  });

  final int count;
  final bool inScrollView;
  final EdgeInsetsGeometry padding;
  final TextStyle? style;

  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  int selected = 0;
  final changes = <int>[];
  bool enabled = true;

  void setEnabled(bool value) => setState(() => enabled = value);

  @override
  Widget build(BuildContext context) {
    final control = SizedBox(
      width: _width,
      child: GlassSegmentedControl(
        segments: [
          for (final label in _labels.take(widget.count))
            GlassSegment(label: label),
        ],
        selectedIndex: selected,
        height: 32,
        enabled: enabled,
        quality: GlassQuality.premium,
        padding: widget.padding,
        selectedTextStyle: widget.style,
        unselectedTextStyle: widget.style,
        onSegmentSelected: (i) => setState(() {
          changes.add(i);
          selected = i;
        }),
      ),
    );
    return CupertinoApp(
      home: GlassTheme(
        data: const GlassThemeData.ios27(),
        child: Center(
          child: widget.inScrollView
              ? SingleChildScrollView(
                  child: SizedBox(
                    height: 2000,
                    child:
                        Align(alignment: Alignment.topCenter, child: control),
                  ),
                )
              : control,
        ),
      ),
    );
  }
}

/// The pill as drawn, in the control's coordinates.
Rect _pill(WidgetTester tester) {
  final warp = find.byType(LensContentWarp);
  final box = tester.renderObject<RenderBox>(warp);
  final geometry = tester.widget<LensContentWarp>(warp).lensGeometry(box.size);
  return MatrixUtils.transformRect(
    geometry.transform,
    geometry.rrect.outerRect,
  ).shift(box.localToGlobal(
    Offset.zero,
    ancestor: tester.renderObject(find.byType(GlassSegmentedControl)),
  ));
}

double _fill(WidgetTester tester) => tester
    .widgetList<AnimatedGlassIndicator>(find.byType(AnimatedGlassIndicator))
    .firstWhere((w) => w.paintBackground)
    .fillOpacity!;

Offset _segment(WidgetTester tester, int index, int count) {
  final box = tester.getRect(find.byType(GlassSegmentedControl));
  return Offset(
    box.left + box.width * (index + 0.5) / count,
    box.center.dy,
  );
}

double _pressOpacity(WidgetTester tester, String label) => tester
    .widgetList<AnimatedOpacity>(
      find.ancestor(
        of: find.text(label).first,
        matching: find.byType(AnimatedOpacity),
      ),
    )
    .fold(1.0, (value, w) => value * w.opacity);

/// Taps [to] and samples pill and fill every 10 ms from the release.
Future<List<(Rect, double)>> _travel(
  WidgetTester tester, {
  required int to,
  required int count,
}) async {
  await tester.tapAt(_segment(tester, to, count));
  await tester.pump();
  final frames = [(_pill(tester), _fill(tester))];
  for (var i = 0; i < 100; i++) {
    await tester.pump(_frame);
    frames.add((_pill(tester), _fill(tester)));
  }
  return frames;
}

void main() {
  setUp(() => SegmentedControlContent.debugNativeLensSupported = true);
  tearDown(() => SegmentedControlContent.debugNativeLensSupported = null);

  group('pill metrics at rest', () {
    for (final (count, width) in [(2, 181.0), (3, 119.3), (5, 70.0)]) {
      testWidgets('$count segments split the whole track', (tester) async {
        await tester.pumpWidget(_Host(count: count));
        await tester.pumpAndSettle();
        final pill = _pill(tester);
        expect(pill.left, closeTo(2, 0.1));
        expect(pill.width, closeTo(width, 0.1));
        expect(pill.height, closeTo(28, 0.1));
      });
    }

    testWidgets('padding beyond 2 pt insets the track', (tester) async {
      await tester.pumpWidget(const _Host(padding: EdgeInsets.all(4)));
      await tester.pumpAndSettle();
      final pill = _pill(tester);
      expect(pill.left, closeTo(4, 0.1));
      expect(pill.width, closeTo((_width - 4) / 3 - 4, 0.1));
      expect(pill.height, closeTo(24, 0.1));
    });
  });

  group('travel matches the UISegmentedControl measurements', () {
    // 90 % time and narrowest landing width, iOS 27.3 simulator.
    for (final (count, to, t90, squish) in [
      (2, 1, 276, 0.92),
      (3, 1, 268, 0.92),
      (3, 2, 258, 0.87),
      (5, 4, 236, 0.82),
    ]) {
      testWidgets('$count segments, 0 to $to', (tester) async {
        await tester.pumpWidget(_Host(count: count));
        await tester.pumpAndSettle();
        final rest = _pill(tester);
        final frames = await _travel(tester, to: to, count: count);
        await tester.pumpAndSettle();
        final end = _pill(tester);

        double progress((Rect, double) f) =>
            (f.$1.center.dx - rest.center.dx) /
            (end.center.dx - rest.center.dx);
        final reached = frames.indexWhere((f) => progress(f) >= 0.9) * 10;
        expect(reached, closeTo(t90, 30));
        // Soft start.
        expect(progress(frames[2]), lessThan(0.08));

        double peak(double Function((Rect, double)) of) =>
            frames.map(of).reduce((a, b) => a > b ? a : b);
        expect(peak(progress), inInclusiveRange(1.015, 1.045));
        expect(peak((f) => f.$1.height), inInclusiveRange(38, 39.5));
        expect(
          -peak((f) => -f.$1.width) / rest.width,
          closeTo(squish, 0.03),
        );
      });
    }

    testWidgets('fill cross-fades with the glass and returns on landing',
        (tester) async {
      await tester.pumpWidget(const _Host());
      await tester.pumpAndSettle();
      expect(_fill(tester), 1);
      final fill = [
        for (final f in await _travel(tester, to: 1, count: 3)) f.$2,
      ];
      expect(fill[3], greaterThan(0.75), reason: 'still visible at the start');
      expect(fill[20], lessThan(0.1), reason: 'glass while travelling');
      expect(fill[35], inInclusiveRange(0.35, 0.65), reason: 'landing');
      expect(fill[60], greaterThan(0.93));
      await tester.pumpAndSettle();
      expect(_fill(tester), 1);
    });
  });

  group('touch on an unselected segment', () {
    testWidgets('holding dims the label and selects on release',
        (tester) async {
      await tester.pumpWidget(const _Host());
      await tester.pumpAndSettle();
      final state = tester.state<_HostState>(find.byType(_Host));
      final rest = _pill(tester);

      final gesture = await tester.startGesture(_segment(tester, 2, 3));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 900));
      expect(state.changes, isEmpty);
      expect(_pill(tester), rest);
      expect(_pressOpacity(tester, 'Three'), closeTo(0.2, 0.01));

      await gesture.up();
      await tester.pumpAndSettle();
      expect(state.changes, [2]);
      expect(_pressOpacity(tester, 'Three'), 1);
    });

    for (final inScrollView in [false, true]) {
      testWidgets(
          'a swipe selects the segment under the release '
          '(scroll view: $inScrollView)', (tester) async {
        await tester.pumpWidget(_Host(inScrollView: inScrollView));
        await tester.pumpAndSettle();
        final state = tester.state<_HostState>(find.byType(_Host));
        final rest = _pill(tester);

        final gesture = await tester.startGesture(_segment(tester, 1, 3));
        for (var i = 1; i <= 4; i++) {
          await tester.pump(const Duration(milliseconds: 30));
          await gesture.moveBy(const Offset(_width / 12, 0));
        }
        await tester.pump();
        expect(_pill(tester), rest);
        expect(state.changes, isEmpty);

        await gesture.up();
        await tester.pumpAndSettle();
        expect(state.changes, [2]);
      });
    }

    testWidgets('disabling the control mid-swipe leaves it usable',
        (tester) async {
      await tester.pumpWidget(const _Host());
      await tester.pumpAndSettle();
      final state = tester.state<_HostState>(find.byType(_Host));

      final swipe = await tester.startGesture(_segment(tester, 1, 3));
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(milliseconds: 30));
        await swipe.moveBy(const Offset(20, 0));
      }
      state.setEnabled(false);
      await tester.pump();
      await swipe.up();
      state.setEnabled(true);
      await tester.pumpAndSettle();
      expect(state.changes, isEmpty);

      final hold = await tester.startGesture(_segment(tester, 2, 3));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(_pressOpacity(tester, 'Three'), closeTo(0.2, 0.01));
      await hold.up();
      await tester.pumpAndSettle();
      expect(state.changes, [2]);
    });

    testWidgets('dragging the selected pill still follows the finger',
        (tester) async {
      await tester.pumpWidget(const _Host());
      await tester.pumpAndSettle();
      final state = tester.state<_HostState>(find.byType(_Host));
      final rest = _pill(tester);

      final gesture = await tester.startGesture(_segment(tester, 0, 3));
      for (var i = 1; i <= 8; i++) {
        await tester.pump(const Duration(milliseconds: 30));
        await gesture.moveBy(const Offset(_width / 12, 0));
      }
      await tester.pump(const Duration(milliseconds: 300));
      expect(_pill(tester).center.dx, greaterThan(rest.center.dx + 150));
      expect(_fill(tester), lessThan(0.1));

      await gesture.up();
      await tester.pumpAndSettle();
      expect(state.changes, [2]);
    });
  });

  group('system font', () {
    // The selected label is drawn twice; the overlay comes last.
    TextStyle styleOf(WidgetTester tester, String label) => tester
        .widget<AnimatedDefaultTextStyle>(
          find
              .ancestor(
                of: find.text(label).last,
                matching: find.byType(AnimatedDefaultTextStyle),
              )
              .first,
        )
        .style;

    testWidgets('uses the native weights and grades on Apple platforms',
        (tester) async {
      await tester.pumpWidget(const _Host());
      await tester.pumpAndSettle();
      final selected = styleOf(tester, 'One');
      final unselected = tester
          .widget<AnimatedDefaultTextStyle>(
            find
                .ancestor(
                  of: find.text('Two').first,
                  matching: find.byType(AnimatedDefaultTextStyle),
                )
                .first,
          )
          .style;
      expect(selected.fontWeight, FontWeight.w500);
      expect(selected.fontVariations, const [FontVariation('GRAD', 448)]);
      expect(unselected.fontWeight, FontWeight.w400);
      expect(unselected.fontVariations, const [FontVariation('GRAD', 466)]);
    },
        variant: const TargetPlatformVariant(
            {TargetPlatform.iOS, TargetPlatform.macOS}));

    testWidgets('leaves other platforms ungraded', (tester) async {
      await tester.pumpWidget(const _Host());
      await tester.pumpAndSettle();
      expect(styleOf(tester, 'One').fontVariations, isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    for (final style in const [
      TextStyle(fontFamily: 'Custom'),
      TextStyle(fontWeight: FontWeight.w700),
    ]) {
      testWidgets('leaves $style ungraded', (tester) async {
        await tester.pumpWidget(_Host(style: style));
        await tester.pumpAndSettle();
        expect(styleOf(tester, 'One').fontVariations, isNull);
        expect(styleOf(tester, 'Two').fontVariations, isNull);
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
    }
  });
}
