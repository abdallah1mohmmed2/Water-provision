import 'package:flutter/material.dart';

import '../core/theme.dart';
import '../core/diesel_quantity.dart';
import '../data/repositories/repositories.dart';
import '../domain/maintenance/diesel_delivery_service.dart';

/// Read the established signed liters ledger; never post a balance or a journal.
class PartyDieselBalance extends StatelessWidget {
  final num balance;
  const PartyDieselBalance(this.balance, {super.key});

  static Future<List<Map<String, Object?>>> loadRows(
    StationRepository repo, String type, List<Map<String, Object?>> rows,
  ) async {
    final systemType = (await repo.settings())['system_type'];
    // Party diesel ledgers are shown in both the diesel system and type 3.
    // Solar-only stations must not load or display diesel balances.
    if (!const ['diesel', 'equivalent_hybrid'].contains(systemType) ||
        rows.isEmpty) {
      return rows;
    }

    // Load every party balance with one grouped query. The former implementation
    // awaited two SQL queries per person in a loop, making the workers screen
    // progressively slower as the station accumulated workers and movements.
    const partyColumns = <String, String>{
      'beneficiary': 'beneficiary_id',
      'worker': 'worker_id',
      'partner': 'partner_id',
    };
    final partyColumn = partyColumns[type];
    if (partyColumn == null) {
      throw ArgumentError('نوع الطرف غير صالح');
    }

    final station = await repo.accounting.currentStationId();
    final movements = await repo.db.rawQuery(
      '''SELECT COALESCE(dm.$partyColumn, i.$partyColumn) party_id,
        COALESCE(SUM(CASE
          WHEN (dm.kind='delivery' OR (dm.kind='receipt' AND dm.party_receipt=1)) THEN dm.liters
          WHEN dm.kind='advance' AND dm.irrigation_id IS NULL THEN dm.liters
          WHEN dm.kind='consumption' THEN -dm.liters ELSE 0 END),0) balance
      FROM diesel_movements dm
      LEFT JOIN irrigations i ON i.id=dm.irrigation_id
      WHERE dm.station_id=?
        AND (dm.$partyColumn IS NOT NULL OR i.$partyColumn IS NOT NULL)
      GROUP BY COALESCE(dm.$partyColumn, i.$partyColumn)''',
      [station],
    );
    final balances = <int, double>{
      for (final movement in movements)
        (movement['party_id'] as num).toInt():
            (movement['balance'] as num?)?.toDouble() ?? 0,
    };

    return rows.map((row) {
      final id = (row['id'] as num).toInt();
      final opening = type == 'beneficiary'
          ? ((row['opening_diesel_liters'] as num?)?.toDouble() ?? 0) +
              ((row['carried_diesel_liters'] as num?)?.toDouble() ?? 0)
          : 0.0;
      return {
        ...row,
        'party_diesel_balance': opening + (balances[id] ?? 0),
      };
    }).toList(growable: false);
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Text(DieselQuantity.balanceLabel(balance),
      style: TextStyle(fontWeight: FontWeight.w900,
        color: balance < 0 ? SaqiaTheme.reportNegative : SaqiaTheme.reportPositive)),
  );
}
