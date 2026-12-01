import 'package:dart_frog/dart_frog.dart';
import 'package:livebox_monitor_server/services/livebox_monitor_service.dart';

Future<Response> onRequest(RequestContext context) async {
  if (context.request.method != HttpMethod.post) {
    return Response(statusCode: 405);
  }
  final service = context.read<LiveboxMonitorService>();
  String? mac;
  try {
    final body = await context.request.json();
    if (body is Map) {
      mac = body['mac']?.toString();
    }
  } catch (_) {}

  final anomaly = await service.simulateAnomaly(mac: mac);
  return Response.json(
    body: {
      'simulated': true,
      'anomaly': anomaly.toJson(),
    },
  );
}
