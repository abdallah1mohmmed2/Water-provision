import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../data/repositories/repositories.dart';
import '../services/official_report_template.dart';
import '../domain/accounting/calculations.dart';

class GlobalFinancialData {
 final DateTime? from,to; final int revenue,collections,expenses,workerEntitlements,net,receivable,previousDebtCollected,partnerWithdrawals,periodDebt,previousDebt,partnerPeriodDebt,partnerPreviousDebt,debtToDeduct,beneficiaryPeriodDebt,workerPeriodDebt,beneficiaryPreviousDebt,workerPreviousDebt; final bool deductDebt,includePreviousDebt,includePreviousEntitlements;
 final List<Map<String,Object?>> beneficiaries,partners,expenseRows;
 const GlobalFinancialData({required this.from,required this.to,required this.revenue,required this.collections,required this.expenses,required this.workerEntitlements,required this.net,required this.receivable,required this.previousDebtCollected,required this.partnerWithdrawals,required this.periodDebt,required this.previousDebt,required this.partnerPeriodDebt,required this.partnerPreviousDebt,required this.debtToDeduct,required this.beneficiaryPeriodDebt,required this.workerPeriodDebt,required this.beneficiaryPreviousDebt,required this.workerPreviousDebt,required this.deductDebt,required this.includePreviousDebt,required this.includePreviousEntitlements,required this.beneficiaries,required this.partners,required this.expenseRows});
}
class GlobalFinancialReportService {
 final StationRepository repo; GlobalFinancialReportService(this.repo);
 static DateTime inclusiveEndExclusive(DateTime? to,{DateTime? now}){final d=to??now??DateTime.now();return DateTime(d.year,d.month,d.day+1);}
 static int netDistributable(int collections,int expenses)=>collections-expenses;
 static int totalReceivable(Iterable<int> balances)=>balances.fold<int>(0,(sum,b)=>sum+(b>0?b:0));
 static int partnerOpeningManualAmount(Iterable<Map<String,Object?>> rows,{DateTime? from,DateTime? to,required bool owedByPartner}) {
  final start=from==null?null:DateTime(from.year,from.month,from.day);
  final end=to==null?null:DateTime(to.year,to.month,to.day+1);
  var total=0;
  for(final row in rows){
   final type='${row['type']??''}';
   // Reversed vouchers remain in the immutable ledger for audit, but must not
   // contribute to the active private debt/entitlement totals.
   if(row['is_reversed']==true || (row['is_reversed'] as num?)?.toInt()==1)continue;
   if(type!='opening_balance'&&type!='previous_receivable')continue;
   final date=DateTime.tryParse('${row['date']??''}');
   if(date==null||(start!=null&&date.isBefore(start))||(end!=null&&!date.isBefore(end)))continue;
   final signed=(row['signed_amount'] as num?)?.round()??0;
   if(owedByPartner&&signed<0)total+=-signed;
   if(!owedByPartner&&signed>0)total+=signed;
  }
  return total;
 }
 static int partnerOpeningManualAmountBefore(Iterable<Map<String,Object?>> rows,DateTime from,{required bool owedByPartner}) {
  final start=DateTime(from.year,from.month,from.day);var total=0;
  for(final row in rows){
   final type='${row['type']??''}';
   // Reversed vouchers remain in the immutable ledger for audit, but must not
   // contribute to the active private debt/entitlement totals.
   if(row['is_reversed']==true || (row['is_reversed'] as num?)?.toInt()==1)continue;
   if(type!='opening_balance'&&type!='previous_receivable')continue;
   final date=DateTime.tryParse('${row['date']??''}');
   if(date==null||!date.isBefore(start))continue;
   final signed=(row['signed_amount'] as num?)?.round()??0;
   if(owedByPartner&&signed<0)total+=-signed;
   if(!owedByPartner&&signed>0)total+=signed;
  }
  return total;
 }
 static int periodDebtTotal({required Iterable<int> irrigationDebts,required Iterable<int> manualDebts})=>irrigationDebts.fold<int>(0,(sum,v)=>sum+v)+manualDebts.fold<int>(0,(sum,v)=>sum+v);
 static int beneficiaryPeriodMovement({required int irrigation,required int collections, int manualDebt=0,int manualCredit=0,int dieselAdvance=0,int dieselDelivery=0,bool dieselCredit=false})=>irrigation+manualDebt-manualCredit+dieselAdvance-(dieselCredit?dieselDelivery:0)-collections;
 static int beneficiaryPeriodDebt({required int openingBalance,required int periodMovement})=>(periodMovement+(openingBalance<0?openingBalance:0)).clamp(0,1<<62).toInt();
 static int beneficiaryPreviousDebt(int openingBalance)=>openingBalance>0?openingBalance:0;
 static int debtForMode({required int periodDebt,required int previousDebt,required bool includePreviousDebt})=>periodDebt+(includePreviousDebt?previousDebt:0);
 static int workerDebtAccruedInPeriod(Iterable<Map<String,Object?>> rows,{DateTime? from,DateTime? to,}){
  final start=from==null?null:DateTime(from.year,from.month,from.day);
  final end=to==null?null:DateTime(to.year,to.month,to.day+1);
  var total=0;
  for(final row in rows){
   final date=DateTime.tryParse('${row['date']??''}');
   if(date==null||(start!=null&&date.isBefore(start))||(end!=null&&!date.isBefore(end)))continue;
   // Reversed originals are replaced by their posted reversal entry.
   if(row['is_reversed']==true||(row['is_reversed'] as num?)?.toInt()==1)continue;
   final type='${row['type']??''}';
   if(!const {'accrual','salary','worker_entitlement','opening_balance','previous_receivable','payment','payment_reversal','irrigation','irrigation_reversal','reversal'}.contains(type))continue;
   // Worker ledger sign is credit - debit: positive entitlements reduce
   // what the worker owes; negative cash payments increase it.
   final signed=(row['signed_amount'] as num?)?.round()??0;
   total-=signed;
  }
  return total.clamp(0,1<<62).toInt();
 }
 static int partyDebtInPeriod(Iterable<Map<String,Object?>> rows,{DateTime? from,DateTime? to,}){
  final start=from==null?null:DateTime(from.year,from.month,from.day);
  final end=to==null?null:DateTime(to.year,to.month,to.day+1);
  var openingBalance=0,periodMovement=0;
  for(final row in rows){
   final date=DateTime.tryParse('${row['date']??''}');
   if(date==null)continue;
   final signed=(row['signed_amount'] as num?)?.round()??0;
   if(start!=null&&date.isBefore(start)){openingBalance+=signed;continue;}
   if(end!=null&&!date.isBefore(end))continue;
   periodMovement+=signed;
  }
  final openingDebt=openingBalance<0?-openingBalance:0;
  final closingBalance=openingBalance+periodMovement;
  final closingDebt=closingBalance<0?-closingBalance:0;
  return (closingDebt-openingDebt).clamp(0,1<<62).toInt();
 }
 static int partyDebtBeforePeriod(Iterable<Map<String,Object?>> rows,DateTime from){final start=DateTime(from.year,from.month,from.day);var balance=0;for(final row in rows){final date=DateTime.tryParse('${row['date']??''}');if(date==null||!date.isBefore(start))continue;balance+=(row['signed_amount'] as num?)?.round()??0;}return balance<0?-balance:0;}
 static int totalDebtToDeduct({required bool deductDebt,required int generalPeriodDebt,required int generalPreviousDebt,required int partnerPeriodDebt,required int partnerPreviousDebt,required bool includePreviousDebt})=>!deductDebt?0:generalPeriodDebt+partnerPeriodDebt+(includePreviousDebt?generalPreviousDebt+partnerPreviousDebt:0);
 static int partnerDebtShare({required int generalDebtShare,required int ownDebt})=>generalDebtShare+ownDebt;
 static Map<int,Map<String,int>> partnerDebtBreakdown({required int generalDebt,required List<Map<String,Object?>> partners,required Map<int,int> ownDebtByPartner}){
  final activePartners=partners.where((p)=>(p['active'] as num?)?.toInt()==1).toList();
  final generalAllocations=AccountingCalculations.partnerDistributionAmounts(distributable:generalDebt,partners:activePartners);
  return {
   for(final p in partners)
    (p['id'] as num).toInt():{
     'own_debt':ownDebtByPartner[(p['id'] as num).toInt()]??0,
     'general_debt_share':(p['active'] as num?)?.toInt()==1?(generalAllocations[(p['id'] as num).toInt()]??0):0,
     'debt_share':(ownDebtByPartner[(p['id'] as num).toInt()]??0)+((p['active'] as num?)?.toInt()==1?(generalAllocations[(p['id'] as num).toInt()]??0):0),
    },
 };
 }
 static int profitAfterDebt(int profit,int debt)=>profit-debt;
 static int estimatePreviousDebtCollected(Iterable<Map<String,int>> parties)=>parties.fold<int>(0,(sum,p)=>sum+(p['prior_debt']??0).clamp(0,p['period_collections']??0).toInt());
 static String beneficiaryBalanceLabel(int balance,String Function(Object?) money)=>balance>0?'عليه ${money(balance)} ريال':balance<0?'له ${money(balance.abs())} ريال':'متوازن';
 static String hoursFromMinutes(int minutes){
  final total=minutes.clamp(0,100000000);
  final hours=total~/60;
  final remainder=total%60;
  if(hours==0)return '$remainder دقيقة';
  if(remainder==0)return '$hours ساعة';
  return '$hours ساعة و $remainder دقيقة';
 }
 int n(Object? x)=>(x is num?x:num.tryParse('$x')??0).round();
 String range(String col,DateTime? f,DateTime? t,List<Object?> a){final w=<String>[];if(f!=null){w.add('date($col)>=date(?)');a.add(DateTime(f.year,f.month,f.day).toIso8601String());}if(t!=null){w.add('date($col)<=date(?)');a.add(DateTime(t.year,t.month,t.day).toIso8601String());}return w.isEmpty?'':' AND ${w.join(' AND ')}';}
 Future<bool> _beneficiaryLedgerMatchesCurrentSubledger(int beneficiaryId,int station,bool dieselCredit) async {
  final ledger=await repo.db.rawQuery("SELECT COUNT(jl.id) entry_count,COALESCE(SUM(jl.debit-jl.credit),0) balance FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.status='posted' AND (je.station_id=? OR je.station_id IS NULL) AND a.code='1200' AND jl.beneficiary_id=?",[station,beneficiaryId]);
  if(n(ledger.first['entry_count'])==0)return false;
  var subledgerSql="SELECT COALESCE(b.opening_balance,0)+COALESCE(b.carried_balance,0)+COALESCE((SELECT SUM(CASE WHEN COALESCE(md.party_owes_station,1)=1 THEN md.amount ELSE -md.amount END) FROM beneficiary_manual_debts md WHERE md.beneficiary_id=b.id AND md.status='posted'),0)+COALESCE((SELECT SUM(i.total_amount) FROM irrigations i WHERE i.station_id=b.station_id AND i.beneficiary_id=b.id AND i.status='posted'),0)+COALESCE((SELECT SUM(d.amount) FROM diesel_movements d WHERE d.station_id=b.station_id AND d.beneficiary_id=b.id AND d.kind='advance' AND d.irrigation_id IS NULL),0)-COALESCE((SELECT SUM(p.amount) FROM payments p WHERE (p.station_id=b.station_id OR p.station_id IS NULL) AND p.beneficiary_id=b.id AND p.status='posted'),0)";
  if(dieselCredit)subledgerSql+="-COALESCE((SELECT SUM(d.amount) FROM diesel_movements d WHERE d.station_id=b.station_id AND d.beneficiary_id=b.id AND d.kind='delivery'),0)";
  final subledger=await repo.db.rawQuery(subledgerSql+" balance FROM beneficiaries b WHERE b.id=? AND b.station_id=?",[beneficiaryId,station]);
  if(subledger.isEmpty)return false;
  return n(ledger.first['balance'])==n(subledger.first['balance']);
 }
 Future<int?> _beneficiaryLedgerBalanceAt(int beneficiaryId,int station,DateTime endExclusive) async {
  // The journal is event-dated: an original posting remains in an old
  // reporting period, while its reversal affects only periods after reversal.
  // Return null when this beneficiary has no journal history so legacy/imported
  // rows continue to use the subledger calculation below.
  final rows=await repo.db.rawQuery("SELECT COUNT(jl.id) entry_count,COALESCE(SUM(jl.debit-jl.credit),0) balance FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.status='posted' AND je.date<? AND (je.station_id=? OR je.station_id IS NULL) AND a.code='1200' AND jl.beneficiary_id=?",[endExclusive.toIso8601String(),station,beneficiaryId]);
  if(n(rows.first['entry_count'])==0)return null;
  return n(rows.first['balance']);
 }
 Future<int> _partnerBalanceAt(int partnerId,int station,DateTime endExclusive) async {
  final end=endExclusive.toIso8601String();
  final rows=await repo.db.rawQuery("SELECT COUNT(jl.id) entry_count,COALESCE(SUM(jl.credit-jl.debit),0) balance FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.status='posted' AND je.date<? AND (je.station_id=? OR je.station_id IS NULL) AND (a.code=? OR (a.code='2200' AND jl.partner_id=?))",[end,station,'2200.P$partnerId',partnerId]);
  if(n(rows.first['entry_count'])>0)return n(rows.first['balance']);
  final legacy=await repo.db.rawQuery("SELECT t.type,t.amount,t.notes FROM partner_transactions t JOIN partners p ON p.id=t.partner_id WHERE t.partner_id=? AND p.station_id=? AND t.date<? ORDER BY t.date,t.id",[partnerId,station,end]);
  var balance=0;
  for(final row in legacy){
   final amount=n(row['amount']);final notes='${row['notes']??''}';
   balance+=switch(row['type'] as String? ?? ''){
    'share_accrual'||'opening_balance'||'contribution'=>amount,
    'previous_receivable'||'payment'||'irrigation'||'share_adjustment'=>-amount,
    'payment_reversal'||'share_adjustment_reversal'=>amount,
    'irrigation_reversal'=>notes.startsWith('عكس سقاية الشريك')?amount:-amount,
    _=>0,
   };
  }
  return balance;
 } Future<GlobalFinancialData> load({DateTime? from,DateTime? to,bool deductDebt=false,bool includePreviousDebt=false,bool includePreviousEntitlements=false}) async {
 if(from!=null&&to!=null&&DateTime(from.year,from.month,from.day).isAfter(DateTime(to.year,to.month,to.day)))throw ArgumentError('الفترة غير صحيحة');
 final station=await repo.accounting.currentStationId();final cfg=await repo.settings();final endExclusive=inclusiveEndExclusive(to);final end=endExclusive.toIso8601String();
 final a=<Object?>[station];final rf=range('COALESCE(i.date,i.start_datetime)',from,to,a);final revenue=n((await repo.db.rawQuery("SELECT COALESCE(SUM(i.total_amount),0) v FROM irrigations i WHERE i.station_id=? AND (i.status='posted' OR (i.status='cancelled' AND i.cancelled_at>=?))$rf",[station,end,...a.skip(1)])).first['v']);
 final b=<Object?>[station];final pf=range('p.date',from,to,b);final collections=n((await repo.db.rawQuery("SELECT COALESCE(SUM(p.amount),0) v FROM payments p JOIN beneficiaries x ON x.id=p.beneficiary_id WHERE x.station_id=? AND (p.station_id=? OR p.station_id IS NULL) AND (p.status='posted' OR (p.status='cancelled' AND p.cancelled_at>=?))$pf",[station,station,end,...b.skip(1)])).first['v']);
 final c=<Object?>[station];final ef=range('e.date',from,to,c);final expenseScope="(e.station_id=? OR (e.station_id IS NULL AND (EXISTS (SELECT 1 FROM cashboxes cb WHERE cb.id=e.cashbox_id AND cb.station_id=?) OR EXISTS (SELECT 1 FROM workers ew WHERE ew.id=e.worker_id AND ew.station_id=?) OR EXISTS (SELECT 1 FROM beneficiaries eb WHERE eb.id=e.beneficiary_id AND eb.station_id=?)))) AND e.status='posted' AND e.partner_id IS NULL";final expenseArgs=<Object?>[station,station,station,station,...c.skip(1)];final expenses=n((await repo.db.rawQuery("SELECT COALESCE(SUM(e.amount),0) v FROM expenses e WHERE $expenseScope$ef",expenseArgs)).first['v']);final expenseRows=await repo.db.rawQuery("SELECT e.id,e.date,e.title,e.category,e.expense_system_type,e.amount,COALESCE(e.notes,'') notes,COALESCE(w.name,b.name,'') party_name FROM expenses e LEFT JOIN workers w ON w.id=e.worker_id LEFT JOIN beneficiaries b ON b.id=e.beneficiary_id WHERE $expenseScope$ef ORDER BY e.date DESC,e.id DESC",expenseArgs);
 final workerArgs=<Object?>[station];final workerPeriod=range('je.date',from,to,workerArgs);final workerEntitlements=n((await repo.db.rawQuery("SELECT COALESCE(SUM(jl.debit-jl.credit),0) v FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.status='posted' AND a.code IN ('5000','5040','5050') AND COALESCE(je.reference_type,'') NOT IN ('year_close','year_close_reversal')$workerPeriod",workerArgs)).first['v']);
 final dieselCredit=cfg['diesel_delivery_financial_credit']=='true';
 String balance="b.opening_balance+b.carried_balance+COALESCE((SELECT SUM(CASE WHEN COALESCE(md.party_owes_station,1)=1 THEN md.amount ELSE -md.amount END) FROM beneficiary_manual_debts md WHERE md.beneficiary_id=b.id AND md.status='posted' AND date(md.date)<date(?)),0)+COALESCE((SELECT SUM(i.total_amount) FROM irrigations i WHERE i.station_id=b.station_id AND i.beneficiary_id=b.id AND i.status='posted' AND date(COALESCE(i.date,i.start_datetime))<date(?)),0)+COALESCE((SELECT SUM(d.amount) FROM diesel_movements d WHERE d.station_id=b.station_id AND d.beneficiary_id=b.id AND d.kind='advance' AND d.irrigation_id IS NULL AND date(d.date)<date(?)),0)-COALESCE((SELECT SUM(p.amount) FROM payments p WHERE (p.station_id=b.station_id OR p.station_id IS NULL) AND p.beneficiary_id=b.id AND p.status='posted' AND date(p.date)<date(?)),0)";
 if(dieselCredit)balance+="-COALESCE((SELECT SUM(d.amount) FROM diesel_movements d WHERE d.station_id=b.station_id AND d.beneficiary_id=b.id AND d.kind='delivery' AND date(d.date)<date(?)),0)";
 final q= dieselCredit?[end,end,end,end,end,station]:[end,end,end,end,station];
 final irrigationArgs=<Object?>[];final irrigationPeriod=range('COALESCE(i.date,i.start_datetime)',from,to,irrigationArgs);
 final collectionPeriodArgs=<Object?>[];final collectionPeriod=range('p.date',from,to,collectionPeriodArgs);
 final manualPeriodArgs=<Object?>[];final manualPeriod=range('md.date',from,to,manualPeriodArgs);
 final dieselPeriodArgs=<Object?>[];final dieselPeriod=range('d.date',from,to,dieselPeriodArgs);
 // Financial balances use posted irrigation records only. Cancelled and non-posted rows
 // must never create beneficiary debt or station revenue.
 final ben=(await repo.db.rawQuery("SELECT b.id,b.name,COALESCE((SELECT SUM(i.total_amount) FROM irrigations i WHERE i.station_id=b.station_id AND i.beneficiary_id=b.id AND (i.status='posted' OR (i.status='cancelled' AND i.cancelled_at>=?))$irrigationPeriod),0) irrigation_total,COALESCE((SELECT SUM(i.minutes) FROM irrigations i WHERE i.station_id=b.station_id AND i.beneficiary_id=b.id AND (i.status='posted' OR (i.status='cancelled' AND i.cancelled_at>=?))$irrigationPeriod),0) irrigation_minutes,COALESCE((SELECT SUM(p.amount) FROM payments p WHERE (p.station_id=b.station_id OR p.station_id IS NULL) AND p.beneficiary_id=b.id AND (p.status='posted' OR (p.status='cancelled' AND p.cancelled_at>=?))$collectionPeriod),0) collections,COALESCE((SELECT SUM(md.amount) FROM beneficiary_manual_debts md WHERE md.beneficiary_id=b.id AND (md.status='posted' OR (md.status='cancelled' AND md.cancelled_at>=?)) AND COALESCE(md.party_owes_station,1)=1$manualPeriod),0) manual_debt_period,COALESCE((SELECT SUM(md.amount) FROM beneficiary_manual_debts md WHERE md.beneficiary_id=b.id AND (md.status='posted' OR (md.status='cancelled' AND md.cancelled_at>=?)) AND COALESCE(md.party_owes_station,1)=0$manualPeriod),0) manual_credit_period,COALESCE((SELECT SUM(d.amount) FROM diesel_movements d WHERE d.station_id=b.station_id AND d.beneficiary_id=b.id AND d.kind='advance' AND d.irrigation_id IS NULL$dieselPeriod),0) diesel_advance_period,COALESCE((SELECT SUM(d.amount) FROM diesel_movements d WHERE d.station_id=b.station_id AND d.beneficiary_id=b.id AND d.kind='delivery'$dieselPeriod),0) diesel_delivery_period,($balance) closing_balance FROM beneficiaries b WHERE b.station_id=? ORDER BY b.name",[end,...irrigationArgs,end,...irrigationArgs,end,...collectionPeriodArgs,end,...manualPeriodArgs,end,...manualPeriodArgs,...dieselPeriodArgs,...dieselPeriodArgs,...q])).map((row)=>Map<String,Object?>.from(row)).toList();
 var periodDebt=0,previousDebt=0;
 for(final row in ben){
  var closing=n(row['closing_balance']);
  var periodMovement=from==null?closing:beneficiaryPeriodMovement(irrigation:n(row['irrigation_total']),collections:n(row['collections']),manualDebt:n(row['manual_debt_period']),manualCredit:n(row['manual_credit_period']),dieselAdvance:n(row['diesel_advance_period']),dieselDelivery:n(row['diesel_delivery_period']),dieselCredit:dieselCredit);
  var opening=from==null?0:closing-periodMovement;
  if(from!=null){
   final openingAt=DateTime(from.year,from.month,from.day);
   final ledgerOpening=await _beneficiaryLedgerBalanceAt(n(row['id']),station,openingAt);
   final ledgerClosing=await _beneficiaryLedgerBalanceAt(n(row['id']),station,endExclusive);
   // Prefer the event-dated ledger at the cutoff. If no opening journal exists,
   // retain the subledger opening value for legacy/imported balances.
   final ledgerReconciled=await _beneficiaryLedgerMatchesCurrentSubledger(n(row['id']),station,dieselCredit);
   if(ledgerReconciled&&ledgerClosing!=null){
    opening=ledgerOpening??opening;
    closing=ledgerClosing;
    periodMovement=closing-opening;
    row['closing_balance']=closing;
   }
  }
  row['opening_balance']=opening;
  row['period_movement']=periodMovement;
  periodDebt+=beneficiaryPeriodDebt(openingBalance:opening,periodMovement:periodMovement);
  previousDebt+=beneficiaryPreviousDebt(opening);
 }
 final ps=await repo.db.rawQuery("SELECT id,name,ownership_mode,ownership_percentage,shares_count,active FROM partners WHERE station_id=? ORDER BY name",[station]);
 final workers=await repo.workers(includeInactive:true);
 int workerPeriodDebt=0,workerPreviousDebt=0,partnerPeriodDebt=0,partnerPreviousDebt=0;
 final partnerPeriodDebtForId=<int,int>{},partnerPreviousDebtForId=<int,int>{};
 for(final worker in workers){
  final history=await repo.workerTransactions((worker['id'] as num).toInt());
  workerPeriodDebt+=workerDebtAccruedInPeriod(history,from:from,to:to);
  if(from!=null)workerPreviousDebt+=partyDebtBeforePeriod(history,from);
 }
 final partnerPreviousEntitlementById=<int,int>{};
 for(final partner in ps){
  final id=(partner['id'] as num).toInt();
  final history=await repo.partnerTransactions(id);
  final period=partnerOpeningManualAmount(history,from:from,to:to,owedByPartner:true);
  final previous=from==null?0:partnerOpeningManualAmountBefore(history,from,owedByPartner:true);
  partnerPeriodDebtForId[id]=period;
  partnerPreviousDebtForId[id]=previous;
  partnerPeriodDebt+=period;
  partnerPreviousDebt+=previous;
  if(includePreviousEntitlements){
   final periodEntitlement=partnerOpeningManualAmount(history,from:from,to:to,owedByPartner:false);
   final previousEntitlement=from==null?0:partnerOpeningManualAmountBefore(history,from,owedByPartner:false);
   partnerPreviousEntitlementById[id]=periodEntitlement+(includePreviousDebt?previousEntitlement:0);
  }
 }
 final generalPeriodDebt=periodDebt+workerPeriodDebt;
 final generalPreviousDebt=previousDebt+workerPreviousDebt;
 final debtToDeduct=totalDebtToDeduct(deductDebt:deductDebt,generalPeriodDebt:generalPeriodDebt,generalPreviousDebt:generalPreviousDebt,partnerPeriodDebt:partnerPeriodDebt,partnerPreviousDebt:partnerPreviousDebt,includePreviousDebt:includePreviousDebt);
 final due=totalReceivable(ben.map((row)=>n(row['closing_balance'])));int prior=0;if(from!=null){final endFilter=to==null?'':' AND date(p.date)<date(?)';final priorSql="SELECT COALESCE(SUM(MIN(MAX(b.opening_balance+b.carried_balance+COALESCE((SELECT SUM(CASE WHEN COALESCE(md.party_owes_station,1)=1 THEN md.amount ELSE -md.amount END) FROM beneficiary_manual_debts md WHERE md.beneficiary_id=b.id AND md.status='posted' AND date(md.date)<date(?)),0)+COALESCE((SELECT SUM(i.total_amount) FROM irrigations i WHERE i.station_id=b.station_id AND i.beneficiary_id=b.id AND i.status='posted' AND date(COALESCE(i.date,i.start_datetime))<date(?)),0)+COALESCE((SELECT SUM(d.amount) FROM diesel_movements d WHERE d.station_id=b.station_id AND d.beneficiary_id=b.id AND d.kind='advance' AND d.irrigation_id IS NULL AND date(d.date)<date(?)),0)-COALESCE((SELECT SUM(p0.amount) FROM payments p0 WHERE (p0.station_id=b.station_id OR p0.station_id IS NULL) AND p0.beneficiary_id=b.id AND p0.status='posted' AND date(p0.date)<date(?)),0)${dieselCredit?"-COALESCE((SELECT SUM(dc.amount) FROM diesel_movements dc WHERE dc.station_id=b.station_id AND dc.beneficiary_id=b.id AND dc.kind='delivery' AND date(dc.date)<date(?)),0)":""},0),COALESCE((SELECT SUM(p.amount) FROM payments p WHERE (p.station_id=b.station_id OR p.station_id IS NULL) AND p.beneficiary_id=b.id AND p.status='posted' AND date(p.date)>=date(?)${endFilter}),0))),0) v FROM beneficiaries b WHERE b.station_id=?";final params=<Object?>[from.toIso8601String(),from.toIso8601String(),from.toIso8601String(),from.toIso8601String()];if(dieselCredit)params.add(from.toIso8601String());params.add(from.toIso8601String());if(to!=null)params.add(DateTime(to.year,to.month,to.day+1).toIso8601String());params.add(station);final row=(await repo.db.rawQuery(priorSql,params)).first['v'];prior=n(row).clamp(0,collections);}
final net=netDistributable(collections,expenses);final distributable=net>0?net:0;final activePartners=ps.where((p)=>n(p['active'])==1).toList();final allocations=AccountingCalculations.partnerDistributionAmounts(distributable:distributable,partners:activePartners);final generalDebt=deductDebt?(generalPeriodDebt+(includePreviousDebt?generalPreviousDebt:0)):0;final ownDebtByPartner=<int,int>{for(final p in ps)(p['id'] as num).toInt():deductDebt?((partnerPeriodDebtForId[(p['id'] as num).toInt()]??0)+(includePreviousDebt?(partnerPreviousDebtForId[(p['id'] as num).toInt()]??0):0)):0};final debtBreakdown=partnerDebtBreakdown(generalDebt:generalDebt,partners:ps,ownDebtByPartner:ownDebtByPartner);final partners=<Map<String,Object?>>[];var partnerWithdrawals=0;final withdrawalArgs=<Object?>[];final withdrawalPeriod=range('p.date',from,to,withdrawalArgs);for(final p in ps){final id=(p['id'] as num).toInt();final amount=n(p['active'])==1?(allocations[id]??0):0;final withdrawals=n((await repo.db.rawQuery("SELECT COALESCE(SUM(p.amount),0) v FROM payments p WHERE p.partner_id=? AND (p.station_id=? OR p.station_id IS NULL) AND p.status='posted'$withdrawalPeriod",[id,station,...withdrawalArgs])).first['v']);final closingBalance=await _partnerBalanceAt(id,station,endExclusive);
 final previousEntitlement=includePreviousEntitlements?(partnerPreviousEntitlementById[id]??0):0;
 partnerWithdrawals+=withdrawals;partners.add({...p,'previous_entitlement':previousEntitlement,'weight':p['ownership_mode']=='percentage'?p['ownership_percentage']:p['shares_count'],'ratio':net>0?amount/net:0,'share_amount':amount,'general_debt_share':debtBreakdown[id]?['general_debt_share']??0,'own_debt':debtBreakdown[id]?['own_debt']??0,'debt_share':debtBreakdown[id]?['debt_share']??0,'share_after_debt':amount-(debtBreakdown[id]?['debt_share']??0),'withdrawals':withdrawals,'closing_balance':closingBalance});}
 return GlobalFinancialData(from:from,to:to,revenue:revenue,collections:collections,expenses:expenses,workerEntitlements:workerEntitlements,net:net,receivable:due,previousDebtCollected:prior,partnerWithdrawals:partnerWithdrawals,periodDebt:generalPeriodDebt,previousDebt:generalPreviousDebt,debtToDeduct:debtToDeduct,beneficiaryPeriodDebt:periodDebt,workerPeriodDebt:workerPeriodDebt,beneficiaryPreviousDebt:previousDebt,workerPreviousDebt:workerPreviousDebt,partnerPeriodDebt:partnerPeriodDebt,partnerPreviousDebt:partnerPreviousDebt,deductDebt:deductDebt,includePreviousDebt:includePreviousDebt,includePreviousEntitlements:includePreviousEntitlements,beneficiaries:ben,partners:partners,expenseRows:expenseRows);
 }
 String _partnerBalanceLabel(int balance,String Function(Object?) money)=>balance>0?'له ${money(balance)} ريال':balance<0?'عليه ${money(balance.abs())} ريال':'متوازن';
 Future<void> pdf(GlobalFinancialData d)async{
  final cfg=await repo.settings();final nf=NumberFormat('#,##0');String money(Object? x)=>nf.format(x is num?x:0);
  final period='الفترة: ${d.from==null?'من البداية':DateFormat('yyyy/MM/dd').format(d.from!)} إلى ${d.to==null?'حتى الآن':DateFormat('yyyy/MM/dd').format(d.to!)}';
  final partnerProfitBefore=d.partners.fold<int>(0,(sum,row)=>sum+n(row['share_amount']));final partnerProfitAfter=d.partners.fold<int>(0,(sum,row)=>sum+n(row['share_after_debt']));
  final boxes=<StatBoxData>[
   StatBoxData(number:'1',title:'إيراد السقايات',value:money(d.revenue)+' ريال'),
   StatBoxData(number:'2',title:'القبوضات الفعلية',value:money(d.collections)+' ريال'),
   StatBoxData(number:'3',title:'مصروفات المحطة',value:money(d.expenses)+' ريال'),
   StatBoxData(number:'4',title:'مستحقات العمال خلال الفترة',value:money(d.workerEntitlements)+' ريال'),
   StatBoxData(number:'5',title:d.net<0?'العجز بعد المصروفات':'الصافي القابل للتوزيع',value:money(d.net)+' ريال',isLarge:true,isBlueTint:true),
   StatBoxData(number:'6',title:'أرصدة المستفيدين عند نهاية الفترة',value:money(d.receivable)+' ريال'),
   StatBoxData(number:'7',title:'سحبيات الشركاء (خارج مصروفات المحطة)',value:money(d.partnerWithdrawals)+' ريال'),
  ];
  if(d.deductDebt&&d.includePreviousDebt){
   boxes.add(StatBoxData(number:'8',title:'المسلمات من مديونية المستفيدين السابقة (تقديري)',value:money(d.previousDebtCollected)+' ريال'));
  }
  if(d.deductDebt){
   boxes.addAll([
    StatBoxData(number:'9',title:'أرباح الشركاء قبل خصم الدين',value:money(partnerProfitBefore)+' ريال'),
    StatBoxData(number:'10',title:'إجمالي الدين المحتسب',value:money(d.debtToDeduct)+' ريال'),
    StatBoxData(number:'13',title:'مديونية المستفيدين — الفترة',value:money(d.beneficiaryPeriodDebt)+' ريال'),
    StatBoxData(number:'14',title:'مديونية العمال — الفترة',value:money(d.workerPeriodDebt)+' ريال'),
    if(d.includePreviousDebt)...[
     StatBoxData(number:'15',title:'مديونية المستفيدين — ما قبل الفترة',value:money(d.beneficiaryPreviousDebt)+' ريال'),
     StatBoxData(number:'16',title:'مديونية العمال — ما قبل الفترة',value:money(d.workerPreviousDebt)+' ريال'),
     StatBoxData(number:'17',title:'مديونية الشركاء الخاصة — الفترة',value:money(d.partnerPeriodDebt)+' ريال'),
     StatBoxData(number:'18',title:'مديونية الشركاء الخاصة — ما قبل الفترة',value:money(d.partnerPreviousDebt)+' ريال'),
    ],
    if(!d.includePreviousDebt)StatBoxData(number:'17',title:'مديونية الشركاء الخاصة — الفترة',value:money(d.partnerPeriodDebt)+' ريال'),
    StatBoxData(number:'11',title:'المسلمات خلال الفترة',value:money(d.collections)+' ريال'),
    StatBoxData(number:'12',title:'أرباح الشركاء بعد خصم الدين',value:money(partnerProfitAfter)+' ريال',isLarge:true,isBlueTint:true),
   ]);
  }
  final beneficiaryRows=d.beneficiaries.map((r)=>['${r['name']}',money(r['irrigation_total']),hoursFromMinutes(n(r['irrigation_minutes'])) ,money(r['collections']),beneficiaryBalanceLabel(n(r['closing_balance']),money)]).toList();
  final partnerRows=d.partners.map((r)=>['${r['name']}','${r['ownership_mode']=='percentage'?'نسبة':'حصص'} • ${money(r['weight'])}',((r['ratio'] as num)*100).toStringAsFixed(2),money(r['share_amount']),if(d.deductDebt)money(r['debt_share']),if(d.deductDebt)money(r['share_amount']),if(d.deductDebt)money(r['share_after_debt']),if(d.includePreviousEntitlements)money(r['previous_entitlement']),money(r['withdrawals']),_partnerBalanceLabel(n(r['closing_balance'])+n(r['previous_entitlement']),money)]).toList();
  final expensePdfRows=<List<String>>[for(final r in d.expenseRows)['${r['date']??''}','${r['category']??r['expense_system_type']??'عام'}','${r['title']??''}','${r['party_name']??''}',money(r['amount']),'${r['notes']??''}'],['الإجمالي','','','',money(d.expenses),'']];
  await OfficialReportTemplate.preview(rightHeader1:cfg['station_name']??'منظومة السقاية',rightHeader2:cfg['organization_name']??'الإدارة المالية',rightHeader3:'الجمهورية اليمنية',date:DateFormat('yyyy/MM/dd').format(DateTime.now()),refNumber:'GFR-${DateFormat('yyMMdd-HHmm').format(DateTime.now())}',attachments:'$period\n${d.deductDebt?'طريقة الخصم: ${d.includePreviousDebt?'ما قبل الفترة + الفترة':'مديونية الفترة فقط'}. مديونية المستفيدين والعمال توزع حسب حصص الشركاء، ومديونية كل شريك تخصه وحده.':'لم يتم تفعيل خصم المديونية؛ توزيع الأرباح على صافي النقد بعد المصروفات.'}\n${d.deductDebt&&d.includePreviousDebt?'المسلمات من الدين السابق تقديرية وفق الرصيد السابق والتحصيلات خلال الفترة.':''}\nسحبيات الشركاء تخصم من رصيد الشريك فقط، ولا تدخل مصروفات المحطة أو صافي المحطة.',reportTitle:'التقرير المالي العام للمنظومة',summaryBoxes:boxes,columns:['المستفيد','قيمة السقايات خلال الفترة','إجمالي الساعات المستهلكة','قبوضات الفترة','الرصيد عند نهاية الفترة'],rows:beneficiaryRows,additionalSections:[OfficialReportTableSection(title:d.deductDebt?'حسابات الشركاء — الأرباح قبل وبعد خصم الدين':'توزيع أرباح الشركاء',columns:['الشريك','أساس الملكية','نسبة الاستحقاق %','الحصة المحسوبة',if(d.deductDebt)'نصيب الشريك من الدين',if(d.deductDebt)'الربح قبل الخصم',if(d.deductDebt)'الربح بعد الخصم',if(d.includePreviousEntitlements)'مستحقات سابقة (له)','السحبيات خلال الفترة','الرصيد له/عليه عند نهاية الفترة'],rows:partnerRows),OfficialReportTableSection(title:'مصروفات المحطة بالتفصيل',columns:['التاريخ','نوع المصروف','البيان','الطرف المرتبط','المبلغ','ملاحظات'],rows:expensePdfRows)],minTableRows:1,fileName:'التقرير المالي العام للمنظومة',preferredRowsPerPage:8,largeText:true,thirdSignatureLabel:'اعتماد وتوقيع مدير المحطة: ....................');
 }
}
class GlobalFinancialReportPage extends StatefulWidget {
 final StationRepository repository;final DateTime? initialFrom,initialTo;
 const GlobalFinancialReportPage(this.repository,{this.initialFrom,this.initialTo,super.key});
 @override State<GlobalFinancialReportPage> createState()=>_GlobalFinancialReportPageState();
}
class _GlobalFinancialReportPageState extends State<GlobalFinancialReportPage>{
 DateTime? from,to;GlobalFinancialData? data;bool loading=true;bool deductDebt=false;bool includePreviousDebt=false;bool includePreviousEntitlements=false;
 @override void initState(){super.initState();from=widget.initialFrom;to=widget.initialTo;load();}
 Future<void> load()async{setState(()=>loading=true);try{final v=await GlobalFinancialReportService(widget.repository).load(from:from,to:to,deductDebt:deductDebt,includePreviousDebt:includePreviousDebt,includePreviousEntitlements:includePreviousEntitlements);if(mounted)setState(()=>data=v);}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر تحميل التقرير: $e')));}if(mounted)setState(()=>loading=false);}
 Future<void> pick(bool start)async{final v=await showDatePicker(context:context,initialDate:(start?from:to)??DateTime.now(),firstDate:DateTime(2000),lastDate:DateTime(2100));if(v==null)return;setState(()=>start?from=v:to=v);load();}
 String m(num n)=>NumberFormat('#,##0').format(n)+' ريال';
 Widget card(String label,num v)=>Card(child:Padding(padding:const EdgeInsets.all(12),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(label),const SizedBox(height:5),Text(m(v),style:const TextStyle(fontSize:18,fontWeight:FontWeight.bold))])));
 @override Widget build(BuildContext context){final d=data;final cs=Theme.of(context).colorScheme;final before=d?.partners.fold<int>(0,(sum,row)=>sum+((row['share_amount'] as num?)??0).round())??0;final after=d?.partners.fold<int>(0,(sum,row)=>sum+((row['share_after_debt'] as num?)??0).round())??0;
 return Scaffold(appBar:AppBar(title:const Text('التقرير المالي العام للمنظومة'),actions:[IconButton(onPressed:d==null?null:()=>GlobalFinancialReportService(widget.repository).pdf(d),icon:const Icon(Icons.picture_as_pdf))]),body:loading?const Center(child:CircularProgressIndicator()):RefreshIndicator(onRefresh:load,child:ListView(padding:const EdgeInsets.all(12),children:[
 Wrap(spacing:8,runSpacing:8,children:[OutlinedButton(onPressed:()=>pick(true),child:Text(from==null?'من البداية':DateFormat('yyyy/MM/dd').format(from!))),OutlinedButton(onPressed:()=>pick(false),child:Text(to==null?'حتى الآن':DateFormat('yyyy/MM/dd').format(to!))),TextButton(onPressed:(){setState((){from=null;to=null;});load();},child:const Text('كل الفترة'))]),
 const SizedBox(height:8),const Text('طريقة خصم مديونية الأطراف من أرباح الشركاء',style:TextStyle(fontSize:16,fontWeight:FontWeight.bold)),
 Wrap(spacing:8,runSpacing:8,children:[ChoiceChip(label:const Text('مديونية الفترة فقط'),selected:deductDebt&&!includePreviousDebt,onSelected:(_){setState((){final wasSelected=deductDebt&&!includePreviousDebt;deductDebt=!wasSelected;includePreviousDebt=false;if(wasSelected)includePreviousEntitlements=false;});load();}),ChoiceChip(label:const Text('ما قبل الفترة + الفترة'),selected:deductDebt&&includePreviousDebt,onSelected:(_){setState((){final wasSelected=deductDebt&&includePreviousDebt;deductDebt=!wasSelected;includePreviousDebt=!wasSelected;if(wasSelected)includePreviousEntitlements=false;});load();})]),
 Wrap(spacing:8,runSpacing:8,children:[ChoiceChip(label:const Text('المستحقات السابقة (له)'),selected:includePreviousEntitlements,onSelected:(v){if(v&&!deductDebt)return;setState(()=>includePreviousEntitlements=v);load();})]),
 if(d!=null)Wrap(spacing:8,runSpacing:8,children:[card('إيراد السقايات',d.revenue),card('القبوضات الفعلية',d.collections),card('مصروفات المحطة',d.expenses),card('مستحقات العمال خلال الفترة',d.workerEntitlements),card(d.net<0?'العجز':'الصافي القابل للتوزيع',d.net),card('أرصدة المستفيدين عند نهاية الفترة',d.receivable),card('سحبيات الشركاء',d.partnerWithdrawals),if(d.deductDebt&&d.includePreviousDebt)card('المسلمات من مديونية المستفيدين السابقة (تقديري)',d.previousDebtCollected),if(d.deductDebt)...[card('مديونية المستفيدين — الفترة',d.beneficiaryPeriodDebt),card('مديونية العمال — الفترة',d.workerPeriodDebt),if(d.includePreviousDebt)...[card('مديونية المستفيدين — ما قبل الفترة',d.beneficiaryPreviousDebt),card('مديونية العمال — ما قبل الفترة',d.workerPreviousDebt)],card('مديونية الشركاء الخاصة — الفترة',d.partnerPeriodDebt),if(d.includePreviousDebt)card('مديونية الشركاء الخاصة — ما قبل الفترة',d.partnerPreviousDebt),card('أرباح الشركاء قبل خصم الدين',before),card('إجمالي الدين المحتسب',d.debtToDeduct),card('المسلمات خلال الفترة',d.collections),card('أرباح الشركاء بعد خصم الدين',after)],if(d.includePreviousEntitlements)card('المستحقات السابقة للشركاء (له)',d.partners.fold<int>(0,(sum,row)=>sum+((row['previous_entitlement'] as num?)??0).round()))]),
 if(deductDebt)Text('الطريقة المختارة: ${includePreviousDebt?'ما قبل الفترة + الفترة':'مديونية الفترة فقط'}. مديونية المستفيدين والعمال توزع على الشركاء حسب نسبهم، أما مديونية الشريك فتخصم من نصيبه وحده.',style:const TextStyle(fontSize:12)),
 if(deductDebt&&includePreviousDebt)const Text('المسلمات من الدين السابق تقديرية؛ إذ لا يسجل النظام تخصيصًا صريحًا لكل دفعة بين الدين القديم وسقايات الفترة.',style:TextStyle(fontSize:12)),
 const Text('سحبيات الشركاء تخصم من رصيد الشريك فقط، ولا تدخل مصروفات المحطة أو صافي المحطة.',style:TextStyle(fontSize:12)),
 const Text('المستفيدون',style:TextStyle(fontSize:20,fontWeight:FontWeight.bold)),
 if(d!=null)...d.beneficiaries.map((r){final balance=(r['closing_balance'] as num?)??0;final label=balance>0?'عليه ${m(balance)}':balance<0?'له ${m(balance.abs())}':'متوازن';return ListTile(title:Text('${r['name']}'),subtitle:Text('سقايات الفترة: ${m((r['irrigation_total'] as num?)??0)} • مديونية يدوية (عليه): ${m((r['manual_debt_period'] as num?)??0)} • قبض الفترة: ${m((r['collections'] as num?)??0)}'),trailing:Text(label,style:TextStyle(fontWeight:FontWeight.w800,color:balance>0?cs.error:balance<0?Colors.green:cs.onSurface)));}),
 const Divider(),Text(deductDebt?'حسابات الشركاء — الأرباح قبل وبعد خصم الدين':'توزيع أرباح الشركاء',style:const TextStyle(fontSize:20,fontWeight:FontWeight.bold)),
 if(d!=null)...d.partners.map((r){final mode='${r['ownership_mode']}';final weight=(r['weight'] as num?)??0;final balance=((r['closing_balance'] as num?)?.round()??0)+(includePreviousEntitlements?((r['previous_entitlement'] as num?)?.round()??0):0);final balanceLabel=balance>0?'له ${m(balance)}':balance<0?'عليه ${m(balance.abs())}':'متوازن';return Card(child:Padding(padding:const EdgeInsets.all(10),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('${r['name']}',style:const TextStyle(fontWeight:FontWeight.bold)),Text('${mode=='percentage'?'ملكية بالنسبة':'ملكية بالحصص'} • ${NumberFormat('#,##0.##').format(weight)} ${mode=='percentage'?'%':'حصة'} • الاستحقاق ${((r['ratio'] as num)*100).toStringAsFixed(2)}%'),if(includePreviousEntitlements)Text('مستحقات سابقة (له): ${m((r['previous_entitlement'] as num?)??0)}'),if(deductDebt)...[Text('الدين الخاص بالشريك: ${m((r['own_debt'] as num?)??0)}'),Text('نصيبه من الدين العام (المستفيدون والعاملون): ${m((r['general_debt_share'] as num?)??0)}'),Text('نصيب الدين الإجمالي: ${m((r['debt_share'] as num?)??0)}',style:const TextStyle(fontWeight:FontWeight.bold)),Text('الربح قبل الخصم: ${m((r['share_amount'] as num?)??0)}'),Text('الربح بعد الخصم: ${m((r['share_after_debt'] as num?)??0)}',style:TextStyle(fontWeight:FontWeight.bold,color:((r['share_after_debt'] as num?)??0)<0?cs.error:cs.primary))],Text('سحبيات الفترة: ${m((r['withdrawals'] as num?)??0)} • الرصيد $balanceLabel')])));})
 ])));
 }
}
