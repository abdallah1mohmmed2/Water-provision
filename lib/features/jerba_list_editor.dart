import 'package:flutter/material.dart';

/// Inline editor for one or more plot/jerba labels. Values remain in the
/// existing jerba_number column, separated by a reserved delimiter so legacy
/// single values stay readable and sync-compatible.
class JerbaListEditor extends StatefulWidget {
  final String initialValue;
  final ValueChanged<String> onChanged;
  const JerbaListEditor({super.key, required this.initialValue, required this.onChanged});

  static List<String> decode(String? value) {
    final raw = (value ?? '').trim();
    if (raw.isEmpty) return const [];
    return raw.split('||').map((x) => x.trim()).where((x) => x.isNotEmpty).toSet().toList();
  }

  static String encode(Iterable<String> values) =>
      values.map((x) => x.trim()).where((x) => x.isNotEmpty).toSet().join('||');

  @override
  State<JerbaListEditor> createState() => _JerbaListEditorState();
}

class _JerbaListEditorState extends State<JerbaListEditor> {
  late List<String> values = JerbaListEditor.decode(widget.initialValue);
  final controller = TextEditingController();

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  void add() {
    final value = controller.text.trim();
    if (value.isEmpty || values.contains(value)) return;
    setState(() {
      values = [...values, value];
      controller.clear();
    });
    widget.onChanged(JerbaListEditor.encode(values));
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Text('الجِرَب (يمكن إضافة أكثر من واحدة)', style: TextStyle(fontWeight: FontWeight.w600)),
      const SizedBox(height: 6),
      Wrap(spacing: 6, runSpacing: 4, children: [
        for (final value in values)
          InputChip(
            label: Text(value),
            onDeleted: () {
              setState(() => values = values.where((x) => x != value).toList());
              widget.onChanged(JerbaListEditor.encode(values));
            },
          ),
      ]),
      Row(children: [
        Expanded(child: TextField(
          controller: controller,
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => add(),
          decoration: const InputDecoration(labelText: 'اسم الجربة', hintText: 'اكتب الاسم ثم اضغط إضافة'),
        )),
        IconButton(tooltip: 'إضافة جربة', onPressed: add, icon: const Icon(Icons.add_circle_outline)),
      ]),
    ],
  );
}
