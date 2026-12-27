import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lumina_read/core/storage/library_backup_service.dart';
import 'package:lumina_read/features/library/storage_backup_sheets.dart';

void main() {
  testWidgets('narrow restore dialog fits all policies', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    for (final policy in RestoreConflictPolicy.values) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AlertDialog(
              scrollable: true,
              content: SizedBox(
                width: 440,
                child: RestorePolicySelector(
                  key: ValueKey(policy),
                  policy: policy,
                  onChanged: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
  });
}
