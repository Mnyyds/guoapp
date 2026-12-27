import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/source_modules.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/restricted_mode.dart';
import 'package:duanju_app/ui/modules/modules_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

class _ModuleRepository extends FakeRepository {
  _ModuleRepository(this.installed);

  List<SourceModule> installed;
  final uninstalled = <String>[];

  @override
  Future<List<SourceModule>> modules() async => List.of(installed);

  @override
  Future<void> uninstallModule(String id) async {
    uninstalled.add(id);
    installed = [
      for (final module in installed)
        if (module.id != id) module,
    ];
  }
}

void main() {
  testWidgets('long press then delete removes an installed module', (
    tester,
  ) async {
    restrictedEnabled.value = true;
    addTearDown(() => restrictedEnabled.value = false);
    final store = await openStore();
    final repository = _ModuleRepository([
      const SourceModule(id: 'demo', name: 'Demo', version: '1.0.0'),
    ]);
    await tester.pumpWidget(
      AppScope(
        repository: repository,
        formFactor: FormFactor.phone,
        child: MaterialApp(home: ModulesPage(store: store)),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Demo'), findsOneWidget);

    await tester.longPress(find.text('Demo'));
    await tester.pump();
    expect(find.text('删除'), findsOneWidget);

    await tester.tap(find.text('删除').first);
    await tester.pump();
    expect(find.text('删除模块「Demo」？'), findsOneWidget);

    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('删除'),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(repository.uninstalled, ['demo']);
    expect(find.text('Demo'), findsNothing);
  });
}
