import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

typedef InputDialogBuilder = Widget Function(
  BuildContext context,
  WidgetRef ref,
  DialogFields fields,
);

/// The result of showDialog can arrive before the exit animation finishes.
/// Keep editing state on the route until its final unmount.
Future<T?> showInputDialog<T>({
  required BuildContext context,
  required InputDialogBuilder builder,
}) => showDialog<T>(context: context, builder: (_) => _InputDialog(builder));

class _InputDialog extends ConsumerStatefulWidget {
  const _InputDialog(this.builder);
  final InputDialogBuilder builder;
  @override
  ConsumerState<_InputDialog> createState() => _InputDialogState();
}

abstract interface class DialogFields {
  TextEditingController controller(String key, {String? text});
}

class _InputDialogState extends ConsumerState<_InputDialog>
    implements DialogFields {
  final _controllers = <String, TextEditingController>{};

  @override
  TextEditingController controller(String key, {String? text}) =>
      _controllers.putIfAbsent(key, () => TextEditingController(text: text));

  @override
  Widget build(BuildContext context) => widget.builder(context, ref, this);

  @override
  void dispose() {
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }
}
