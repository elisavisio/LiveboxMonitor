import 'package:dart_frog/dart_frog.dart';
import 'package:livebox_monitor_server/services/livebox_monitor_service.dart';

Future<Response> onRequest(RequestContext context) async {
  if (context.request.method != HttpMethod.post) {
    return Response(statusCode: 405);
  }
  final service = context.read<LiveboxMonitorService>();
  final body = await context.request.json();
  if (body is! Map<String, dynamic>) {
    return Response.json(
      statusCode: 400,
      body: {'error': 'Corps JSON invalide'},
    );
  }

  final mac = body['mac']?.toString().trim() ?? '';
  if (mac.isEmpty) {
    return Response.json(
      statusCode: 400,
      body: {'error': 'Adresse MAC requise'},
    );
  }
  final muted = body['muted'] == true;
  final result = service.setDeviceEmailMuted(mac, muted);
  return Response.json(body: result);
}
