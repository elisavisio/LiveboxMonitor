import 'package:dart_frog/dart_frog.dart';
import 'package:livebox_monitor_server/services/livebox_monitor_service.dart';

Response onRequest(RequestContext context) {
  if (context.request.method != HttpMethod.get) {
    return Response(statusCode: 405);
  }
  final service = context.read<LiveboxMonitorService>();
  final hours =
      int.tryParse(context.request.uri.queryParameters['hours'] ?? '') ?? 24;
  return Response.json(body: service.getTotalBandwidth(hours: hours));
}
