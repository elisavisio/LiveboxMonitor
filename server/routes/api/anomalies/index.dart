import 'package:dart_frog/dart_frog.dart';
import 'package:livebox_monitor_server/services/livebox_monitor_service.dart';

Response onRequest(RequestContext context) {
  if (context.request.method != HttpMethod.get) {
    return Response(statusCode: 405);
  }
  final service = context.read<LiveboxMonitorService>();
  final params = context.request.uri.queryParameters;
  final limit = (int.tryParse(params['limit'] ?? '') ?? 100).clamp(1, 500);
  final mac = params['mac'];
  final unackedOnly = params['unacknowledged'] == 'true' || params['unacknowledged'] == '1';

  return Response.json(
    body: service.listAnomaliesJson(
      limit: limit,
      mac: mac,
      unacknowledgedOnly: unackedOnly,
    ),
  );
}
