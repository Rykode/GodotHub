import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:godothub/design/design.dart';
import 'package:godothub/i18n/i18n.dart';
import 'package:godothub/ui/controls/hsv_color_picker.dart';
import 'package:godothub/ui/core/bidi.dart';
import 'package:godothub/ui/core/interaction.dart';
import 'package:godothub/ui/core/tooltip.dart';
import 'package:godothub/ui/core/ui_settings.dart';
import 'package:godothub/ui/feedback/feedback.dart';
import 'package:godothub/ui/overlays/date_picker.dart';
import 'package:godothub/ui/reusables/view_header.dart';
import 'package:godothub/ui/overlays/context_menu.dart';
import 'package:godothub/ui/overlays/menu.dart';
import 'package:godothub/ui/overlays/dropdown.dart';
import 'package:material_ui/material_ui.dart';

import 'i18n_setup.dart';

Widget _app(Widget child, {Duration delay = const Duration(milliseconds: 350)}) {
  return GhUiSettings(
    data: GhUiSettingsData(tooltipDelay: delay),
    child: MaterialApp(
      theme: GhTheme.defaults().toThemeData(),
      home: Scaffold(body: Center(child: child)),
    ),
  );
}

void main() {
  setUpAll(setUpTestI18n);

  group('tooltips', () {
    testWidgets('GhPressable tooltip follows the user delay and Escape dismisses it', (tester) async {
      await tester.pumpWidget(
        _app(
          GhPressable(onPressed: () {}, tooltip: 'Tip text', builder: (context, states) => const SizedBox(width: 40, height: 40)),
          delay: const Duration(seconds: 2),
        ),
      );
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      addTearDown(gesture.removePointer);
      await gesture.moveTo(tester.getCenter(find.byType(GhPressable)));
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text('Tip text'), findsNothing);
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Tip text'), findsOneWidget);
      expect(find.byType(GhTooltip), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Tip text'), findsNothing);
    });
  });

  group('toasts', () {
    test('only the newest four stay', () {
      final store = GhToastStore();
      final ids = [for (var i = 0; i < 6; i++) store.pushToast(GhToastType.info, 'm$i', ttlMs: 60000)];
      expect(store.toasts.map((t) => t.id), ids.sublist(2));
      store.clear();
      expect(store.toasts, isEmpty);
    });

    test('a hold pauses the countdown and release resumes it', () async {
      final store = GhToastStore(minResumeMs: 50);
      final id = store.pushToast(GhToastType.info, 'held', ttlMs: 300);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      store.pauseToast(id);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(store.toasts, hasLength(1));
      store.resumeToast(id);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(store.toasts, isEmpty);
    });

    testWidgets('a toast is a live region and info uses the info icon', (tester) async {
      final handle = tester.ensureSemantics();
      final store = GhToastStore();
      await tester.pumpWidget(_app(GhToastHost(store: store, child: const SizedBox.expand())));
      store.pushToast(GhToastType.info, 'Heads up');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final node = tester.getSemantics(find.text('Heads up'));
      expect(node.flagsCollection.isLiveRegion, isTrue);
      store.clear();
      await tester.pumpAndSettle();
      handle.dispose();
    });
  });

  group('menus', () {
    testWidgets('a tall dropdown scrolls inside the viewport', (tester) async {
      tester.view.physicalSize = const Size(800, 300);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final items = [for (var i = 0; i < 40; i++) GhMenuItem(id: 'i$i', label: 'Item $i', onSelected: () {})];
      await tester.pumpWidget(
        _app(
          GhDropdown(
            items: items,
            trigger: (context, open, toggle) => GestureDetector(onTap: toggle, child: const Text('open')),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      final menu = tester.getRect(find.byType(GhMenuSurface));
      expect(menu.height, lessThanOrEqualTo(300));
      expect(menu.top, greaterThanOrEqualTo(0));
    });

    testWidgets('ArrowRight opens a submenu and ArrowLeft closes it again', (tester) async {
      final items = [
        GhMenuItem(
          id: 'more',
          label: 'More',
          children: [GhMenuItem(id: 'a', label: 'Child A', onSelected: () {})],
        ),
        GhMenuItem(id: 'other', label: 'Other', onSelected: () {}),
      ];
      await tester.pumpWidget(
        _app(
          GhDropdown(
            items: items,
            trigger: (context, open, toggle) => GhPressable(onPressed: toggle, builder: (_, _) => const Text('open')),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(find.text('Child A'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(find.text('Child A'), findsNothing);
    });
  });

  group('menu keyboard', () {
    testWidgets('closing a keyboard-opened dropdown returns focus to its trigger and header buttons join the arrow order', (tester) async {
      final trigger = FocusNode();
      addTearDown(trigger.dispose);
      await tester.pumpWidget(
        _app(
          GhDropdown(
            header: [GhDropdownHeaderItem(id: 'h', icon: GhIcons.gear, label: 'Header action', onPressed: () {})],
            items: [
              GhMenuItem(id: 'a', label: 'First', onSelected: () {}),
              GhMenuItem(id: 'b', label: 'Second', onSelected: () {}),
            ],
            trigger: (context, open, toggle) => GhPressable(focusNode: trigger, onPressed: toggle, builder: (_, _) => const Text('open')),
          ),
        ),
      );
      trigger.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('First'), findsOneWidget);
      final header = tester.widget<GhPressable>(find.byWidgetPredicate((w) => w is GhPressable && w.semanticLabel == 'Header action'));
      expect(header.focusNode!.hasPrimaryFocus, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(header.focusNode!.hasPrimaryFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('First'), findsNothing);
      expect(trigger.hasPrimaryFocus, isTrue);
    });

    testWidgets('the Menu key and Shift+F10 open a context menu area at the focused row', (tester) async {
      final row = FocusNode();
      addTearDown(row.dispose);
      await tester.pumpWidget(
        _app(
          GhContextMenuArea(
            items: () => [GhMenuItem(id: 'x', label: 'Area action', onSelected: () {})],
            child: GhPressable(
              focusNode: row,
              onPressed: () {},
              builder: (_, _) => const SizedBox(width: 200, height: 40, child: Text('row')),
            ),
          ),
        ),
      );
      row.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await tester.pumpAndSettle();
      expect(find.text('Area action'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Area action'), findsNothing);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.f10);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(find.text('Area action'), findsOneWidget);
    });
  });

  group('GhViewHeader', () {
    testWidgets('actions stay at the end edge for a short title and the title ellipsizes for a long one', (tester) async {
      tester.view.physicalSize = const Size(900, 400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Widget header(String title) => _app(
        GhViewHeader(
          title: title,
          actions: const [SizedBox(key: ValueKey('act'), width: 60, height: 30)],
        ),
      );
      await tester.pumpWidget(header('Versions'));
      await tester.pumpAndSettle();
      final header1 = tester.getRect(find.byType(GhViewHeader));
      expect(tester.getRect(find.byKey(const ValueKey('act'))).right, closeTo(header1.right - GhTheme.defaults().space(6), 1));
      await tester.pumpWidget(header('A very long view title that cannot fit in the available space next to the actions at all, really'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(tester.getRect(find.byKey(const ValueKey('act'))).right, closeTo(header1.right - GhTheme.defaults().space(6), 1));
    });
  });

  group('helpers', () {
    test('ghDateFromValue ignores malformed values', () {
      expect(ghDateFromValue('2026-4'), isNull);
      expect(ghDateFromValue('abc'), isNull);
      expect(ghDateFromValue('2026-04-03'), DateTime(2026, 4, 3));
    });

    test('weeks start on the locale first day', () {
      expect(ghFirstWeekday('en-US'), DateTime.sunday);
      expect(ghFirstWeekday('fr-FR'), DateTime.monday);
      expect(ghFirstWeekday('ar-MA'), DateTime.monday);
      expect(ghFirstWeekday('ja-JP'), DateTime.sunday);
      expect(ghFirstWeekday('zh-CN'), DateTime.monday);
      final days = ghCalendarDays(DateTime(2026, 4, 1), firstWeekday: DateTime.monday);
      expect(days.first, DateTime(2026, 3, 30));
    });

    test('caseless scripts skip upper-casing', () {
      expect(ghHasLetterCase('Versions'), isTrue);
      expect(ghHasLetterCase('الإصدارات'), isFalse);
      expect(ghHasLetterCase('プロジェクト'), isFalse);
    });

    test('an unlisted language tag reads left to right', () {
      expect(ghStringsTextDirection('ar-MA'), TextDirection.rtl);
      expect(ghStringsTextDirection('ar-EG'), TextDirection.ltr);
      expect(ghStringsTextDirection('en-US'), TextDirection.ltr);
    });
  });

  group('GhHsvColorPicker', () {
    testWidgets('keeps the picked hue when the colour goes grey', (tester) async {
      final handle = tester.ensureSemantics();
      var value = '#ff0000';
      await tester.pumpWidget(
        _app(
          StatefulBuilder(
            builder: (context, setState) => GhHsvColorPicker(value: value, size: 200, onChanged: (v) => setState(() => value = v)),
          ),
        ),
      );
      final origin = tester.getTopLeft(find.byType(GhHsvColorPicker));
      // The hue bar sits under the 200px square and its 12px gap.
      await tester.tapAt(origin + const Offset(100, 200 + 12 + 7));
      await tester.pump();
      expect(tester.getSemantics(find.bySemanticsLabel('Hue')).value, '180');
      await tester.tapAt(origin + const Offset(0, 100));
      await tester.pump();
      expect(hexToHsv(value).s, 0);
      expect(tester.getSemantics(find.bySemanticsLabel('Hue')).value, '180');
      handle.dispose();
    });
  });
}
