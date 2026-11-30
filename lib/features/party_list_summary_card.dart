import 'package:flutter/material.dart';

/// Foldable, live totals for the currently visible party list.
class PartyListSummaryCard extends StatefulWidget {
  final List<Map<String, Object?>> rows;
  final String partyType;
  final String title;
  final bool showDiesel;
  const PartyListSummaryCard({required this.rows, required this.partyType,
    required this.title, required this.showDiesel, super.key});
  @override
  State<PartyListSummaryCard> createState() => _PartyListSummaryCardState();
}

class _PartyListSummaryCardState extends State<PartyListSummaryCard> {
  bool expanded = false;
  String _money(int n) => n.toString().replaceAllMapped(RegExp(r'\\B(?=(\\d{3})+(?!\\d))'), (_) => ',');
  String _liters(double n) => n.abs().toStringAsFixed(2).replaceFirst(RegExp(r'\\.?0+$'), '').replaceAllMapped(RegExp(r'\\B(?=(\\d{3})+(?!\\d))'), (_) => ',');

  @override
  Widget build(BuildContext context) {
    final beneficiary = widget.partyType == 'beneficiary';
    int hasCash = 0, owesCash = 0;
    double hasDiesel = 0, owesDiesel = 0;
    for (final row in widget.rows) {
      final balance = (row['balance'] as num?)?.round() ?? 0;
      // Beneficiary balance: positive= عليه, negative=له. Worker/partner: reversed.
      final credit = beneficiary ? balance < 0 : balance > 0;
      if (credit) hasCash += balance.abs();
      else if (balance != 0) owesCash += balance.abs();
      if (widget.showDiesel) {
        final fuel = (row['party_diesel_balance'] as num?)?.toDouble() ?? 0;
        if (fuel > 0) hasDiesel += fuel;
        if (fuel < 0) owesDiesel += fuel.abs();
      }
    }
    final cs = Theme.of(context).colorScheme;
    final green = Colors.green.shade700;
    final red = cs.error;
    Widget chip(IconData icon, String label, String value, Color color) =>
      Container(padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
        decoration: BoxDecoration(color: color.withValues(alpha: .08),
          border: Border.all(color: color.withValues(alpha: .18)),
          borderRadius: BorderRadius.circular(13)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 15, color: color), const SizedBox(width: 4),
          Text('${label}: ${value}', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: color)),
        ]));
    Widget cell(String label, String value, IconData icon, Color color) =>
      Expanded(child: Container(padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 5),
        decoration: BoxDecoration(color: color.withValues(alpha: .07), borderRadius: BorderRadius.circular(12)),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 16, color: color), const SizedBox(height: 4),
          Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 10, color: cs.onSurfaceVariant)),
          Text(value, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w900, color: color)),
        ])));
    return Padding(padding: const EdgeInsets.only(top: 8, bottom: 2),
      child: Material(color: cs.surface, elevation: 4, shadowColor: cs.shadow.withValues(alpha: .12),
        borderRadius: BorderRadius.circular(20),
        child: Container(decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: cs.outlineVariant.withValues(alpha: .55)),
          gradient: LinearGradient(begin: Alignment.topRight, end: Alignment.bottomLeft,
            colors: [cs.primary.withValues(alpha: .045), cs.surface]),
        ), child: Column(mainAxisSize: MainAxisSize.min, children: [
          InkWell(borderRadius: BorderRadius.circular(20), onTap: () => setState(() => expanded = !expanded),
            child: Padding(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              child: Row(children: [
                Container(width: 34, height: 34, decoration: BoxDecoration(color: cs.primary.withValues(alpha: .11), borderRadius: BorderRadius.circular(11)),
                  child: Icon(Icons.insights_rounded, color: cs.primary, size: 18)),
                const SizedBox(width: 8), Expanded(child: Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13))),
                Text('${widget.rows.length}', style: TextStyle(fontWeight: FontWeight.w900, color: cs.primary, fontSize: 16)),
                const SizedBox(width: 3), Icon(expanded ? Icons.keyboard_arrow_down_rounded : Icons.keyboard_arrow_up_rounded, color: cs.onSurfaceVariant),
              ]))),
          Padding(padding: const EdgeInsets.fromLTRB(9, 0, 9, 9),
            child: Wrap(alignment: WrapAlignment.center, spacing: 6, runSpacing: 6, children: [
              chip(Icons.arrow_downward_rounded, 'له', _money(hasCash), green),
              chip(Icons.arrow_upward_rounded, 'عليه', _money(owesCash), red),
              if (widget.showDiesel) chip(Icons.local_gas_station_rounded, 'ديزل له', '${_liters(hasDiesel)} لتر', green),
              if (widget.showDiesel) chip(Icons.water_drop_rounded, 'ديزل عليه', '${_liters(owesDiesel)} لتر', red),
            ])),
          if (expanded) Padding(padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
            child: Container(width: double.infinity, padding: const EdgeInsets.all(9),
              decoration: BoxDecoration(color: cs.surfaceContainerHighest.withValues(alpha: .4), borderRadius: BorderRadius.circular(14)),
              child: Column(children: [
                Row(children: [
                  cell('العدد', '${widget.rows.length}', Icons.people_alt_rounded, cs.primary),
                  const SizedBox(width: 7), cell('إجمالي له', _money(hasCash), Icons.account_balance_wallet_rounded, green),
                  const SizedBox(width: 7), cell('إجمالي عليه', _money(owesCash), Icons.receipt_long_rounded, red),
                ]),
                if (widget.showDiesel) ...[const SizedBox(height: 7), Row(children: [
                  cell('ديزل له', '${_liters(hasDiesel)} لتر', Icons.local_gas_station_rounded, green),
                  const SizedBox(width: 7), cell('ديزل عليه', '${_liters(owesDiesel)} لتر', Icons.water_drop_rounded, red),
                ])],
              ]))),
        ]))));
  }
}
