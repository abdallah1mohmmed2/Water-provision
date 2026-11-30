import '../core/diesel_quantity.dart';
import '../data/repositories/repositories.dart';
import '../domain/maintenance/diesel_delivery_service.dart';

/// Read-only snapshot of diesel balances immediately before and after a posted irrigation.
class IrrigationMessageFuelService {
  final StationRepository repo;
  IrrigationMessageFuelService(this.repo);

  Future<Map<String, Object?>> forIrrigation(int id) async {
    final station = await repo.accounting.currentStationId();
    return repo.db.transaction((tx) async {
      final rows = await tx.query('irrigations', where: 'id=? AND station_id=?', whereArgs: [id, station]);
      if (rows.isEmpty) throw StateError('السقاية لا تتبع المحطة الحالية');
      final row = rows.single;
      if (row['status'] != 'posted' ||\n          row['system_type'] == 'solar' ||\n          (row['system_type'] == 'equivalent_hybrid' && row['hybrid_source'] != 'diesel') ||\n          !['diesel', 'equivalent_hybrid'].contains(row['system_type'])) {
        return <String, Object?>{};
      }
      final type = '${row['party_type']}';
      if (!DieselDeliveryService.tables.containsKey(type)) throw StateError('صاحب السقاية غير صالح');
      final person = (row['${type}_id'] as num?)?.toInt();
      if (person == null) throw StateError('صاحب السقاية غير محدد');

      final movements = await tx.rawQuery(
        '''SELECT
          COALESCE(SUM(CASE WHEN kind='consumption' THEN liters ELSE 0 END),0) consumed,
          COALESCE(SUM(CASE WHEN kind='advance' THEN liters ELSE 0 END),0) advances
          FROM diesel_movements WHERE station_id=? AND irrigation_id=?''',
        [station, id],
      );
      final consumed = (movements.single['consumed'] as num).toDouble();
      final advances = (movements.single['advances'] as num).toDouble();
      // Current balance includes this irrigation's automatic advance and consumption.
      // Remove this irrigation's net ledger effect to reconstruct the prior balance.
      final remaining = await DieselDeliveryService.balanceOn(tx, station, type, person);
      final previous = remaining - advances + consumed;
      String label(double value) {
        final quantity = DieselQuantity.format(value.abs());
        return value.abs() < 0.0005 ? 'متوازن (0 لتر)'
            : '${value > 0 ? 'له' : 'عليه'} $quantity لتر';
      }
      return <String, Object?>{
        'رصيد الديزل السابق': label(previous),
        'الديزل المستهلك': '${DieselQuantity.format(consumed)} لتر',
        'رصيد الديزل المتبقي': label(remaining),
        'ديزل له': '${DieselQuantity.format(remaining > 0 ? remaining : 0)} لتر',
        'ديزل عليه': '${DieselQuantity.format(remaining < 0 ? -remaining : 0)} لتر',
      };
    }, captureSync: false);
  }
}
