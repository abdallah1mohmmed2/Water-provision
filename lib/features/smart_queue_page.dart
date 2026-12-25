import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';
import 'package:sqflite/sqflite.dart';
import '../data/repositories/repositories.dart';
import '../core/app_clock.dart';
import '../services/official_report_template.dart';
import '../services/message_template_service.dart';

class SmartQueueService {
  SmartQueueService(this.repository);
  final StationRepository repository;
  Future<int> _station() => repository.accounting.currentStationId();

  Future<List<Map<String,Object?>>> _parties(int station, String type) async {
    final table = switch(type) {'beneficiary'=>'beneficiaries','worker'=>'workers',_=>'partners'};
    final col = switch(type) {'beneficiary'=>'beneficiary_id','worker'=>'worker_id',_=>'partner_id'};
    final active = type=='beneficiary' ? "status='active'" : 'active=1';
    return repository.db.rawQuery('''
      SELECT p.id,p.name,
       (SELECT i.start_datetime FROM irrigations i WHERE i.party_type=? AND i.$col=p.id AND i.status!='cancelled' ORDER BY i.start_datetime DESC,i.id DESC LIMIT 1) last_served_at,
       (SELECT i.minutes FROM irrigations i WHERE i.party_type=? AND i.$col=p.id AND i.status!='cancelled' ORDER BY i.start_datetime DESC,i.id DESC LIMIT 1) last_minutes
      FROM $table p WHERE p.station_id=? AND $active
    ''',[type,type,station]);
  }

  Future<void> syncAutomatic() async {
    final station=await _station(), settings=await repository.settings();
    final candidates=<Map<String,Object?>>[];
    for(final type in ['beneficiary', if(settings['smart_queue_auto_workers']=='true') 'worker', if(settings['smart_queue_auto_partners']=='true') 'partner']) {
      candidates.addAll((await _parties(station,type)).map((x)=>{...x,'party_type':type}));
    }
    candidates.sort((a,b) {
      final ad=DateTime.tryParse('${a['last_served_at']??''}'), bd=DateTime.tryParse('${b['last_served_at']??''}');
      if(ad==null && bd==null) return 0;
      if(ad==null) return -1;
      if(bd==null) return 1;
      return ad.compareTo(bd);
    });
    await repository.db.transaction((tx) async {
      var pos=((await tx.rawQuery('SELECT COALESCE(MAX(position),0) n FROM smart_queue_entries WHERE station_id=?',[station])).first['n'] as num).toInt();
      for(final p in candidates) {
        final type='${p['party_type']}', id=(p['id'] as num).toInt();
        final found=await tx.query('smart_queue_entries',columns:['id','auto_managed'],where:'station_id=? AND party_type=? AND party_id=?',whereArgs:[station,type,id],limit:1);
        // Existing entries are authoritative. Automatic discovery must never undo a manual cancellation.
        if(found.isNotEmpty) continue;
        await tx.insert('smart_queue_entries',{
          'station_id':station,'party_type':type,'party_id':id,'position':++pos,
          'enabled':1,'auto_managed':1,'manual_order':0,'last_served_at':p['last_served_at'],
          'created_at':AppClock.now().toIso8601String(),'updated_at':AppClock.now().toIso8601String()
        });
        await tx.insert('smart_queue_history',{'station_id':station,'party_type':type,'party_id':id,'party_name_snapshot':p['name'],'action':'auto_added','happened_at':AppClock.now().toIso8601String(),'position_snapshot':pos});
      }
    });
  }

  Future<List<Map<String,Object?>>> entries({bool disabled=false, bool includeServedToday=true}) async {
    await syncAutomatic();
    final station=await _station(), out=<Map<String,Object?>>[];
    for(final type in ['beneficiary','worker','partner']) {
      final table=switch(type){'beneficiary'=>'beneficiaries','worker'=>'workers',_=>'partners'};
      final col=switch(type){'beneficiary'=>'beneficiary_id','worker'=>'worker_id',_=>'partner_id'};
      final active=type=='beneficiary'?"p.status='active'":'p.active=1';
      out.addAll(await repository.db.rawQuery('''
        SELECT q.*,p.name party_name,
         (SELECT i.start_datetime FROM irrigations i WHERE i.party_type=? AND i.$col=q.party_id AND i.status!='cancelled' ORDER BY i.start_datetime DESC,i.id DESC LIMIT 1) latest_irrigation_at,
         (SELECT i.minutes FROM irrigations i WHERE i.party_type=? AND i.$col=q.party_id AND i.status!='cancelled' ORDER BY i.start_datetime DESC,i.id DESC LIMIT 1) last_minutes
        FROM smart_queue_entries q JOIN $table p ON p.id=q.party_id
        WHERE q.station_id=? AND q.party_type=? AND $active ${disabled?'':'AND q.enabled=1'}\n          AND NOT EXISTS (SELECT 1 FROM smart_queue_dispatches sd WHERE sd.smart_queue_entry_id=q.id)
          ${includeServedToday?'':disabled?'AND (q.enabled=0 OR q.last_served_at IS NULL OR date(q.last_served_at)<date(?))':'AND (q.last_served_at IS NULL OR date(q.last_served_at)<date(?))'}
        ORDER BY q.position,q.id
      ''',[type,type,station,type,if(!includeServedToday) AppClock.now().toIso8601String().substring(0,10)]));
    }
    out.sort((a,b)=>(a['position'] as num).compareTo(b['position'] as num));
    return out;
  }

  Future<List<Map<String,Object?>>> available() async {
    final station=await _station(), out=<Map<String,Object?>>[];
    for(final type in ['beneficiary','worker','partner']) {
      for(final p in await _parties(station,type)) {
        final found=await repository.db.query('smart_queue_entries',columns:['enabled'],where:'station_id=? AND party_type=? AND party_id=?',whereArgs:[station,type,p['id']],limit:1);
        out.add({...p,'party_type':type,'enabled':found.isNotEmpty && found.first['enabled']==1});
      }
    }
    return out.where((x)=>x['enabled']!=true).toList();
  }

  Future<void> enable(String type,int partyId,bool value) async {
    final station=await _station(), now=AppClock.now().toIso8601String();
    await repository.db.transaction((tx) async {
      final table=switch(type){'beneficiary'=>'beneficiaries','worker'=>'workers',_=>'partners'};
      final party=await tx.query(table,columns:['name'],where:'id=? AND station_id=?',whereArgs:[partyId,station],limit:1);
      if(party.isEmpty) throw StateError('الاسم غير موجود في المحطة الحالية');
      final found=await tx.query('smart_queue_entries',columns:['id','enabled'],where:'station_id=? AND party_type=? AND party_id=?',whereArgs:[station,type,partyId],limit:1);
      final n=await tx.rawQuery('SELECT COALESCE(MAX(position),0)+1 n FROM smart_queue_entries WHERE station_id=?',[station]);
      final position=(n.first['n'] as num).toInt();
      if(found.isEmpty) {
        await tx.insert('smart_queue_entries',{'station_id':station,'party_type':type,'party_id':partyId,'position':position,'enabled':value?1:0,'auto_managed':0,'manual_order':1,'created_at':now,'updated_at':now});
      } else {
        final wasEnabled=(found.first['enabled'] as num).toInt()==1;
        if(wasEnabled==value) return;
        await tx.update('smart_queue_entries',{'enabled':value?1:0,'auto_managed':0,'updated_at':now,if(value)'position':position,if(value)'manual_order':1},where:'id=?',whereArgs:[found.first['id']]);
      }
      if (value && found.isNotEmpty) {
        // A deliberate manual reactivation releases the old queue dispatch
        // marker; the operator explicitly chose to put this person back.
        await tx.delete(
          'smart_queue_dispatches',
          where: 'smart_queue_entry_id=?',
          whereArgs: [found.first['id']],
        );
        await tx.delete(
          'smart_queue_booking_dispatches',
          where: 'smart_queue_entry_id=?',
          whereArgs: [found.first['id']],
        );
      }
      await tx.insert('smart_queue_history',{'station_id':station,'party_type':type,'party_id':partyId,'party_name_snapshot':party.first['name'],'action':value?'manually_enabled':'manually_disabled','happened_at':now,'position_snapshot':position});
      if (found.isNotEmpty) {
        final previousCancellation = value
            ? await tx.query(
                'smart_queue_dispatch_history',
                columns: ['dispatch_key'],
                where: "station_id=? AND party_type=? AND party_id=? AND status='cancelled'",
                whereArgs: [station, type, partyId],
                orderBy: 'id DESC',
                limit: 1,
              )
            : <Map<String,Object?>>[];
        await _appendDispatchHistory(
          tx,
          station: station,
          dispatchKey: previousCancellation.isNotEmpty
              ? '${previousCancellation.first['dispatch_key']}'
              : const Uuid().v4(),
          partyType: type,
          partyId: partyId,
          partyName: '${party.first['name']}',
          mode: 'queue',
          action: value ? 'reactivated' : 'cancelled',
          status: value ? 'reactivated' : 'cancelled',
          originalPosition: position,
          occurredAt: now,
          details: value ? 'إعادة تفعيل يدوية بعد إيقاف سابق' : 'إلغاء يدوي من الدور الذكي',
        );
      }
    });
  }

  Future<void> _appendDispatchHistory(
    Transaction tx, {
    required int station,
    required String dispatchKey,
    required String partyType,
    required int partyId,
    required String partyName,
    required String mode,
    required String action,
    required String status,
    required int originalPosition,
    int? queueEntryId,
    int? bookingId,
    required String occurredAt,
    String? details,
  }) async {
    await tx.insert('smart_queue_dispatch_history', {
      'station_id': station,
      'event_key': const Uuid().v4(),
      'dispatch_key': dispatchKey,
      'party_type': partyType,
      'party_id': partyId,
      'party_name_snapshot': partyName,
      'dispatch_mode': mode,
      'action': action,
      'status': status,
      'original_position': originalPosition,
      'queue_entry_id': queueEntryId,
      'booking_id': bookingId,
      'occurred_at': occurredAt,
      'details': details,
    });
  }

  Future<List<Map<String,Object?>>> dispatchHistory() async {
    final station = await _station();
    return repository.db.query(
      'smart_queue_dispatch_history',
      where: 'station_id=?',
      whereArgs: [station],
      orderBy: 'occurred_at DESC,id DESC',
    );
  }

  Future<List<Map<String,Object?>>> history({int limit=100}) async {
    final station=await _station();
    return repository.db.query('smart_queue_history',where:'station_id=?',whereArgs:[station],orderBy:'happened_at DESC,id DESC',limit:limit);
  }

  Future<void> saveMessageTemplate(String value) async {
    if (value.trim().isEmpty) throw ArgumentError('قالب الرسالة لا يمكن أن يكون فارغًا');
    await repository.setSetting('smart_queue_message_template', value);
  }

  static String _arabicWeekday(DateTime date) => const [
    'الاثنين', 'الثلاثاء', 'الأربعاء', 'الخميس', 'الجمعة', 'السبت', 'الأحد',
  ][date.weekday - 1];

  static String _arabicDate(DateTime date) =>
      '${date.day.toString().padLeft(2, '0')}/${date.month.toString().padLeft(2, '0')}/${date.year}';

  Future<String> messageForPlan(Map<String,Object?> plan) async {
    final settings = await repository.settings();
    final template = settings[MessageTemplateService.smartQueueKey] ??
        MessageTemplateService.defaultFor(MessageTemplateService.smartQueueKey);
    final main = (plan['main'] as List<Map<String,Object?>>).asMap().entries.map((entry) {
      final row = entry.value;
      return '${entry.key + 1}. ${row['party_name']}';
    }).join('\n');
    final backup = (plan['backup'] as List<Map<String,Object?>>).asMap().entries.map(
      (entry) => '${entry.key + 1}. ${entry.value['party_name']}',
    ).join('\n');
    // Keep every planned name visible even when a customized template omits
    // one of the list placeholders.
    final hasMainPlaceholder = template.contains('{names}');
    final hasBackupPlaceholder = template.contains('{backup}');
    var rendered = template
        .replaceAll('{day}', _arabicWeekday(AppClock.now()))
        .replaceAll('{date}', _arabicDate(AppClock.now()))
        .replaceAll('{names}', main)
        .replaceAll('{total}', '')
        .replaceAll('{backup}', backup)
        .split('\n')
        .where((line) => !line.contains('إجمالي الجدول:') && !line.contains('{total}'))
        .join('\n')
        .trim();
    if (!hasMainPlaceholder && main.isNotEmpty) {
      rendered = [rendered, if (rendered.isNotEmpty) '', 'المسقّيون القادمون:', main]
          .where((line) => line.isNotEmpty)
          .join('\n');
    }
    if (!hasBackupPlaceholder && backup.isNotEmpty) {
      rendered = [rendered, if (rendered.isNotEmpty) '', 'بقية الأسماء:', backup]
          .where((line) => line.isNotEmpty)
          .join('\n');
    }
    return rendered;
  }

  /// Move selected beneficiaries into the live circular queue atomically.
  /// The dispatch mapping preserves their smart-queue priority until the
  /// queue is either served or postponed without service.
  Future<int> dispatchBeneficiariesToQueue(List<int> beneficiaryIds) async {
    if (beneficiaryIds.isEmpty) return 0;
    final station = await _station();
    final now = AppClock.now().toIso8601String();
    final queueType = (await repository.settings())['queue_type'] ?? 'circular';
    var moved = 0;
    await repository.db.transaction((tx) async {
      for (final partyId in beneficiaryIds.toSet()) {
        final smart = await tx.query(
          'smart_queue_entries',
          where: "station_id=? AND party_type='beneficiary' AND party_id=? AND enabled=1",
          whereArgs: [station, partyId],
          limit: 1,
        );
        if (smart.isEmpty) continue;
        if (queueType == 'booking') {
          final existingBooking = await tx.query(
            'booking_requests',
            columns: ['id'],
            where: "beneficiary_id=? AND status IN ('new','under_review','scheduled','accepted','notified')",
            whereArgs: [partyId],
            limit: 1,
          );
          // لا ننشئ حجزًا مكررًا؛ اترك الاسم في مكانه الحالي.
          if (existingBooking.isNotEmpty) continue;
          final bookingId = await tx.insert('booking_requests', {
            'beneficiary_id': partyId,
            'created_at': now,
            'status': 'new',
            'notes': 'طلب محوّل من الدور الذكي',
          });
          final dispatchKey = const Uuid().v4();
          final partyNameRows = await tx.query('beneficiaries', columns: ['name'], where: 'id=? AND station_id=?', whereArgs: [partyId, station], limit: 1);
          if (partyNameRows.isEmpty) throw StateError('المستفيد غير تابع للمحطة الحالية');
          await tx.insert('smart_queue_booking_dispatches', {
            'station_id': station,
            'smart_queue_entry_id': smart.first['id'],
            'booking_id': bookingId,
            'original_position': smart.first['position'],
            'created_at': now,
            'dispatch_key': dispatchKey,
          });
          await _appendDispatchHistory(tx, station: station, dispatchKey: dispatchKey, partyType: 'beneficiary', partyId: partyId, partyName: '${partyNameRows.first['name']}', mode: 'booking', action: 'dispatched', status: 'active', originalPosition: (smart.first['position'] as num).toInt(), bookingId: bookingId, occurredAt: now);
          await tx.update(
            'smart_queue_entries',
            {'enabled': 0, 'updated_at': now},
            where: 'id=?',
            whereArgs: [smart.first['id']],
          );
          moved++;
          continue;
        }
        final alreadyQueued = await tx.query(
          'queue_entries',
          columns: ['id'],
          where: "beneficiary_id=? AND status IN ('waiting','postponed')",
          whereArgs: [partyId],
          limit: 1,
        );
        // الاسم الموجود مسبقًا في الطابور لا يُضاف مرة أخرى.
        if (alreadyQueued.isNotEmpty) continue;
        final next = await tx.rawQuery(
          "SELECT COALESCE(MAX(position),0)+1 n FROM queue_entries WHERE status IN ('waiting','postponed')",
        );
        final position = (next.first['n'] as num).toInt();
        final queueId = await tx.insert('queue_entries', {
          'beneficiary_id': partyId,
          'position': position,
          'cycle_number': 1,
          'status': 'waiting',
          'created_at': now,
          'updated_at': now,
        });
        final dispatchKey = const Uuid().v4();
        final partyNameRows = await tx.query('beneficiaries', columns: ['name'], where: 'id=? AND station_id=?', whereArgs: [partyId, station], limit: 1);
        if (partyNameRows.isEmpty) throw StateError('المستفيد غير تابع للمحطة الحالية');
        await tx.insert('smart_queue_dispatches', {
          'station_id': station,
          'smart_queue_entry_id': smart.first['id'],
          'queue_entry_id': queueId,
          'original_position': smart.first['position'],
          'created_at': now,
          'dispatch_key': dispatchKey,
        });
        await _appendDispatchHistory(tx, station: station, dispatchKey: dispatchKey, partyType: 'beneficiary', partyId: partyId, partyName: '${partyNameRows.first['name']}', mode: 'queue', action: 'dispatched', status: 'active', originalPosition: (smart.first['position'] as num).toInt(), queueEntryId: queueId, occurredAt: now);
        await tx.update(
          'smart_queue_entries',
          {'enabled': 0, 'updated_at': now},
          where: 'id=?',
          whereArgs: [smart.first['id']],
        );
        moved++;
      }
    });
    return moved;
  }

  Future<void> setZeroDurationLast(bool value) async {
    await repository.setSetting('smart_queue_zero_duration_last', value ? 'true' : 'false');
  }

  Future<void> setAutoMode(String partyType, bool enabled) async {
    final station=await _station();
    if (enabled) {
      await syncAutomatic();
    } else {
      await repository.db.update(
        'smart_queue_entries',
        {'enabled':0,'updated_at':AppClock.now().toIso8601String()},
        'station_id=? AND party_type=? AND auto_managed=1',
        [station,partyType],
      );
    }
  }

  Future<void> move(int id,int direction) async {
    final station=await _station();
    await repository.db.transaction((tx) async {
      final rows=await tx.query('smart_queue_entries',where:'station_id=? AND enabled=1',whereArgs:[station],orderBy:'position,id');
      final i=rows.indexWhere((x)=>x['id']==id), j=i+direction;
      if(i<0 || j<0 || j>=rows.length) return;
      await tx.update('smart_queue_entries',{'position':rows[j]['position'],'manual_order':1},where:'id=?',whereArgs:[rows[i]['id']]);
      await tx.update('smart_queue_entries',{'position':rows[i]['position'],'manual_order':1},where:'id=?',whereArgs:[rows[j]['id']]);
    });
  }

  Future<void> autoOrder() async {
    final station=await _station(), rows=await entries(includeServedToday:true);
    rows.sort((a,b){
      final ad=DateTime.tryParse('${a['latest_irrigation_at']??''}'),bd=DateTime.tryParse('${b['latest_irrigation_at']??''}');
      if(ad==null && bd==null)return 0;if(ad==null)return -1;if(bd==null)return 1;return ad.compareTo(bd);
    });
    await repository.db.transaction((tx) async {
      for(var i=0;i<rows.length;i++) {
        await tx.update('smart_queue_entries',{'position':i+1,'manual_order':0},where:'id=? AND station_id=?',whereArgs:[rows[i]['id'],station]);
      }
    });
  }

  Future<Map<String,Object?>> plan() async {
    final settings=await repository.settings(), cap=(settings['smart_queue_nine_hour_limit']??'true')=='true';
    final rows=await entries();
    if ((settings['smart_queue_zero_duration_last'] ?? 'false') == 'true') {
      rows.sort((a,b) {
        final am=(a['last_minutes'] as num?)?.toInt() ?? 0;
        final bm=(b['last_minutes'] as num?)?.toInt() ?? 0;
        if ((am == 0) != (bm == 0)) return am == 0 ? 1 : -1;
        return (a['position'] as num).compareTo(b['position'] as num);
      });
    }
    // نحتفظ بآخر اسمين كاحتياط دائمًا متى توفّر عدد كافٍ من الأسماء.
    final candidates=rows.length>2?rows.take(rows.length-2).toList():<Map<String,Object?>>[];
    final reserveTail=rows.skip(candidates.length).take(2).toList();
    final main=<Map<String,Object?>>[], backup=<Map<String,Object?>>[];
    var minutes=0, index=0, pastoral=0;
    if(!cap) {
      main.addAll(candidates);
      backup.addAll(reserveTail);
      minutes=main.fold<int>(0,(v,x)=>v+((x['last_minutes'] as num?)?.toInt()??0));
    } else {
      for(;index<candidates.length;index++) {
        final row=candidates[index], duration=((row['last_minutes'] as num?)?.toInt()??0).clamp(0,100000).toInt();
        if(duration>0 && minutes+duration>540) break;
        main.add(row); minutes+=duration;
        if(minutes>=540){index++;break;}
      }
      if(minutes<540) {
        pastoral=540-minutes;
        main.add({'party_type':'pastoral','party_name':'الرعوي','last_minutes':pastoral,'position':main.length+1});
        minutes=540;
      }
      // Every name not included in the primary plan must still be shown
      // in WhatsApp, not silently dropped after the first two reserves.
      backup.addAll(index<candidates.length?rows.skip(index):reserveTail);
    }
    return {'main':main,'backup':backup,'minutes':minutes,'pastoral':pastoral,'cap':cap};
  }

  static String duration(int m) {
    final h=m~/60,r=m%60;
    if(h==0)return '$r دقيقة'; if(r==0)return '$h ساعة'; return '$h ساعة و$r دقيقة';
  }

  static String message(Map<String,Object?> p) {
    final main=p['main'] as List<Map<String,Object?>>, backup=p['backup'] as List<Map<String,Object?>>;
    final lines=<String>['المسقّيون القادمون',''];
    for(var i=0;i<main.length;i++){
      final x=main[i], m=(x['last_minutes'] as num?)?.toInt()??0;
      lines.add('${i+1}. ${x['party_name']}${m>0?' — ${duration(m)}':''}');
    }
    lines.add(''); lines.add('إجمالي الجدول: ${duration((p['minutes'] as num).toInt())}');
    if(backup.isNotEmpty){lines.add('');lines.add('الاحتياط:');for(var i=0;i<backup.length;i++)lines.add('${i+1}. ${backup[i]['party_name']}');}
    lines.add('');lines.add('المدد للتقدير وحساب عدد الأسماء فقط؛ مدة السقاية الفعلية يحددها المستخدم.');
    return lines.join('\n');
  }
}

class SmartQueuePage extends StatefulWidget {
  const SmartQueuePage(this.repository,{required this.manager,super.key});
  final StationRepository repository; final bool manager;
  @override State<SmartQueuePage> createState()=>_SmartQueuePageState();
}
class _SmartQueuePageState extends State<SmartQueuePage>{
  late final service=SmartQueueService(widget.repository);
  List<Map<String,Object?>> rows=[]; bool loading=true,busy=false;
  final Set<int> selectedBeneficiaries = <int>{};
  @override void initState(){super.initState();load();}
  Future<void> load() async {
    try{final x=await service.entries(disabled:true);if(mounted)setState(() { rows=x; loading=false; });}
    catch(e){if(mounted)setState(()=>loading=false);rethrow;}
  }
  Future<void> run(Future<void> Function() f) async {
    if(busy)return;setState(()=>busy=true);
    try{await f();await load();}
    catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر تنفيذ العملية: $e')));}
    finally{if(mounted)setState(()=>busy=false);}
  }
  String typeName(String t)=>switch(t){'beneficiary'=>'مستفيد','worker'=>'عامل','partner'=>'شريك',_=>t};
  Future<void> exportDispatchHistoryPdf() async {
    final items = await service.dispatchHistory();
    final latestByDispatch = <String, Map<String,Object?>>{};
    for (final item in items.reversed) {
      latestByDispatch['${item['dispatch_key']}'] = item;
    }
    final latest = latestByDispatch.values.toList();
    int count(String status) => latest.where((x) => x['status'] == status).length;
    final rows = items.reversed.map((x) => <String>[
      '${x['party_name_snapshot']}',
      typeName('${x['party_type']}'),
      x['dispatch_mode'] == 'booking' ? 'حجز' : 'طابور',
      switch ('${x['action']}') {
        'dispatched' => 'نقل',
        'served' => 'تمت السقاية',
        'returned' => 'لم تتم السقاية - عودة',
        'cancelled' => 'ملغي',
        'reactivated' => 'إعادة تفعيل',
        _ => '${x['action']}',
      },
      switch ('${x['status']}') {
        'active' => 'نشط',
        'served' => 'تمت السقاية',
        'not_served' => 'لم تتم السقاية',
        'cancelled' => 'ملغي',
        'reactivated' => 'أعيد تفعيله',
        _ => '${x['status']}',
      },
      '${x['original_position']}',
      '${x['occurred_at']}',
    ]).toList();
    await OfficialReportTemplate.preview(
      reportTitle: 'كشف تاريخي للدور الذكي والطوابير والحجوزات',
      summaryBoxes: [
        StatBoxData(number: '1', title: 'تمت السقاية', value: '${count('served')}'),
        StatBoxData(number: '2', title: 'لم تتم السقاية', value: '${count('not_served')}'),
        StatBoxData(number: '3', title: 'الملغون', value: '${count('cancelled')}'),
        StatBoxData(number: '4', title: 'قيد التنفيذ', value: '${count('active')}'),
      ],
      columns: const ['المستفيد', 'النوع', 'المسار', 'العملية', 'الحالة', 'الترتيب الأصلي', 'التاريخ'],
      rows: rows,
      printAfterGenerate: true,
      fileName: 'smart_queue_dispatch_history',
    );
  }

  Future<void> showHistory() async {
    final items=await service.history();
    if(!mounted)return;
    await showDialog<void>(context:context,builder:(d)=>AlertDialog(
      title:const Text('سجل اختيارات الدور الذكي'),
      content:SizedBox(width:420,child:items.isEmpty
        ? const Text('لا يوجد سجل اختيارات حتى الآن.')
        : ListView.builder(shrinkWrap:true,itemCount:items.length,itemBuilder:(ctx,i){
          final x=items[i];
          final action=switch('${x['action']}'){
            'auto_added'=>'إضافة تلقائية','manually_enabled'=>'إعادة تفعيل يدوية','manually_disabled'=>'إلغاء يدوي',_=>'تغيير'
          };
          return ListTile(dense:true,title:Text('${x['party_name_snapshot']}'),subtitle:Text('${typeName('${x['party_type']}')} • $action • ${x['happened_at']}'));
        })),
      actions:[TextButton(onPressed:()=>Navigator.pop(d),child:const Text('إغلاق'))],
    ));
  }
  Future<void> add() async {
    final options=await service.available();if(!mounted)return;
    final chosen=await showDialog<Map<String,Object?>>(context:context,builder:(d)=>SimpleDialog(
      title:const Text('إضافة اسم إلى الدور'),
      children:[for(final x in options)SimpleDialogOption(onPressed:()=>Navigator.pop(d,x),child:Text('${x['name']} • ${typeName('${x['party_type']}')}'))],
    ));
    if(chosen!=null)await run(()=>service.enable('${chosen['party_type']}',(chosen['id'] as num).toInt(),true));
  }
  Future<void> transferSelected() async {
    if (selectedBeneficiaries.isEmpty) return;
    await run(() async {
      final count = await service.dispatchBeneficiariesToQueue(selectedBeneficiaries.toList());
      if (mounted) {
        setState(() => selectedBeneficiaries.clear());
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تم نقل $count مستفيد إلى الطابور')),
        );
      }
    });
  }
  Future<void> share() async {
    final p=await service.plan();if(!mounted)return;
    // عند تحديد أسماء من شاشة الدور، تكون هي قائمة الرسالة بدل القائمة
    // التلقائية المحسوبة؛ نحافظ على ترتيبها الحالي في الدور.
    if (selectedBeneficiaries.isNotEmpty) {
      final selectedRows = rows.where((row) =>
        row['enabled'] == 1 &&
        row['party_type'] == 'beneficiary' &&
        selectedBeneficiaries.contains((row['party_id'] as num).toInt())
      ).toList();
      if (selectedRows.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('لم يتم العثور على أسماء محددة نشطة في الدور.')),
        );
        return;
      }
      p['main'] = selectedRows;
      p['backup'] = <Map<String,Object?>>[];
      p['minutes'] = selectedRows.fold<int>(
        0,
        (total, row) => total + ((row['last_minutes'] as num?)?.toInt() ?? 0),
      );
      p['pastoral'] = 0;
    }
    final backupBeneficiaryIds = (p['backup'] as List<Map<String,Object?>>)
        .where((row) => row['party_type'] == 'beneficiary' && row['party_id'] is num)
        .map((row) => (row['party_id'] as num).toInt())
        .toSet()
        .toList();
    final controller=TextEditingController(text:await service.messageForPlan(p));
    final edited=await showDialog<String>(context:context,builder:(d)=>AlertDialog(
      title:const Text('معاينة وتعديل رسالة الدور الذكي'),
      content:SingleChildScrollView(child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
        Text('الأسماء الأساسية: ${(p['main'] as List).length} • الاحتياط: ${(p['backup'] as List).length}'),
        Text('الإجمالي: ${SmartQueueService.duration((p['minutes'] as num).toInt())}'),
        const SizedBox(height:10),
        TextField(controller:controller,minLines:6,maxLines:14,decoration:const InputDecoration(labelText:'نص الرسالة',border:OutlineInputBorder())),
        const SizedBox(height:8),const Text('يمكنك تعديل النص قبل فتح واتساب. لن يتم إرسال الرسالة تلقائيًا.',style:TextStyle(fontSize:12)),
      ])),
      actions:[
        TextButton(onPressed:()=>Navigator.pop(d),child:const Text('إلغاء')),
        FilledButton.icon(onPressed:()=>Navigator.pop(d,controller.text),icon:const Icon(Icons.chat),label:const Text('فتح واتساب')),
      ],
    ));
    if(edited==null||!mounted)return;
    final msg=edited;
    var opened=false;
    try{opened=await launchUrl(Uri(scheme:'whatsapp',host:'send',queryParameters:{'text':msg}),mode:LaunchMode.externalApplication);}catch(_){}
    if(!opened)opened=await launchUrl(Uri.https('wa.me','/',{'text':msg}),mode:LaunchMode.externalApplication);
    if (!opened) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('تعذر فتح واتساب؛ لم يتم ترحيل أسماء الاحتياط.')),
        );
      }
      return;
    }
    // لا نرحّل الاحتياط إلا بعد أن يؤكد النظام نجاح فتح واتساب.
    // النقل يتم وفق وضع المحطة (طابور أو حجوزات)، ويتجاوز الأسماء الموجودة مسبقًا.
    try {
      final moved = await service.dispatchBeneficiariesToQueue(backupBeneficiaryIds);
      if (mounted && moved > 0) {
        final queueType = (await widget.repository.settings())['queue_type'] ?? 'circular';
        final destination = queueType == 'booking' ? 'الحجوزات' : 'الطابور';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تم فتح واتساب وترحيل $moved من أسماء الاحتياط إلى $destination.')),
        );
        await load();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('فُتح واتساب، لكن تعذّر ترحيل أسماء الاحتياط: $e')),
        );
      }
    }
  }
  @override Widget build(BuildContext context){
    final active=rows.where((x)=>x['enabled']==1).toList(), disabled=rows.where((x)=>x['enabled']!=1).toList();
    return Scaffold(appBar:AppBar(title:const Text('الدور الذكي للمسقّيين'),actions:[IconButton(tooltip:'كشف PDF تاريخي للنقل والحجوزات',onPressed:busy?null:exportDispatchHistoryPdf,icon:const Icon(Icons.picture_as_pdf)),IconButton(tooltip:'سجل اختيارات الدور',onPressed:busy?null:showHistory,icon:const Icon(Icons.history)),IconButton(onPressed:busy?null:load,icon:const Icon(Icons.refresh))]),
      body:loading?const Center(child:CircularProgressIndicator()):ListView(padding:const EdgeInsets.all(12),children:[
        Card(child:Padding(padding:const EdgeInsets.all(12),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
          const Text('يُرتّب الدور حسب أقدم سقاية. لا يخرج الاسم من الدور إلا بعد تسجيل سقاية فعلية له. السقاية لشخص من خارج الدور لا تغيّر ترتيب الأسماء.'),
          FutureBuilder<Map<String,String>>(
            future: widget.repository.settings(),
            builder: (context, snapshot) => SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('ترحيل أصحاب مدة السقاية صفر إلى آخر الدور'),
              subtitle: const Text('عند الإيقاف يبقون ضمن ترتيبهم الحالي.'),
              value: snapshot.data?['smart_queue_zero_duration_last'] == 'true',
              onChanged: widget.manager && !busy ? (v) => run(() => service.setZeroDurationLast(v)) : null,
            ),
          ),
          const SizedBox(height:10),Wrap(spacing:8,runSpacing:8,children:[
            if(widget.manager)OutlinedButton.icon(onPressed:busy?null:add,icon:const Icon(Icons.person_add),label:const Text('إضافة يدويًا')),
            if(widget.manager)FilledButton.tonalIcon(
              onPressed:busy||selectedBeneficiaries.isEmpty?null:transferSelected,
              icon:const Icon(Icons.move_to_inbox),
              label:Text('نقل المحددين للطابور (${selectedBeneficiaries.length})'),
            ),
            if(widget.manager)OutlinedButton.icon(onPressed:busy?null:()=>run(service.autoOrder),icon:const Icon(Icons.sort),label:const Text('ترتيب حسب آخر سقاية')),
            FilledButton.icon(onPressed:busy?null:share,icon:const Icon(Icons.share),label:const Text('مشاركة عبر واتساب')),
          ]),
        ]))),
        Card(child:Column(children:[
          const ListTile(title:Text('ترتيب الدور الحالي',style:TextStyle(fontWeight:FontWeight.bold))),
          if(active.isEmpty)const Padding(padding:EdgeInsets.all(16),child:Text('لا توجد أسماء في الدور')),
          for(var i=0;i<active.length;i++)ListTile(
            leading: active[i]['party_type']=='beneficiary' && widget.manager
              ? Checkbox(
                  value:selectedBeneficiaries.contains((active[i]['party_id'] as num).toInt()),
                  onChanged:busy?null:(v)=>setState(() {
                    final id=(active[i]['party_id'] as num).toInt();
                    if(v==true) selectedBeneficiaries.add(id); else selectedBeneficiaries.remove(id);
                  }),
                )
              : CircleAvatar(child:Text('${i+1}')),
            title:Text('${active[i]['party_name']}'),
            subtitle:Text('${typeName('${active[i]['party_type']}')} • آخر سقاية: ${active[i]['latest_irrigation_at']??'لم يسبق له السقي'} • مدة آخر سقاية: ${SmartQueueService.duration((active[i]['last_minutes'] as num?)?.toInt()??0)}'),
            isThreeLine:true,
            trailing:widget.manager?Wrap(spacing:0,children:[
              IconButton(tooltip:'تقديم',onPressed:busy||i==0?null:()=>run(()=>service.move((active[i]['id'] as num).toInt(),-1)),icon:const Icon(Icons.arrow_upward)),
              IconButton(tooltip:'تأخير',onPressed:busy||i==active.length-1?null:()=>run(()=>service.move((active[i]['id'] as num).toInt(),1)),icon:const Icon(Icons.arrow_downward)),
              IconButton(tooltip:'إيقاف',onPressed:busy?null:()=>run(()=>service.enable('${active[i]['party_type']}',(active[i]['party_id'] as num).toInt(),false)),icon:const Icon(Icons.visibility_off)),
            ]):null,
          ),
        ])),
        if(disabled.isNotEmpty)Card(child:Column(children:[
          const ListTile(title:Text('أسماء موقوفة عن الدور',style:TextStyle(fontWeight:FontWeight.bold))),
          for(final x in disabled)ListTile(title:Text('${x['party_name']}'),subtitle:Text(typeName('${x['party_type']}')),
            trailing:widget.manager?IconButton(tooltip:'إعادة إلى الدور',onPressed:busy?null:()=>run(()=>service.enable('${x['party_type']}',(x['party_id'] as num).toInt(),true)),icon:const Icon(Icons.visibility)):null),
        ])),
      ]));
  }
}
