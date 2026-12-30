import 'package:drift/drift.dart' show QueryExecutor, QueryInterceptor;

class UsageReads extends QueryInterceptor {
  int selects = 0;
  int charts = 0;
  int rankings = 0;
  int counts = 0;

  (int, int) get totals => (rankings, counts);

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (statement.contains('usage_hours')) charts++;
    selects++;
    if (statement.contains('usage_records')) {
      if (statement.toUpperCase().contains('COUNT(DISTINCT')) {
        counts++;
      } else if (statement.toUpperCase().contains('GROUP BY')) {
        rankings++;
      }
    }
    return super.runSelect(executor, statement, args);
  }
}
